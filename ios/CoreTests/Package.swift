// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CellBridgeCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "CellBridgeCore", targets: ["CellBridgeCore"])
    ],
    targets: [
        .target(
            name: "CellBridgeCore",
            path: "Sources/CellBridgeCore",
            resources: [.copy("PhoneRegions.idx")],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "CellBridgeCoreTests",
            dependencies: ["CellBridgeCore"],
            path: "Tests/CellBridgeCoreTests"
        )
    ]
)
