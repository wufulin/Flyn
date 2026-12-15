// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FlynKit",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "DeviceCore", targets: ["DeviceCore"]),
        .library(name: "Media", targets: ["Media"]),
        .library(name: "AndroidBridge", targets: ["AndroidBridge"]),
        .library(name: "AppleBridge", targets: ["AppleBridge"])
    ],
    targets: [
        .target(
            name: "DeviceCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "Media",
            dependencies: ["DeviceCore"],
            resources: [
                .process("Shaders"),
                .process("Resources")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "AndroidBridge",
            dependencies: ["DeviceCore", "Media"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "AppleBridge",
            dependencies: ["DeviceCore", "Media"],
            resources: [
                .process("Resources")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "DeviceCoreTests",
            dependencies: ["DeviceCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MediaTests",
            dependencies: ["Media", "DeviceCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "AndroidBridgeTests",
            dependencies: ["AndroidBridge", "DeviceCore", "Media"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "AppleBridgeTests",
            dependencies: ["AppleBridge", "DeviceCore", "Media"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
