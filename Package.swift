// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MacCleaner",
    platforms: [
        .macOS("26.0")
    ],
    dependencies: [
        .package(path: "Packages/MacCleanerCore")
    ],
    targets: [
        .executableTarget(
            name: "MacCleaner",
            dependencies: [
                .product(name: "MacCleanerCore", package: "MacCleanerCore"),
                .product(name: "MacCleanerShared", package: "MacCleanerCore")
            ],
            path: "MacCleaner",
            exclude: [
                "Resources/Info.plist",
                "Resources/MacCleaner.entitlements",
                "Resources/Localizable.xcstrings",
                "Resources/Assets.xcassets",
                "Resources/AppIcon.icns"
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "MacCleanerHelper",
            dependencies: [
                .product(name: "MacCleanerShared", package: "MacCleanerCore")
            ],
            path: "MacCleanerHelper",
            exclude: [
                "Info.plist",
                "MacCleanerHelper.entitlements",
                "com.sajad.MacCleaner.Helper.plist"
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "MacCleanerHelper/Info.plist"
                ])
            ]
        )
    ]
)
