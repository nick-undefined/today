// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Today",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Today",
            path: "Sources/Today",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
