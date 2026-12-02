import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var store: Store

    @AppStorage("model") private var model = "claude-opus-5-5"
    @AppStorage("pollMinutes") private var pollMinutes = 2.0
    @AppStorage("mailMax") private var mailMax = 40
    @AppStorage("calendarHours") private var calendarHours = 48
    @AppStorage("useMail") private var useMail = true
    @AppStorage("useCalendar") private var useCalendar = true
    @AppStorage("useLinear") private var useLinear = true
    @AppStorage("useSlack") private var useSlack = true
    @AppStorage("calendar.allDay") private var includeAllDay = false
    @AppStorage("guidance") private var guidance = ""
    @AppStorage("rankingEngine") private var rankingEngine = RankingEngine.apple.rawValue

    @StateObject private var m = SettingsModel()

    var body: some View {
        Form {
            Section {
                ForEach(ItemSource.allCases) { source in
                    serviceRow(source)
                    if binding(for: source).wrappedValue {
                        serviceSettings(source)
                    }
                }
            } header: {
                Text("Services")
            } footer: {
                Text("Turned-off services aren't fetched or ranked and don't appear in the list. Counts are active items, not including snoozed ones.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Rank with", selection: $rankingEngine) {
                    ForEach(RankingEngine.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .onChange(of: rankingEngine) { _, _ in save(); store.forceRerank() }
                if rankingEngine == RankingEngine.apple.rawValue {
                    if let problem = AppleRanker.unavailableReason {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } else {
                        Label("Runs privately on this Mac", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                } else {
                    SecureField("Anthropic API key", text: $m.anthropicKey)
                    TextField("Model", text: $model)
                }
                TextField("About me / what matters most (optional)", text: $guidance, axis: .vertical)
                    .lineLimit(2...5)
                Button("Re-rank now") { save(); store.forceRerank() }
            } header: {
                Text("Ranking")
            } footer: {
                Text(rankingEngine == RankingEngine.apple.rawValue
                     ? "Apple's on-device model is free and nothing leaves your Mac. Claude ranks more accurately but needs an API key from platform.claude.com and sends item text to Anthropic."
                     : "Item titles and previews are sent to the Anthropic API. Usage is billed to your Console account.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("General") {
                Stepper("Refresh every \(pollMinutes, specifier: "%.0f") min", value: $pollMinutes, in: 1...30, step: 1)
                Toggle("Launch at login", isOn: $m.launchAtLogin)
                    .onChange(of: m.launchAtLogin) { _, on in
                        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
                        catch { m.status = error.localizedDescription }
                    }
            }

            HStack {
                Button("Quit Today") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
                Spacer()
                if let status = m.status { Text(status).font(.caption).foregroundStyle(.secondary) }
                Button("Save") {
                    save()
                    m.status = "Saved"
                    Task { await store.refresh() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, idealWidth: 520, maxWidth: 700, minHeight: 360, idealHeight: 760)
        .onAppear(perform: load)
    }

    // MARK: Services

    private func binding(for s: ItemSource) -> Binding<Bool> {
        switch s {
        case .mail: $useMail
        case .calendar: $useCalendar
        case .linear: $useLinear
        case .slack: $useSlack
        }
    }

    private func serviceRow(_ s: ItemSource) -> some View {
        let on = binding(for: s)
        return HStack(spacing: 10) {
            SourceIcon(source: s, size: 24)
                .opacity(on.wrappedValue ? 1 : 0.4)
            Text(s.label)
            Spacer()
            serviceStatus(s, on: on.wrappedValue)
            Toggle(s.label, isOn: on)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .onChange(of: on.wrappedValue) { _, _ in
                    save()
                    store.servicesChanged()
                }
        }
    }

    @ViewBuilder
    private func serviceStatus(_ s: ItemSource, on: Bool) -> some View {
        let missingKey = s == .linear ? m.linearKey.isEmpty : (s == .slack ? m.slackToken.isEmpty : false)
        if !on {
            Text("Off").foregroundStyle(.tertiary)
        } else if missingKey {
            Text("Add key").foregroundStyle(.secondary)
        } else if s == .mail && store.mailPaused {
            Label("Paused", systemImage: "pause.circle")
                .foregroundStyle(.secondary)
                .help(store.notes[.mail] ?? "Mail is closed. Open Mail to update your emails.")
        } else if let error = store.errors[s] {
            Label("Error", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .help(error)
        } else if store.lastUpdated == nil || (store.isRefreshing && store.count(for: s) == 0) {
            ProgressView().controlSize(.mini)
        } else {
            let n = store.count(for: s)
            Text("\(n) active")
                .monospacedDigit()
                .foregroundStyle(n > 0 ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().fill(n > 0 ? s.tint.opacity(0.15) : Color.secondary.opacity(0.1)))
        }
    }

    /// Each service's own settings, shown under it while it's switched on: connection key first, then options.
    @ViewBuilder
    private func serviceSettings(_ s: ItemSource) -> some View {
        switch s {
        case .mail:
            subRow(symbol: "tray.full") {
                Stepper("Conversations: \(mailMax)", value: $mailMax, in: 10...200, step: 10)
            }
            subNote("Reads the Mail app on this Mac, so every account in System Settings → Internet Accounts is included. Updates only while Mail is open; Today never opens Mail itself.")
        case .calendar:
            subRow(symbol: "clock") {
                Stepper("Look ahead: \(calendarHours)h", value: $calendarHours, in: 12...168, step: 12)
            }
            allDayRow
            subNote("Reads the Calendar app on this Mac. macOS asks for permission the first time.")
        case .linear:
            subRow(symbol: "key") {
                SecureField("Personal API key", text: $m.linearKey, prompt: Text("lin_api_…"))
                    .onSubmit { save(); store.servicesChanged() }
            }
            subNote("Linear → Settings → Security & access → Personal API keys.")
            ForEach(LinearFeed.allCases) { feed in linearFeedRow(feed) }
        case .slack:
            subRow(symbol: "key") {
                SecureField("User OAuth token", text: $m.slackToken, prompt: Text("xoxp-…"))
                    .onSubmit { save(); store.servicesChanged() }
            }
            subNote("Scopes: search:read, im:read, im:history, mpim:read, mpim:history, channels:read, channels:history, groups:read, groups:history, users:read, stars:read, reminders:read.")
            ForEach(SlackFeed.allCases) { feed in slackFeedRow(feed) }
        }
    }

    /// An indented row under a service, lined up with the feed toggles.
    private func subRow<Content: View>(symbol: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            content()
        }
        .font(.callout)
        .padding(.leading, 34)
    }

    /// Small help text under a service's settings.
    private func subNote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 60)
    }

    private func slackFeedRow(_ f: SlackFeed) -> some View {
        let on = Binding<Bool>(
            get: { m.slackFeeds[f] ?? true },
            set: { m.slackFeeds[f] = $0; UserDefaults.standard.set($0, forKey: f.defaultsKey) })
        let ready = !m.slackToken.isEmpty && store.lastUpdated != nil && (store.errors[.slack] == nil || store.count(for: f) > 0)
        return subToggleRow(f.label, symbol: f.symbol, isOn: on, count: ready ? store.count(for: f) : nil, tint: ItemSource.slack.tint)
    }

    private func linearFeedRow(_ f: LinearFeed) -> some View {
        let on = Binding<Bool>(
            get: { m.linearFeeds[f] ?? true },
            set: { m.linearFeeds[f] = $0; UserDefaults.standard.set($0, forKey: f.defaultsKey) })
        let ready = !m.linearKey.isEmpty && store.lastUpdated != nil && (store.errors[.linear] == nil || store.count(for: f) > 0)
        return subToggleRow(f.label, symbol: f.symbol, isOn: on, count: ready ? store.count(for: f) : nil, tint: ItemSource.linear.tint)
    }

    private var allDayRow: some View {
        let ready = store.lastUpdated != nil && store.errors[.calendar] == nil
        return subToggleRow("All-day events", symbol: "sun.max", isOn: $includeAllDay,
                            count: ready ? store.allDayEventCount : nil, tint: ItemSource.calendar.tint)
    }

    /// An indented on/off row under a service, with an optional live count.
    private func subToggleRow(_ label: String, symbol: String, isOn on: Binding<Bool>, count: Int?, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(label).foregroundStyle(on.wrappedValue ? .primary : .secondary)
            Spacer()
            if !on.wrappedValue {
                Text("Off").foregroundStyle(.tertiary)
            } else if let n = count {
                Text("\(n)")
                    .monospacedDigit()
                    .foregroundStyle(n > 0 ? .primary : .secondary)
                    .frame(minWidth: 22)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(n > 0 ? tint.opacity(0.15) : Color.secondary.opacity(0.1)))
            }
            Toggle(label, isOn: on)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .onChange(of: on.wrappedValue) { _, _ in store.servicesChanged() }
        }
        .font(.callout)
        .padding(.leading, 34)
    }

    private func load() {
        m.anthropicKey = Keychain.get(SecretKey.anthropic) ?? ""
        m.linearKey = Keychain.get(SecretKey.linear) ?? ""
        m.slackToken = Keychain.get(SecretKey.slack) ?? ""
        for f in SlackFeed.allCases { m.slackFeeds[f] = AppSettings.isEnabled(f) }
        for f in LinearFeed.allCases { m.linearFeeds[f] = AppSettings.isEnabled(f) }
    }

    private func save() {
        Keychain.set(SecretKey.anthropic, m.anthropicKey)
        Keychain.set(SecretKey.linear, m.linearKey)
        Keychain.set(SecretKey.slack, m.slackToken)
    }
}

/// Form state kept in an ObservableObject (the Command Line Tools SDK lacks the @State macro plugin).
@MainActor
final class SettingsModel: ObservableObject {
    @Published var anthropicKey = ""
    @Published var linearKey = ""
    @Published var slackToken = ""
    @Published var slackFeeds: [SlackFeed: Bool] = [:]
    @Published var linearFeeds: [LinearFeed: Bool] = [:]
    @Published var status: String?
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
}
