// swift-tools-version:5.9
import Foundation
import PackageDescription

// FlashRaw's C library is built by scripts/build_flashraw.sh into Vendor/FlashRaw/lib.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let flashRawLib = "\(root)/Vendor/FlashRaw/lib"

var cliDependencies: [Target.Dependency] = ["LenticularCore", "LenticularRaw", "LenticularDebug"]
#if os(macOS)
cliDependencies.append("LenticularKit")
#endif

var products: [Product] = [
    .executable(name: "lenticular", targets: ["LenticularCLI"]),
    // The engine for other packages (the Linux server in server/ uses it).
    .library(name: "LenticularEngine", targets: ["LenticularCore", "LenticularRaw"]),
]

var targets: [Target] = [
    // FlashRaw's C ABI (Rust, MIT OR Apache-2.0), linked statically.
    .target(
        name: "CFlashRaw",
        linkerSettings: [
            .unsafeFlags(["-L\(flashRawLib)"]),
            .linkedLibrary("flashraw_capi"),
            .linkedLibrary("iconv", .when(platforms: [.macOS])),
            .linkedLibrary("pthread", .when(platforms: [.linux])),
            .linkedLibrary("dl", .when(platforms: [.linux])),
            .linkedLibrary("m", .when(platforms: [.linux])),
            .linkedLibrary("util", .when(platforms: [.linux])),
            .linkedLibrary("rt", .when(platforms: [.linux])),
        ]
    ),
    // Pure Swift: the whole stacking engine (alignment, robustness, merge, crop, writers).
    // No Apple frameworks, so it builds and tests on any platform.
    .target(name: "LenticularCore"),
    // RAW decoding through FlashRaw.
    .target(name: "LenticularRaw", dependencies: ["CFlashRaw", "LenticularCore"]),
    // Debug telemetry. Removable: delete this target and the one line that installs it.
    .target(name: "LenticularDebug", dependencies: ["LenticularCore"]),
    .executableTarget(name: "LenticularCLI", dependencies: cliDependencies),
    .testTarget(name: "LenticularCoreTests", dependencies: ["LenticularCore", "LenticularRaw"]),
]

#if os(macOS)
products.append(.executable(name: "LenticularApp", targets: ["LenticularApp"]))
targets += [
    // macOS glue: Metal merge, ImageIO, Vision, ColorSync, the pipeline runner.
    .target(name: "LenticularKit", dependencies: ["LenticularCore", "LenticularRaw", "LenticularDebug"]),
    .executableTarget(name: "LenticularApp", dependencies: ["LenticularKit", "LenticularDebug", "LenticularCore", "LenticularRaw"]),
]
#endif

let package = Package(
    name: "Lenticular",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
