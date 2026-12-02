import Foundation

enum ItemSource: String, Codable, CaseIterable, Identifiable {
    case mail, calendar, linear, slack
    var id: String { rawValue }

    var label: String {
        switch self {
        case .mail: "Mail"
        case .calendar: "Calendar"
        case .linear: "Linear"
        case .slack: "Slack"
        }
    }

    /// UserDefaults key for the service's on/off switch in Settings.
    var enabledKey: String {
        switch self {
        case .mail: "useMail"
        case .calendar: "useCalendar"
        case .linear: "useLinear"
        case .slack: "useSlack"
        }
    }

    /// Linear and Slack also need a key before they can be fetched.
    var needsCredential: String? {
        switch self {
        case .linear: SecretKey.linear
        case .slack: SecretKey.slack
        default: nil
        }
    }

    var symbol: String {
        switch self {
        case .mail: "envelope.fill"
        case .calendar: "calendar"
        case .linear: "checklist"
        case .slack: "number"
        }
    }
}

struct InboxItem: Identifiable, Hashable {
    let id: String            // stable, e.g. "mail:<conversation hash>"
    let source: ItemSource
    var kind: String          // email, event, issue, dm, mention, saved
    var title: String
    var subtitle: String
    var detail: String        // body/snippet, sent to Claude for ranking
    var date: Date?
    var url: URL?
    var isUnread: Bool
    var version: String       // changes when the underlying item changes
    var meta: [String: String] = [:]

    // Filled in by Store
    var score: Int = 0
    var reason: String? = nil
    var rankedByAI = false

    var rankKey: String { "\(id)#\(version)" }
}

struct Priority: Codable {
    var score: Int
    var reason: String
    /// True when the AI couldn't score this item and the built-in estimate was used instead.
    var estimated = false
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - HTTP helpers

struct HTTPError: LocalizedError {
    let status: Int
    let body: String
    var errorDescription: String? { "HTTP \(status): \(body.prefix(240))" }
}

enum HTTP {
    static func data(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw HTTPError(status: code, body: String(decoding: data, as: UTF8.self))
        }
        return data
    }

    static func object(_ req: URLRequest) async throws -> [String: Any] {
        let d = try await data(req)
        guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw AppError("Unexpected response from \(req.url?.host ?? "server")")
        }
        return o
    }

    static func formBody(_ params: [String: String]) -> Data {
        var c = URLComponents()
        c.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        // URLComponents leaves "+" unescaped, which form decoding treats as a space.
        let encoded = (c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
        return Data(encoded.utf8)
    }
}

typealias JSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? { self[k] as? String }
    func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
    func bool(_ k: String) -> Bool? { (self[k] as? NSNumber)?.boolValue }
    func obj(_ k: String) -> JSON? { self[k] as? JSON }
    func arr(_ k: String) -> [JSON] { self[k] as? [JSON] ?? [] }
}

enum Dates {
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        return isoFrac.date(from: s) ?? iso.date(from: s) ?? day.date(from: s)
    }
}

/// Runs `f` over `xs` with at most `limit` tasks in flight, dropping nils.
func mapConcurrent<T, R>(_ xs: [T], limit: Int, _ f: @escaping (T) async -> R?) async -> [R] {
    var results: [R] = []
    var i = 0
    while i < xs.count {
        let chunk = Array(xs[i..<Swift.min(i + limit, xs.count)])
        await withTaskGroup(of: R?.self) { g in
            for x in chunk { g.addTask { await f(x) } }
            for await r in g { if let r { results.append(r) } }
        }
        i += limit
    }
    return results
}

extension String {
    var htmlDecoded: String {
        self.replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// How long a snoozed item stays out of the list.
enum SnoozeDuration: CaseIterable, Identifiable {
    case oneHour, fourHours, restOfToday
    var id: Self { self }

    var label: String {
        switch self {
        case .oneHour: "1 hour"
        case .fourHours: "4 hours"
        case .restOfToday: "Rest of today"
        }
    }

    func end(from now: Date) -> Date {
        switch self {
        case .oneHour: now.addingTimeInterval(3600)
        case .fourHours: now.addingTimeInterval(4 * 3600)
        case .restOfToday:
            // Midnight tonight (by the calendar, so it's right on daylight-saving days too).
            Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now))
                ?? now.addingTimeInterval(86_400)
        }
    }
}
