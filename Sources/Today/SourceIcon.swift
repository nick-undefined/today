import AppKit
import SwiftUI

extension ItemSource {
    /// Bundle ID of the app that owns this service's items.
    var appBundleID: String {
        switch self {
        case .mail: "com.apple.mail"
        case .calendar: "com.apple.iCal"
        case .linear: "com.linear"
        case .slack: "com.tinyspeck.slackmacgap"
        }
    }
}

/// The real app icons, read from the installed apps so they always match the current macOS / app versions.
@MainActor
enum AppIcons {
    private static var cache: [ItemSource: NSImage?] = [:]

    static func icon(for source: ItemSource) -> NSImage? {
        if let hit = cache[source] { return hit }
        let image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: source.appBundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache[source] = image
        return image
    }
}

/// A service's app icon, or a coloured tile with a symbol if the app isn't installed.
struct SourceIcon: View {
    let source: ItemSource
    /// Visual size of the icon's rounded square.
    var size: CGFloat = 28

    var body: some View {
        if let image = AppIcons.icon(for: source) {
            // macOS icons include transparent margin around the squircle (~10% each side), so draw slightly larger.
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size * 1.22, height: size * 1.22)
                .frame(width: size, height: size)
        } else {
            RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
                .fill(source.tint.gradient)
                .frame(width: size, height: size)
                .overlay(Image(systemName: source.symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white))
        }
    }
}
