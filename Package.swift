// swift-tools-version:6.0
import PackageDescription

// 零第三方依赖（安全工具的供应链考虑，见 docs/DESIGN.md §12）。
// SQLite 走系统库（SDK 自带 sqlite3.h + libsqlite3.tbd）。
let package = Package(
    name: "keyland",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KeylandCore", targets: ["KeylandCore"]),
        .executable(name: "keyland", targets: ["keyland"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "KeylandCore",
            dependencies: ["CSQLite"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "keyland",
            dependencies: ["KeylandCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "KeylandCoreTests",
            dependencies: ["KeylandCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
