import Foundation
import Security

enum SecretKey {
    static let anthropic = "anthropicKey"
    static let linear = "linearKey"
    static let slack = "slackToken"
}

/// Secrets live in the login Keychain; reads are cached in memory.
enum Keychain {
    private static let service = "local.prio"
    private static let lock = NSLock()
    private static var cache: [String: String?] = [:]

    static func get(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        var value: String? = nil
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data {
            value = String(data: d, encoding: .utf8)
        }
        cache[key] = value
        return value
    }

    static func set(_ key: String, _ value: String?) {
        lock.lock(); defer { lock.unlock() }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(base as CFDictionary)
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            cache[key] = .some(nil)
            return
        }
        var add = base
        add[kSecValueData as String] = Data(trimmed.utf8)
        SecItemAdd(add as CFDictionary, nil)
        cache[key] = trimmed
    }
}

/// Non-secret preferences (UserDefaults). Keys match the @AppStorage keys in SettingsView.
enum RankingEngine: String, CaseIterable, Identifiable {
    case apple, claude
    var id: String { rawValue }
    var label: String {
        switch self {
        case .apple: "Apple Intelligence (on-device, free)"
        case .claude: "Claude (Anthropic API key)"
        }
    }
    var shortName: String { self == .apple ? "Apple Intelligence" : "Claude" }
}

/// The kinds of Slack activity Today can pull in, each switchable in Settings → Services.
enum SlackFeed: String, CaseIterable, Identifiable {
    case dms, channels, threads, mentions, reminders
    var id: String { rawValue }

    var label: String {
        switch self {
        case .dms: "Unread direct messages"
        case .channels: "Channels with unread messages"
        case .threads: "Unread threads"
        case .mentions: "Mentions in channels and threads"
        case .reminders: "Messages with reminders"
        }
    }

    var symbol: String {
        switch self {
        case .dms: "bubble.left.and.bubble.right"
        case .channels: "number"
        case .threads: "text.bubble"
        case .mentions: "at"
        case .reminders: "alarm"
        }
    }

    /// InboxItem.kind values this feed produces.
    var kinds: Set<String> {
        switch self {
        case .dms: ["dm", "group_dm"]
        case .channels: ["channel"]
        case .threads: ["thread"]
        case .mentions: ["mention"]
        case .reminders: ["reminder"]
        }
    }

    var defaultsKey: String { "slack.\(rawValue)" }

    static func feed(forKind kind: String) -> SlackFeed? { allCases.first { $0.kinds.contains(kind) } }
}

/// The kinds of Linear activity Today can pull in, each switchable in Settings → Services.
enum LinearFeed: String, CaseIterable, Identifiable {
    case issues, inbox
    var id: String { rawValue }

    var label: String {
        switch self {
        case .issues: "Issues assigned to me"
        case .inbox: "Unread inbox notifications"
        }
    }

    var symbol: String {
        switch self {
        case .issues: "person.crop.circle.badge.checkmark"
        case .inbox: "tray"
        }
    }

    var kinds: Set<String> {
        switch self {
        case .issues: ["issue"]
        case .inbox: ["notification"]
        }
    }

    var defaultsKey: String { "linear.\(rawValue)" }

    static func feed(forKind kind: String) -> LinearFeed? { allCases.first { $0.kinds.contains(kind) } }
}

enum AppSettings {
    private static var d: UserDefaults { .standard }

    static var model: String {
        let m = d.string(forKey: "model")?.trimmingCharacters(in: .whitespaces) ?? ""
        return m.isEmpty ? "claude-opus-5-5" : m
    }
    static var pollMinutes: Double { let v = d.double(forKey: "pollMinutes"); return v > 0 ? v : 2 }
    static var mailMax: Int { let v = d.integer(forKey: "mailMax"); return v > 0 ? v : 40 }
    static func isEnabled(_ s: ItemSource) -> Bool { d.object(forKey: s.enabledKey) as? Bool ?? true }
    static func isEnabled(_ f: SlackFeed) -> Bool { d.object(forKey: f.defaultsKey) as? Bool ?? true }
    static var includeAllDayEvents: Bool { d.bool(forKey: "calendar.allDay") }
    static func isEnabled(_ f: LinearFeed) -> Bool { d.object(forKey: f.defaultsKey) as? Bool ?? true }
    static var calendarHours: Int { let v = d.integer(forKey: "calendarHours"); return v > 0 ? v : 48 }
    static var guidance: String { d.string(forKey: "guidance") ?? "" }
    static var rankingEngine: RankingEngine { RankingEngine(rawValue: d.string(forKey: "rankingEngine") ?? "") ?? .apple }

    static var anthropicKey: String? {
        if let k = Keychain.get(SecretKey.anthropic), !k.isEmpty { return k }
        return ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"]
    }
}
