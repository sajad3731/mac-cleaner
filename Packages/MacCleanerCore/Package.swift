// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MacCleanerCore",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .library(
            name: "MacCleanerShared",
            targets: ["MacCleanerShared"]
        ),
        .library(
            name: "MacCleanerCore",
            targets: ["MacCleanerCore"]
        )
    ],
    targets: [
        .target(
            name: "MacCleanerShared",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "MacCleanerCore",
            dependencies: ["MacCleanerShared"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MacCleanerCoreTests",
            dependencies: ["MacCleanerCore", "MacCleanerShared"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
