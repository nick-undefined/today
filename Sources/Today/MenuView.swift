import SwiftUI

// MARK: - Grouping

enum Urgency: CaseIterable, Identifiable {
    case now, today, later
    var id: Self { self }

    init(score: Int) {
        switch score {
        case 75...: self = .now
        case 40..<75: self = .today
        default: self = .later
        }
    }

    var title: String {
        switch self {
        case .now: "Act now"
        case .today: "Today"
        case .later: "Later"
        }
    }

    var dot: Color {
        switch self {
        case .now: .red
        case .today: .orange
        case .later: .secondary
        }
    }
}

extension ItemSource {
    /// Tile colours: Mail blue, Calendar red, Linear indigo, Slack aubergine.
    var tint: Color {
        switch self {
        case .mail: Color(red: 0.12, green: 0.53, blue: 0.96)
        case .calendar: Color(red: 1.00, green: 0.23, blue: 0.19)
        case .linear: Color(red: 0.37, green: 0.42, blue: 0.82)
        case .slack: Color(red: 0.29, green: 0.08, blue: 0.29)
        }
    }
}

/// View-local state kept in an ObservableObject (the Command Line Tools SDK lacks the @State macro plugin).
@MainActor
final class MenuUIState: ObservableObject {
    @Published var hoveredID: String? = nil
    /// Measured height of the whole list, and of the list down to the bottom of its 10th row.
    @Published var contentHeight: CGFloat = 0
    @Published var tenRowHeight: CGFloat = 0
}

// MARK: - Panel

struct MenuView: View {
    @EnvironmentObject var store: Store
    @Environment(\.openWindow) private var openWindow
    @StateObject private var ui = MenuUIState()

    private var visible: [InboxItem] { store.items }

    private var visibleSnoozed: [InboxItem] { store.showSnoozed ? store.snoozedItems : [] }

    /// Rows in on-screen order: the ranked list (highest score first), then any shown snoozed items.
    private var displayedRows: [InboxItem] { visible + visibleSnoozed }

    /// The list grows with its rows up to 10, then scrolls.
    private static let maxVisibleRows = 10
    private var tenthRowID: String? {
        let rows = displayedRows
        return rows.count > Self.maxVisibleRows ? rows[Self.maxVisibleRows - 1].id : nil
    }
    private var listHeight: CGFloat {
        guard tenthRowID != nil, ui.tenRowHeight > 0 else { return ui.contentHeight }
        return min(ui.contentHeight, ui.tenRowHeight)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if visible.isEmpty && visibleSnoozed.isEmpty {
                empty
            } else {
                ScrollView {
                    // A plain VStack (not lazy) so every row is laid out and the list can be measured.
                    VStack(alignment: .leading, spacing: 1) {
                        // One list, already sorted highest priority first by the store.
                        ForEach(visible) { item in
                            ItemRow(item: item, faded: Urgency(score: item.score) == .later)
                                .id("row:\(item.id)")
                                .modifier(TenthRowMeasure(isTenth: item.id == tenthRowID))
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        .padding(.top, 2)
                        snoozedSection
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .coordinateSpace(.named("list"))
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { ui.contentHeight = $0 }
                }
                .frame(height: listHeight)
                .scrollIndicators(tenthRowID == nil ? .never : .visible)
            }
            if hasFooterContent {
                footer
            } else {
                Spacer().frame(height: 6)
            }
        }
        .frame(width: 400)
        .animation(.snappy, value: listHeight)
        .environmentObject(ui)
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text("Today").font(.headline)
                        if store.isRanking {
                            ProgressView().controlSize(.mini)
                                .help("Ranking with \(AppSettings.rankingEngine.shortName)…")
                        }
                    }
                    if store.lastUpdated != nil {
                        // Re-evaluated every 30 s so "2 min ago" keeps counting while the panel is open.
                        TimelineView(.periodic(from: .now, by: 30)) { _ in
                            Text(updatedLine)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    Task { await store.refresh() }
                } label: {
                    // While refreshing, the classic spoked activity spinner (as in pull-to-refresh).
                    Group {
                        if store.isRefreshing {
                            ProgressView().progressViewStyle(.circular).controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .frame(width: 16, height: 16)
                }
                .help("Refresh now (⌘R)")
                .keyboardShortcut("r")

                Button {
                    openWindow(id: "settings")
                    NSApp.activate()
                } label: {
                    Image(systemName: "gearshape").frame(width: 16, height: 16)
                }
                .help("Settings (⌘,)")
                .keyboardShortcut(",")
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)

        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var updatedLine: String {
        guard let t = store.lastUpdated else { return "" }
        let mins = Int(-t.timeIntervalSinceNow / 60)
        if mins < 1 { return "Updated just now" }
        if mins < 60 { return "Updated \(mins) min ago" }
        return "Updated at \(t.formatted(date: .omitted, time: .shortened))"
    }

    @ViewBuilder
    private var snoozedSection: some View {
        if !visibleSnoozed.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "moon.zzz")
                Text("Snoozed")
                Text("· \(visibleSnoozed.count)").foregroundStyle(.tertiary)
                Spacer()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 12)
            .padding(.bottom, 4)
            ForEach(visibleSnoozed) { item in
                ItemRow(item: item, faded: true)
                    .id("snoozed:\(item.id)")
                    .modifier(TenthRowMeasure(isTenth: item.id == tenthRowID))
                    .transition(.opacity)
            }
        }
    }

