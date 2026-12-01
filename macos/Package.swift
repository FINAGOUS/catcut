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
                // S10 bundled content: every resource directory is
                // copied verbatim (`.copy`, not `.process`).
                // Two reasons. First, `.process("Resources")` flattened
                // both CoreML `.mlpackage` bundles into one namespace
                // and failed the build on their same-named
                // `Manifest.json` files (run 46579551523: "multiple
                // resources named 'Manifest.json' in target
                // 'CatCutKit'"). Second, the code looks every resource
                // up by subdirectory (LUTs / Audio / Presets /
                // SampleMedia / Models) and a processed folder is not
                // a promise that its layout survives — `.copy` keeps
                // each directory verbatim at the bundle root, so the
                // lookups resolve exactly as written. SwiftPM emits
                // CatCutKit_CatCutKit.bundle next to the binary; the
                // workflow copies it into CatCut.app.
                .copy("Resources/Audio"),
                .copy("Resources/LUTs"),
                .copy("Resources/Models"),
                .copy("Resources/Presets"),
                .copy("Resources/SampleMedia"),
                .copy("Resources/README.md"),
            ]
        ),
        .testTarget(
            name: "CatCutTests",
            dependencies: ["CatCutKit"],
            path: "Tests/CatCutTests"
        ),
    ]
)
