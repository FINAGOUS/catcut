// swift-tools-version: 5.10
// CatCut macOS native rewrite — S0 scaffold.
// Swift + SwiftUI/AppKit + AVFoundation + VideoToolbox + Metal + Core Audio.
// Zero third-party dependencies. macOS 14+, arm64.
import PackageDescription

let package = Package(
    name: "CatCut",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CatCut", targets: ["CatCut"]),
        .library(name: "CatCutKit", targets: ["CatCutKit"]),
    ],
    targets: [
        .executableTarget(
            name: "CatCut",
            dependencies: ["CatCutKit"],
            path: "Sources/CatCut"
        ),
        .target(
            name: "CatCutKit",
            path: "Sources/CatCutKit",
            resources: [
                // S10 bundled content: baked .cube LUTs, demo clips.
                // SwiftPM emits CatCutKit_CatCutKit.bundle next to the
                // binary; the workflow copies it into CatCut.app.
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "CatCutTests",
            dependencies: ["CatCutKit"],
            path: "Tests/CatCutTests"
        ),
    ]
)
