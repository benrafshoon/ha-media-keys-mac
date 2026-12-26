// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HAMediaKeysMac",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "HAMediaKeysCore", targets: ["HAMediaKeysCore"]),
        .library(name: "HAMediaKeysShared", targets: ["HAMediaKeysShared"]),
        .executable(name: "HAMediaKeysApp", targets: ["HAMediaKeysApp"]),
        .executable(name: "HAMediaKeysHelper", targets: ["HAMediaKeysHelper"]),
    ],
    targets: [
        .target(
            name: "HAMediaKeysCore",
            path: "Sources/HAMediaKeysCore"
        ),
        .target(
            name: "HAMediaKeysShared",
            dependencies: ["HAMediaKeysCore"],
            path: "Sources/HAMediaKeysShared",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("Security"),
            ]
        ),
        .executableTarget(
            name: "HAMediaKeysApp",
            dependencies: ["HAMediaKeysCore", "HAMediaKeysShared"],
            path: "Sources/HAMediaKeysApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .executableTarget(
            name: "HAMediaKeysHelper",
            dependencies: ["HAMediaKeysCore", "HAMediaKeysShared"],
            path: "Sources/HAMediaKeysHelper",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("MediaPlayer"),
            ]
        ),
        .testTarget(
            name: "HAMediaKeysCoreTests",
            dependencies: ["HAMediaKeysCore"],
            path: "Tests/HAMediaKeysCoreTests"
        ),
    ]
)