    // MARK: Empty / footer

    private var empty: some View {
        VStack {
            Spacer()
            if store.lastUpdated == nil {
                ProgressView("Gathering your items…").controlSize(.small)
            } else {
                ContentUnavailableView {
                    Label {
                        Text("Relax")
                    } icon: {
                        // The menu bar's sunrise glyph, drawn at the size of a system empty-state symbol.
                        Image(nsImage: MenuBarIcon.image)
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 44, height: 40)
                    }
                } description: {
                    Text(store.errors.isEmpty ? "All done for today." : "Some sources couldn't be read. See below.")
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .frame(height: 240)
    }

    /// Warnings, paused-source notes, or snoozed items to show; with none, the footer is left out entirely.
    private var hasFooterContent: Bool {
        !store.snoozedItems.isEmpty || store.rankError != nil
            || ItemSource.allCases.contains { store.errors[$0] != nil || store.notes[$0] != nil }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            let problems = ItemSource.allCases.compactMap { s in store.errors[s].map { "\(s.label): \($0)" } }
                + [store.rankError].compactMap { $0 }
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(problems, id: \.self) { p in
                        Label(p, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                            .lineLimit(2)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            ForEach(ItemSource.allCases.filter { store.notes[$0] != nil }) { s in
                Label(store.notes[s] ?? "", systemImage: "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack {
                if !store.snoozedItems.isEmpty {
                    Button(store.showSnoozed ? "Hide snoozed" : "Show snoozed (\(store.snoozedItems.count))") {
                        store.toggleShowSnoozed()
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .overlay(alignment: .top) { Divider().padding(.horizontal, 12) }
    }
}

// MARK: - Row

struct ItemRow: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var ui: MenuUIState
    let item: InboxItem
    var faded = false
    /// Read from the store rather than passed in: when a row moves between the Snoozed section and the list,
    /// SwiftUI can reuse the view, and a passed-in flag went stale (re-snoozing then did nothing).
    private var isSnoozed: Bool { store.isSnoozed(item) }

    private var hovering: Bool { ui.hoveredID == item.id }

    var body: some View {
        HStack(spacing: 10) {
            SourceIcon(source: item.source, size: 28)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    if item.isUnread {
                        Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                    }
                    Text(item.title)
                        .font(.system(size: 13, weight: item.isUnread ? .semibold : .regular))
                        .lineLimit(1)
                }
                Text(secondLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            trailing
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                // Neutral grey, like the hover highlight in macOS's own menu bar panels.
                .fill(hovering ? Color.primary.opacity(0.1) : .clear)
        )
        .opacity(faded && !hovering ? 0.75 : 1)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { ui.hoveredID = item.id } else if ui.hoveredID == item.id { ui.hoveredID = nil }
        }
        .onTapGesture { open(item.url) }
        .help(tooltip)
        .contextMenu {
            Button("Open") { open(item.url) }
            if let show = calendarURL, show != item.url { Button("Show in Calendar") { open(show) } }
            Divider()
            if isSnoozed {
                Button("Unsnooze") { store.unsnooze(item) }
            } else {
                Menu("Snooze") { snoozeOptions }
            }
        }
    }

    // MARK: Pieces

    /// The AI's reason is the most useful line; fall back to the source details while it's still ranking.
    private var secondLine: String {
        if let end = store.snoozeEnd(item) { return "Snoozed until \(Self.snoozeEndText(end))" }
        let context: String
        switch item.source {
        case .mail: context = item.subtitle.components(separatedBy: " · ").first ?? item.subtitle
        case .calendar: context = relativeStart ?? item.subtitle
        default: context = ""
        }
        guard let reason = item.reason, !reason.isEmpty else { return item.subtitle }
        return context.isEmpty ? reason : "\(context) · \(reason)"
    }

    @ViewBuilder
    private var trailing: some View {
        if hovering {
            // Same size as the header's refresh and settings buttons, so it's easy to hit.
            if isSnoozed {
                Button { store.unsnooze(item) } label: {
                    // The menu bar's sunrise glyph: "bring it back into Today".
                    Image(nsImage: MenuBarIcon.image)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 16, height: 16)
                }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .help("Unsnooze")
            } else {
                Menu { snoozeOptions } label: {
                    Image(systemName: "moon.zzz").frame(width: 16, height: 16)
                }
                    .menuIndicator(.hidden)
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .fixedSize()
                    .help("Snooze")
            }
        } else if let action = quickAction {
            Button(action.label) { open(action.url) }
                .buttonStyle(action.prominent ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
                .buttonBorderShape(.capsule)
                .controlSize(.small)
        } else if let d = item.date {
            Text(Self.shortAge(d)).font(.caption).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var snoozeOptions: some View {
        ForEach(SnoozeDuration.allCases) { d in
            Button(d.label) { store.snooze(item, for: d) }
        }
    }

    /// "3:45 PM" today, "Tomorrow 9:00 AM" otherwise (rest-of-today snoozes end at midnight).
    static func snoozeEndText(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(d) { return time }
        if Calendar.current.startOfDay(for: d) == d { return "midnight" }
        return "tomorrow \(time)"
    }

    private var quickAction: (label: String, url: URL, prominent: Bool)? {
        guard item.source == .calendar else { return nil }
        if item.meta["video_call"] == "true", let url = item.url, let start = item.date,
           start.timeIntervalSinceNow < 15 * 60 {
            return ("Join", url, true)
        }
        if item.meta["my_rsvp"] == "needsAction", let url = calendarURL ?? item.url {
            return ("RSVP", url, false)
        }
        return nil
    }

    private var calendarURL: URL? { item.meta["show_url"].flatMap(URL.init(string:)) }

    private var relativeStart: String? {
        guard item.source == .calendar, let start = item.date, item.meta["all_day"] != "true" else { return nil }
        let mins = Int(start.timeIntervalSinceNow / 60)
        if mins <= 0 { return "Now" }
        if mins < 60 { return "Starts in \(mins) min" }
        if Calendar.current.isDateInToday(start) { return start.formatted(.dateTime.hour().minute()) }
        return start.formatted(.dateTime.weekday().hour().minute())
    }

    private var tooltip: String {
        var t = item.title
        if !item.detail.isEmpty { t += "\n\n" + item.detail.prefix(300) }
        return t
    }

    private func open(_ url: URL?) {
        if let url { NSWorkspace.shared.open(url) }
    }

    static func shortAge(_ d: Date) -> String {
        let mins = Int(abs(d.timeIntervalSinceNow) / 60)
        let future = d > Date()
        let s: String
        if mins < 60 { s = "\(max(mins, 1))m" }
        else if mins < 48 * 60 { s = "\(mins / 60)h" }
        else { s = "\(mins / 1440)d" }
        return future ? "in \(s)" : s
    }
}

/// Type-erases the two glass button styles so a single call site can pick between them.
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// Records how far down the list the 10th row ends, which caps the list's height.
struct TenthRowMeasure: ViewModifier {
    @EnvironmentObject var ui: MenuUIState
    let isTenth: Bool

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("list")).maxY } action: { maxY in
            if isTenth { ui.tenRowHeight = maxY + 4 }
        }
    }
}
