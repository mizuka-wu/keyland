// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "r2lib",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/apple/containerization", from: "0.59.0")
    ],
    targets: [
        .executableTarget(
            name: "r2lib",
            dependencies: [
                .product(name: "Containerization", package: "containerization")
            ],
            path: "Sources/r2lib"
        )
    ]
)
