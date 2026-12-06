// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GazeMac",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "GazeMac", targets: ["GazeMac"]),
    ],
    targets: [
        .target(name: "CMediaPipe", path: "Sources/CMediaPipe", publicHeadersPath: "include"),
        .target(
            name: "GazeCore",
            dependencies: ["CMediaPipe"],
            path: "Sources/GazeCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "GazeMac",
            dependencies: ["GazeCore"],
            path: "Sources/GazeMac",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "gazecore-checks",
            dependencies: ["GazeCore"],
            path: "Sources/GazeCoreChecks",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
