// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "vzboot",
    platforms: [.macOS("15.0")],
    targets: [
        .executableTarget(
            name: "vzboot",
            path: "Sources/vzboot",
            linkerSettings: [
                .linkedFramework("Virtualization")
            ]
        )
    ]
)
