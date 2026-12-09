// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "s4",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "s4",
            path: "Sources/s4",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
