// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "BrickStoreKit",
    defaultLocalization: "en",
    platforms: [
        .iOS("27.0"),
        .macOS("27.0"),
    ],
    products: [
        // BrickLink catalog database, inventories (.bsx), BrickLink account access, inventory
        // operations, and the shared action layer behind App Intents and the Mac MCP server.
        .library(name: "BrickStoreKit", targets: ["BrickStoreKit"]),
    ],
    targets: [
        .target(name: "BrickStoreKit"),
        .testTarget(
            name: "BrickStoreKitTests",
            dependencies: ["BrickStoreKit"],
            // .bsx/.xml files written by the desktop BrickStore app (see Fixtures/README.md).
            resources: [.copy("Fixtures")]
        ),
    ]
)
