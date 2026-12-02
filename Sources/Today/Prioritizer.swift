import Foundation

/// Asks Claude to score every item 0–100 by how urgently it needs action. Raw HTTP to the Messages API
/// (there is no official Swift SDK), using structured outputs so the reply is always valid JSON.
enum Prioritizer {
    private static let system = """
    You triage a busy professional's work queue: email conversations from their Mail inbox, upcoming calendar events, \
    Linear issues assigned to them in the current cycle, unread Linear inbox notifications, and Slack: unread DMs, channels with unread messages, unread threads they are part of, unread @-mentions, and reminders.

    Score every item from 0 to 100 by how urgently they should act on it right now, compared with the other items.
    Weigh:
    - Time sensitivity against the current time: a meeting starting within ~30 minutes, an invite still needing an RSVP for something soon, overdue or due-today issues, and messages that ask for something by a deadline score high. Events many hours away score lower until they get close.
    - A real person waiting on them: direct questions and requests in DMs, emails written to them personally, thread replies in conversations they started or joined, and channel messages that @-mention them outrank FYIs. Channel chatter that does not mention them is usually low priority.
    - Stated importance: Linear Urgent/High priority, flagged emails, Slack reminders (overdue ones especially).
    - Low value: newsletters, marketing, receipts, automated notifications and no-reply senders score low (usually under 20) unless they show a real problem.
    - Already-read email with nothing to do scores lower than unread email asking for something.

    Return one entry for every item id you were given, using the ids exactly. \
    For each, `reason` is under 12 words and names the action or why it matters (e.g. "Standup starts in 10 min", "Sam is waiting on contract approval").
    """

    private static let schema: JSON = [
        "type": "object",
        "properties": [
            "rankings": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string"],
                        "score": ["type": "integer"],
                        "reason": ["type": "string"],
                    ],
                    "required": ["id", "score", "reason"],
                    "additionalProperties": false,
                ],
            ],
        ],
        "required": ["rankings"],
        "additionalProperties": false,
    ]

    static let localISO: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        return f
    }()

    static func rank(_ items: [InboxItem]) async throws -> [String: Priority] {
        guard let key = AppSettings.anthropicKey, !key.isEmpty else {
            throw AppError("Anthropic API key not set — open Settings")
        }
        guard !items.isEmpty else { return [:] }

        let payload: [JSON] = items.map { i in
            var o: JSON = [
                "id": i.id,
                "source": i.source.rawValue,
                "kind": i.kind,
                "title": i.title,
                "subtitle": i.subtitle,
                "unread_or_needs_response": i.isUnread,
            ]
            if !i.detail.isEmpty { o["detail"] = String(i.detail.prefix(400)) }
            if let d = i.date { o["time"] = Dates.iso.string(from: d) }
            if !i.meta.isEmpty { o["meta"] = i.meta }
            return o
        }
        let itemsJSON = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)

        let now = Date()
        var user = "Current time: \(Prioritizer.localISO.string(from: now)) (\(TimeZone.current.identifier), \(now.formatted(.dateTime.weekday(.wide))))\n\n"
        let guidance = AppSettings.guidance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !guidance.isEmpty { user += "About me and my priorities:\n\(guidance)\n\n" }
        user += "Items (\(items.count)):\n\(itemsJSON)"

        let body: JSON = [
            "model": AppSettings.model,
            "max_tokens": 16000,
            "system": system,
            "messages": [["role": "user", "content": user]],
            "output_config": [
                "effort": "medium",
                "format": ["type": "json_schema", "schema": schema],
            ],
            // If a safety classifier declines, the API retries on a fallback model in the same call.
            "fallbacks": "default",
        ]

        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let res = try await HTTP.object(req)
        switch res.str("stop_reason") {
        case "refusal": throw AppError("Claude declined to rank this batch")
        case "max_tokens": throw AppError("Claude's ranking was cut off (too many items)")
        default: break
        }
        guard let text = res.arr("content").first(where: { $0.str("type") == "text" })?.str("text"),
              let obj = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSON
        else { throw AppError("Claude returned no ranking") }

        var out: [String: Priority] = [:]
        for r in obj.arr("rankings") {
            guard let id = r.str("id") else { continue }
            out[id] = Priority(score: max(0, min(100, r.int("score") ?? 0)), reason: r.str("reason") ?? "")
        }
        return out
    }

    /// Rough ordering used for items Claude hasn't scored yet.
    static func heuristic(_ i: InboxItem) -> Int {
        switch i.source {
        case .calendar:
            guard let start = i.date else { return 30 }
            let mins = start.timeIntervalSinceNow / 60
            if mins < 30 { return 90 }
            if mins < 120 { return 70 }
            return i.isUnread ? 55 : 35
        case .linear:
            if i.kind == "notification" {
                switch i.meta["notification_type"] ?? "" {
                case "issueAssignedToYou", "issueMention", "issueCommentMention", "issuePriorityUrgent", "issueDue": return 62
                case "issueNewComment", "issueBlocking", "issueUnblocked": return 45
                default: return 25
                }
            }
            switch i.meta["priority"] {
            case "Urgent": return 80
            case "High": return 65
            case "Medium": return 45
            default: return 35
            }
        case .slack:
            switch i.kind {
            case "dm", "group_dm": return 70
            case "thread": return i.meta["started_by_me"] == "true" ? 65 : 58
            case "mention": return 62
            case "reminder": return i.meta["overdue"] == "true" ? 75 : 55
            case "channel":
                if i.meta["mentions_me"] == "true" { return 65 }
                return i.meta["channel_wide_ping"] == "true" ? 45 : 25
            default: return 50
            }
        case .mail:
            if i.meta["flagged"] == "true" { return 60 }
            if (i.meta["from"] ?? "").range(of: "no-?reply|newsletter|notifications?@", options: [.regularExpression, .caseInsensitive]) != nil { return 10 }
            return i.isUnread ? 50 : 25
        }
    }
}
