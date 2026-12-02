import Foundation
import FoundationModels

/// Ranks items with Apple's on-device foundation model (Apple Intelligence). Free, private and offline.
/// The model's context window is small, so items are scored in small batches against an absolute rubric,
/// and times are pre-computed ("starts in 25 min") because small models are poor at date arithmetic.
enum AppleRanker {
    private static let batchSize = 8

    private static let instructions = """
    You triage a busy professional's work queue. Slack channel messages that don't mention them are usually low priority (15-39). For each numbered item, give an urgency score from 0 to 100 \
    for how soon they should act on it, using this scale:
    90-100: must act within the hour (a meeting starting in under 30 minutes, an urgent request from a person today).
    70-89: a real person is waiting on them, something is due today, an RSVP is needed for an event soon, or an Urgent/High priority issue.
    40-69: should be handled today or this week (normal work email, Medium priority issues, meetings later today or tomorrow).
    15-39: FYI or low urgency (cc'd threads, low priority issues, events days away).
    0-14: newsletters, marketing, receipts, automated notifications, no-reply senders.
    Unread or flagged items and direct messages from people rank higher than read items and automated messages.
    Give every item a short reason of under 12 words naming the action or why it matters.
    """

    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available: return nil
        case .unavailable(.deviceNotEligible): return "This Mac doesn't support Apple Intelligence"
        case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings → Apple Intelligence & Siri"
        case .unavailable(.modelNotReady): return "The Apple Intelligence model is still downloading"
        case .unavailable: return "Apple Intelligence isn't available right now"
        }
    }

    /// Returns scores keyed by item id. Batches that fail (e.g. a guardrail trips on an email's content) are skipped.
    static func rank(_ items: [InboxItem]) async throws -> [String: Priority] {
        if let reason = unavailableReason { throw AppError(reason) }
        var out: [String: Priority] = [:]
        var lastError: Error?
        var start = 0
        while start < items.count {
            let batch = Array(items[start..<min(start + batchSize, items.count)])
            start += batchSize
            do {
                out.merge(try await rankBatch(batch)) { $1 }
            } catch {
                lastError = error
            }
        }
        if out.isEmpty, let lastError { throw lastError }
        return out
    }

    private static func rankBatch(_ batch: [InboxItem]) async throws -> [String: Priority] {
        let ids = batch.indices.map { String($0 + 1) }
        let entry = DynamicGenerationSchema(name: "Rank", properties: [
            .init(name: "id", description: "The item number", schema: DynamicGenerationSchema(name: "ItemNumber", anyOf: ids)),
            .init(name: "reason", description: "Under 12 words: the action needed or why it matters",
                  schema: DynamicGenerationSchema(type: String.self)),
            .init(name: "score", description: "Urgency from 0 to 100",
                  schema: DynamicGenerationSchema(type: Int.self, guides: [.range(0...100)])),
        ])
        let root = DynamicGenerationSchema(name: "Ranking", properties: [
            .init(name: "rankings", schema: DynamicGenerationSchema(
                arrayOf: DynamicGenerationSchema(referenceTo: "Rank"),
                minimumElements: batch.count, maximumElements: batch.count)),
        ])
        let schema = try GenerationSchema(root: root, dependencies: [entry])

        var prompt = "Current time: \(Date().formatted(.dateTime.weekday(.wide).hour().minute()))\n"
        let guidance = AppSettings.guidance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !guidance.isEmpty { prompt += "About the user and their priorities: \(guidance.prefix(400))\n" }
        prompt += "\nScore each of these \(batch.count) items:\n\n"
        for (i, item) in batch.enumerated() {
            prompt += "[\(i + 1)] " + describe(item) + "\n\n"
        }

        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(
            to: prompt, schema: schema, options: GenerationOptions(temperature: 0.2))

        var out: [String: Priority] = [:]
        let rankings = try response.content.value([GeneratedContent].self, forProperty: "rankings")
        for r in rankings {
            guard let n = Int(try r.value(String.self, forProperty: "id")), batch.indices.contains(n - 1) else { continue }
            let score = try r.value(Int.self, forProperty: "score")
            let reason = (try? r.value(String.self, forProperty: "reason")) ?? ""
            out[batch[n - 1].id] = Priority(score: max(0, min(100, score)), reason: reason)
        }
        return out
    }

    /// A compact, model-friendly description with relative times already worked out.
    private static func describe(_ i: InboxItem) -> String {
        let detail = i.detail.replacingOccurrences(of: "\n", with: " ").prefix(160)
        switch i.source {
        case .calendar:
            var line = "CALENDAR EVENT: \(i.title)"
            if let start = i.date { line += " — " + relativeStart(start, allDay: i.meta["all_day"] == "true") }
            if i.meta["my_rsvp"] == "needsAction" { line += " — RSVP still needed" }
            if let n = i.meta["attendee_count"], n != "0" { line += " — \(n) attendees" }
            return line
        case .mail:
            var line = "EMAIL from \(i.subtitle) — subject: \(i.title)"
            line += i.isUnread ? " — unread" : " — read"
            if i.meta["flagged"] == "true" { line += " — flagged" }
            if let d = i.date { line += " — received \(ago(d))" }
            if !detail.isEmpty { line += "\nPreview: \(detail)" }
            return line
        case .linear where i.kind == "notification":
            var line = "LINEAR INBOX NOTIFICATION: \(i.subtitle) — \(i.title)"
            if let p = i.meta["priority"], !p.isEmpty, p != "No priority" { line += " — issue priority \(p)" }
            if !detail.isEmpty { line += "\nComment: \(detail)" }
            return line
        case .linear:
            var line = "LINEAR ISSUE assigned to them: \(i.title) — priority \(i.meta["priority"] ?? "none"), status \(i.meta["state"] ?? "?")"
            if let due = i.meta["due_date"] { line += " — due \(due)" }
            if let ends = Dates.parse(i.meta["cycle_ends"]) {
                let days = Int(ends.timeIntervalSinceNow / 86400)
                line += days <= 0 ? " — current cycle ends today" : " — current cycle ends in \(days) day\(days == 1 ? "" : "s")"
            }
            return line
        case .slack:
            var line: String
            switch i.kind {
            case "dm", "group_dm": line = "SLACK \(i.title) (\(i.subtitle))"
            case "channel": line = "SLACK CHANNEL \(i.title) with \(i.subtitle)"
            case "mention": line = "SLACK @-MENTION: \(i.title) (\(i.subtitle))"
            case "thread": line = "SLACK \(i.title) — \(i.subtitle)" + (i.meta["started_by_me"] == "true" ? " (they started this thread)" : "")
            case "reminder":
                line = "SLACK REMINDER: \(i.title)"
                if i.meta["overdue"] == "true" { line += " — OVERDUE" }
                else if let due = i.date { line += " — due " + relativeStart(due, allDay: false).replacingOccurrences(of: "starts ", with: "") }
            default: line = "SLACK: \(i.title)"
            }
            if let d = i.date { line += " — \(ago(d))" }
            if !detail.isEmpty { line += "\nMessages: \(detail)" }
            return line
        }
    }

    private static func relativeStart(_ start: Date, allDay: Bool) -> String {
        let mins = Int(start.timeIntervalSinceNow / 60)
        if allDay { return Calendar.current.isDateInToday(start) ? "all day today" : "all day \(start.formatted(.dateTime.weekday(.wide)))" }
        if mins <= 0 { return "happening now" }
        if mins < 90 { return "starts in \(mins) minutes" }
        if mins < 24 * 60 { return "starts in about \(mins / 60) hours" }
        return "starts \(start.formatted(.dateTime.weekday(.wide).hour().minute()))"
    }

    private static func ago(_ d: Date) -> String {
        let mins = Int(-d.timeIntervalSinceNow / 60)
        if mins < 60 { return "\(max(mins, 1)) minutes ago" }
        if mins < 48 * 60 { return "\(mins / 60) hours ago" }
        return "\(mins / 1440) days ago"
    }
}
