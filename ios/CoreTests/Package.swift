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
            // Link the source directory, then copy the files. Native SwiftPM
            // otherwise preserves a relative file symlink inside the bundle.
            resources: [
                .copy("RegionResources/PhoneRegions.idx"),
                .copy("RegionResources/PhoneRegions-LICENSE.txt")
            ],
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
