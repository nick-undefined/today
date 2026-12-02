import SwiftUI

@main
struct TodayApp: App {
    @ObservedObject private var store = Store.shared

    init() {
        Store.shared.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(store)
        } label: {
            // Sunrise-over-the-list glyph plus the number of items in the list.
            let total = store.items.count
            Image(nsImage: MenuBarIcon.image)
            if total > 0 { Text("\(total)") }
        }
        .menuBarExtraStyle(.window)

        Window("Today Settings", id: "settings") {
            SettingsView()
                .environmentObject(store)
        }
        .defaultSize(width: 520, height: 760)
        .windowResizability(.contentMinSize)
        .defaultLaunchBehavior(.suppressed)
    }
}
