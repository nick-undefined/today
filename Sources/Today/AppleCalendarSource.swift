import EventKit
import Foundation

/// Upcoming events from every calendar in the macOS Calendar app (iCloud, Google, Exchange, …) via EventKit.
enum AppleCalendarSource {
    private static let store = EKEventStore()
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let videoHosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "webex.com", "around.co", "whereby.com"]

    static func fetch() async throws -> [InboxItem] {
        var status = EKEventStore.authorizationStatus(for: .event)
        if status == .notDetermined {
            _ = try await store.requestFullAccessToEvents()
            status = EKEventStore.authorizationStatus(for: .event)
        }
        guard status == .fullAccess else {
            throw AppError("Allow Calendar access in System Settings → Privacy & Security → Calendars")
        }

        let now = Date()
        let end = now.addingTimeInterval(Double(AppSettings.calendarHours) * 3600)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }

        // All-day events are fetched with their own cap so they never crowd out timed ones; whether they're shown
        // is decided by the Calendar → All-day events switch in Settings (see Store.all).
        let picked = Array(events.filter { !$0.isAllDay }.prefix(80)) + Array(events.filter(\.isAllDay).prefix(20))
        return picked.compactMap { e in
            guard e.status != .canceled else { return nil }
            let me = e.attendees?.first { $0.isCurrentUser }
            if me?.participantStatus == .declined { return nil }

            var when: String
            if e.isAllDay {
                when = e.startDate.formatted(.dateTime.weekday().month().day()) + " · all day"
            } else {
                when = e.startDate.formatted(.dateTime.weekday().hour().minute())
                    + "–" + e.endDate.formatted(.dateTime.hour().minute())
            }
            if let loc = e.location, !loc.isEmpty { when += " · \(loc)" }

            let video = videoLink(e)
            var meta: [String: String] = [
                "start": Dates.iso.string(from: e.startDate),
                "end": Dates.iso.string(from: e.endDate),
                "all_day": e.isAllDay ? "true" : "false",
                "calendar": e.calendar.title,
                "attendee_count": "\(e.attendees?.count ?? 0)",
            ]
            if let me { meta["my_rsvp"] = rsvp(me.participantStatus) }
            if let org = e.organizer?.name { meta["organizer"] = org }
            if video != nil { meta["video_call"] = "true" }

            let id = e.calendarItemIdentifier
            // Recurring events share an identifier, so key each occurrence by its start time too.
            let occurrence = Int(e.startDate.timeIntervalSince1970)
            let showURL = e.eventIdentifier.flatMap {
                URL(string: "ical://ekevent/\($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0)?method=show&options=more")
            }

            if let showURL { meta["show_url"] = showURL.absoluteString }

            return InboxItem(
                id: "calendar:\(id):\(occurrence)",
                source: .calendar,
                kind: "event",
                title: e.title?.isEmpty == false ? e.title! : "(untitled event)",
                subtitle: when,
                detail: String((e.notes ?? "").prefix(300)),
                date: e.startDate,
                url: video ?? showURL,
                isUnread: me?.participantStatus == .pending,
                version: Dates.iso.string(from: e.lastModifiedDate ?? e.startDate),
                meta: meta
            )
        }
    }

    private static func videoLink(_ e: EKEvent) -> URL? {
        if let u = e.url, videoHosts.contains(where: { u.host?.contains($0) == true }) { return u }
        for text in [e.location, e.notes].compactMap({ $0 }) {
            let matches = linkDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
            if let u = matches.compactMap(\.url).first(where: { u in videoHosts.contains { u.host?.contains($0) == true } }) {
                return u
            }
        }
        return nil
    }

    private static func rsvp(_ s: EKParticipantStatus) -> String {
        switch s {
        case .pending: "needsAction"
        case .accepted: "accepted"
        case .tentative: "tentative"
        case .declined: "declined"
        default: "unknown"
        }
    }
}
