import AppKit
import Foundation
import SwiftUI

@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    @Published private(set) var items: [InboxItem] = []
    /// Items the user snoozed; only shown in the panel while `showSnoozed` is on.
    @Published private(set) var snoozedItems: [InboxItem] = []
    @Published private(set) var showSnoozed = false
    @Published private(set) var errors: [ItemSource: String] = [:]
    @Published private(set) var rankError: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isRanking = false
    @Published private(set) var lastUpdated: Date?
    /// Informational (non-error) status per source, e.g. Mail paused because the app is closed.
    @Published private(set) var notes: [ItemSource: String] = [:]
    @Published private(set) var mailPaused = false
    private var mailFetchedAt: Date?
    private var launchObserver: NSObjectProtocol?

    private var raw: [ItemSource: [InboxItem]] = [:]
    private var priorities: [String: Priority] = [:]   // keyed by InboxItem.rankKey
    private var lastRankAt = Date.distantPast
    private var lastFullRankAt = Date.distantPast
    private var rankTask: Task<Void, Never>?
    private var loopTask: Task<Void, Never>?
    /// Snoozed items (by rankKey) and when each snooze ends. An item comes back when its snooze ends
    /// (or sooner, if the item changes).
    private var snoozed: [String: Date] {
        didSet { UserDefaults.standard.set(snoozed.mapValues(\.timeIntervalSince1970), forKey: "snoozedUntil") }
    }
    /// Keys whose snooze hasn't ended yet.
    private var snoozedNow: Set<String> {
        let now = Date()
        return Set(snoozed.filter { $0.value > now }.keys)
    }
    private var expiryTask: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

    private let mail = AppleMailSource()
    private let slack = SlackSource()

    /// Re-rank at least this often, since calendar urgency changes as time passes.
    private let rerankInterval: TimeInterval = 20 * 60
    /// Don't call Claude more often than this.
    private let minRankGap: TimeInterval = 45

    private init() {
        let now = Date()
        let saved = UserDefaults.standard.dictionary(forKey: "snoozedUntil") as? [String: Double] ?? [:]
        var restored = saved.mapValues { Date(timeIntervalSince1970: $0) }.filter { $0.value > now }
        // Items hidden "for today" by earlier versions become snoozed for the rest of today.
        let legacy = UserDefaults.standard.dictionary(forKey: "hiddenToday") as? [String: Double] ?? [:]
        let tonight = SnoozeDuration.restOfToday.end(from: now)
        for (key, t) in legacy where Calendar.current.isDateInToday(Date(timeIntervalSince1970: t)) {
            restored[key] = restored[key] ?? tonight
        }
        snoozed = restored
        UserDefaults.standard.removeObject(forKey: "hiddenToday")
        UserDefaults.standard.removeObject(forKey: "dismissed")
        // Pick up email as soon as Mail is opened, instead of waiting for the next poll.
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == ItemSource.mail.appBundleID else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))   // give Mail a moment to load its mailboxes
                while Store.shared.isRefreshing { try? await Task.sleep(for: .milliseconds(300)) }
                await Store.shared.refresh()
            }
        }
    }

    /// Asking Mail for anything launches it, so Today only reads email while Mail is already open.
    static var isMailRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: ItemSource.mail.appBundleID).isEmpty
    }


    /// Wakes when the next snooze ends to bring that item back. Also checks on wake from sleep,
    /// since a timer doesn't fire while the Mac is asleep.
    private func scheduleSnoozeExpiry() {
        expiryTask?.cancel()
        let now = Date()
        guard let next = snoozed.values.filter({ $0 > now }).min() else { return }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(next.timeIntervalSince(now) + 0.5))
            guard !Task.isCancelled else { return }
            self?.endExpiredSnoozes()
        }
    }

    private func endExpiredSnoozes() {
        let now = Date()
        let active = snoozed.filter { $0.value > now }
        if active.count != snoozed.count { snoozed = active }
        if snoozedNow.isEmpty { showSnoozed = false }
        rebuild()
        scheduleRankingIfNeeded()   // newly visible items may need scoring
        scheduleSnoozeExpiry()
    }

    func start() {
        scheduleSnoozeExpiry()
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { _ in
                Task { @MainActor in
                    Store.shared.endExpiredSnoozes()
                }
            }
        }
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                let minutes = AppSettings.pollMinutes
                try? await Task.sleep(for: .seconds(minutes * 60))
            }
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let mailOn = Self.isActive(.mail)
        let mailPausedNow = mailOn && !Self.isMailRunning
        let calendarOn = Self.isActive(.calendar)
        let linearOn = Self.isActive(.linear)
        let slackOn = Self.isActive(.slack)
        let mail = self.mail, slack = self.slack

        async let g: Result<[InboxItem], Error>? = mailOn && !mailPausedNow ? Self.capture { try await mail.fetch() } : nil
        async let c: Result<[InboxItem], Error>? = calendarOn ? Self.capture { try await AppleCalendarSource.fetch() } : nil
        async let l: Result<[InboxItem], Error>? = linearOn ? Self.capture { try await LinearSource.fetch() } : nil
        async let s: Result<[InboxItem], Error>? = slackOn ? Self.capture { try await slack.fetch() } : nil
        let results: [(ItemSource, Result<[InboxItem], Error>?)] = await [(.mail, g), (.calendar, c), (.linear, l), (.slack, s)]

        for (source, result) in results {
            if source == .mail && mailPausedNow {
                // Keep the last emails Today saw, and say so, rather than launching Mail.
                errors[.mail] = nil
                notes[.mail] = mailFetchedAt.map {
                    "Mail is closed. Showing emails from \($0.formatted(date: .omitted, time: .shortened)); open Mail to update."
                } ?? "Mail is closed. Open Mail to include your emails."
                continue
            }
            if source == .mail { notes[.mail] = nil }
            switch result {
            case .none:
                raw[source] = nil
                errors[source] = nil
            case .success(let list):
                raw[source] = list
                errors[source] = nil
                if source == .mail { mailFetchedAt = Date() }
            case .failure(let e):
                errors[source] = e.localizedDescription   // keep last good data
            }
        }
        if errors[.linear] == nil, linearOn, !LinearSource.warnings.isEmpty {
            errors[.linear] = LinearSource.warnings.joined(separator: "; ")
        }
        let slackWarnings = await slack.warnings
        if errors[.slack] == nil, !slackWarnings.isEmpty {
            errors[.slack] = slackWarnings.joined(separator: "; ")
        }

        // Forget snoozes for items that no longer exist (archived, done, or changed since) — but only
        // after a clean fetch of every source, so a failed or not-yet-loaded source doesn't unsnooze things.
        mailPaused = mailPausedNow
        if errors.isEmpty && !mailPausedNow {
            let live = Set(all.map(\.rankKey))
            let now = Date()
            let kept = snoozed.filter { live.contains($0.key) && $0.value > now }
            if kept.count != snoozed.count { snoozed = kept }
        }

        lastUpdated = Date()
        rebuild()
        scheduleRankingIfNeeded()
    }

    /// Switched on in Settings and, for Linear and Slack, has a key saved.
    static func isActive(_ s: ItemSource) -> Bool {
        guard AppSettings.isEnabled(s) else { return false }
        if let key = s.needsCredential { return !(Keychain.get(key) ?? "").isEmpty }
        return true
    }

    /// Called when a service is switched on or off in Settings: drops a switched-off service's items at once,
    /// then refreshes (immediately if idle, otherwise right after the refresh in progress).
    func servicesChanged() {
        for s in ItemSource.allCases where !Self.isActive(s) {
            raw[s] = nil
            errors[s] = nil
            notes[s] = nil
        }
        if !Self.isActive(.mail) { mailPaused = false }
        rebuild()
        Task {
            while isRefreshing { try? await Task.sleep(for: .milliseconds(200)) }
            await refresh()
        }
    }

    /// Visible (not snoozed) items for one service, for the counts in Settings.
    func count(for s: ItemSource) -> Int { items.filter { $0.source == s }.count }
    var allDayEventCount: Int { items.filter { $0.source == .calendar && $0.meta["all_day"] == "true" }.count }
    func count(for f: LinearFeed) -> Int { items.filter { $0.source == .linear && f.kinds.contains($0.kind) }.count }
    func count(for f: SlackFeed) -> Int { items.filter { $0.source == .slack && f.kinds.contains($0.kind) }.count }

    func snooze(_ item: InboxItem, for duration: SnoozeDuration) {
        snoozed[item.rankKey] = duration.end(from: Date())
        rebuild()
        scheduleSnoozeExpiry()
    }

    /// Whether this item is snoozed right now (checked live, so a row never acts on a stale state).
    func isSnoozed(_ item: InboxItem) -> Bool { snoozedNow.contains(item.rankKey) }

    /// When this item's snooze ends, if it's snoozed.
    func snoozeEnd(_ item: InboxItem) -> Date? {
        snoozed[item.rankKey].flatMap { $0 > Date() ? $0 : nil }
    }

    func unsnooze(_ item: InboxItem) {
        snoozed.removeValue(forKey: item.rankKey)
        rebuild()
        scheduleRankingIfNeeded()
        scheduleSnoozeExpiry()
    }

    func toggleShowSnoozed() {
        withAnimation(.snappy) { showSnoozed.toggle() }
    }

    func forceRerank() {
        lastRankAt = .distantPast
        lastFullRankAt = .distantPast
        priorities = [:]
        rebuild()
        scheduleRankingIfNeeded()
    }

    // MARK: - Ranking

    /// Everything fetched, minus Slack feeds that are switched off (so switching one off takes effect at once).
    private var all: [InboxItem] {
        raw.values.flatMap { $0 }.filter { item in
            if item.source == .calendar, item.meta["all_day"] == "true" { return AppSettings.includeAllDayEvents }
            if item.source == .linear, let feed = LinearFeed.feed(forKind: item.kind) { return AppSettings.isEnabled(feed) }
            guard item.source == .slack, let feed = SlackFeed.feed(forKind: item.kind) else { return true }
            return AppSettings.isEnabled(feed)
        }
    }

    private func scheduleRankingIfNeeded() {
        let current = all
        guard !current.isEmpty, rankTask == nil else { return }
        let hasUnranked = current.contains { priorities[$0.rankKey] == nil }
        let stale = Date().timeIntervalSince(lastFullRankAt) > rerankInterval
        guard hasUnranked || stale else { return }

        let wait = max(0, minRankGap - Date().timeIntervalSince(lastRankAt))
        rankTask = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            await self?.runRanking()
        }
    }

    private func runRanking() async {
        defer { rankTask = nil }
        let snoozedKeys = snoozedNow
        let snapshot = all.filter { !snoozedKeys.contains($0.rankKey) }
        guard !snapshot.isEmpty else { return }
        isRanking = true
        defer { isRanking = false }
        let engine = AppSettings.rankingEngine
        // Claude scores the whole list relative to itself, so it always ranks everything. The on-device model
        // scores against an absolute rubric, so only new or changed items need scoring between full passes.
        let full = engine == .claude || priorities.isEmpty || Date().timeIntervalSince(lastFullRankAt) > rerankInterval
        let toRank = full ? snapshot : snapshot.filter { priorities[$0.rankKey] == nil }
        guard !toRank.isEmpty else { return }
        do {
            let byID: [String: Priority]
            switch engine {
            case .apple: byID = try await AppleRanker.rank(toRank)
            case .claude: byID = try await Prioritizer.rank(toRank)
            }
            let live = Set(snapshot.map(\.rankKey))
            var next = full ? [:] : priorities.filter { live.contains($0.key) }
            for item in toRank {
                next[item.rankKey] = byID[item.id]
                    ?? Priority(score: Prioritizer.heuristic(item), reason: "", estimated: true)
            }
            priorities = next
            rankError = nil
            if full { lastFullRankAt = Date() }
        } catch {
            rankError = "\(engine.shortName): \(error.localizedDescription)"
        }
        lastRankAt = Date()
        rebuild()
        // Items that arrived while the model was thinking get ranked on the next pass.
        if all.contains(where: { priorities[$0.rankKey] == nil && !snoozedNow.contains($0.rankKey) }), rankError == nil {
            scheduleRankingIfNeeded()
        }
    }

    private func rebuild() {
        var list = all
        for i in list.indices {
            if let p = priorities[list[i].rankKey] {
                list[i].score = p.score
                list[i].reason = p.estimated ? nil : p.reason
                list[i].rankedByAI = !p.estimated
            } else {
                list[i].score = Prioritizer.heuristic(list[i])
                list[i].reason = nil
                list[i].rankedByAI = false
            }
        }
        list.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
        }
        let snoozedKeys = snoozedNow
        // Snoozed items are listed by when they come back, soonest first.
        let snoozedList = list.filter { snoozedKeys.contains($0.rankKey) }
            .sorted { (snoozed[$0.rankKey] ?? .distantFuture) < (snoozed[$1.rankKey] ?? .distantFuture) }
        if snoozedList.isEmpty { showSnoozed = false }
        withAnimation(.snappy) {
            items = list.filter { !snoozedKeys.contains($0.rankKey) }
            snoozedItems = snoozedList
        }
    }

    #if DEBUG
    /// Test hook for rendering the panel with sample data outside the app.
    func debugLoad(_ items: [InboxItem], priorities p: [String: Priority]) {
        raw = Dictionary(grouping: items, by: \.source)
        priorities = Dictionary(uniqueKeysWithValues: items.compactMap { i in p[i.id].map { (i.rankKey, $0) } })
        lastUpdated = Date().addingTimeInterval(-60)
        rebuild()
    }
    #endif

    private static func capture(_ f: () async throws -> [InboxItem]) async -> Result<[InboxItem], Error> {
        do { return .success(try await f()) } catch { return .failure(error) }
    }
}
