// swift-tools-version:6.0
import PackageDescription

// The self-hosted server: a web UI over the same engine as the Mac app, for Linux and Docker.
// Built from this folder; the engine comes from the package one level up, so the checkout's
// folder must be named `lenticular` (any letter case), as it is in git clones and in the Dockerfile.
let package = Package(
    name: "LenticularServer",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "lenticular-server", targets: ["LenticularServer"]),
    ],
    dependencies: [
        .package(path: ".."),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.5.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
    ],
    targets: [
        // libjpeg-turbo: preview decoding, thumbnails, viewer tiles and JPEG export.
        .systemLibrary(name: "CTurboJPEG", pkgConfig: "libturbojpeg",
                       providers: [.apt(["libturbojpeg0-dev"]), .brew(["jpeg-turbo"])]),
        // The NVIDIA driver and NVRTC, loaded at run time (nothing CUDA is needed to build).
        .target(name: "CLenticularCUDA", linkerSettings: [.linkedLibrary("dl", .when(platforms: [.linux]))]),
        // The merge kernel on NVIDIA GPUs, checked against the CPU merge before use.
        .target(name: "LenticularCUDA", dependencies: [
            "CLenticularCUDA",
            .product(name: "LenticularEngine", package: "lenticular"),
        ]),
        .executableTarget(name: "LenticularServer", dependencies: [
            "CTurboJPEG",
            "LenticularCUDA",
            .product(name: "LenticularEngine", package: "lenticular"),
            .product(name: "Hummingbird", package: "hummingbird"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "HTTPTypes", package: "swift-http-types"),
        ]),
        .testTarget(name: "LenticularServerTests", dependencies: [
            "LenticularServer",
            "LenticularCUDA",
            .product(name: "LenticularEngine", package: "lenticular"),
        ]),
    ],
    swiftLanguageModes: [.v5]
)
