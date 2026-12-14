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
        // BrickStock's GPL layer over BrickKit: the BrickStore catalog database (converted to BrickKit's catalog),
        // the BrickStore-token account service and affiliate price guides, and the shared action layer behind App Intents
        // and the Mac MCP server. Re-exports BrickWorkspace (with BrickCore and BrickInventoryTools).
        .library(name: "BrickStoreKit", targets: ["BrickStoreKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/256Arts/BrickKit", branch: "main"),
    ],
    targets: [
        .target(name: "BrickStoreKit", dependencies: [
            .product(name: "BrickCore", package: "BrickKit"),
            .product(name: "BrickInventoryTools", package: "BrickKit"),
            .product(name: "BrickWorkspace", package: "BrickKit"),
        ]),
        .testTarget(
            name: "BrickStoreKitTests",
            dependencies: ["BrickStoreKit"],
            // .bsx/.xml files written by the desktop BrickStore app (see Fixtures/README.md).
            resources: [.copy("Fixtures")]
        ),
    ]
)
