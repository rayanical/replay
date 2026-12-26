// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "AudioReplay", platforms: [.macOS(.v15)], dependencies: [
    .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.2", traits: [])
], targets: [
    .target(name: "RealtimeCore", path: "Sources/RealtimeCore", publicHeadersPath: "include"),
    .target(name: "FLACCore", path: "Sources/FLACCore", exclude: ["LICENSE.Xiph", "vendor/deduplication"], publicHeadersPath: "include", cSettings: [
        .headerSearchPath("vendor/include"), .headerSearchPath("vendor/private"),
        .define("FLAC__NO_ASM"), .define("FLAC__NO_DLL"), .define("FLAC__HAS_OGG", to: "0"),
        .define("PACKAGE_VERSION", to: "\"1.5.0\""), .define("HAVE_FSEEKO"), .define("HAVE_LROUND"), .define("HAVE_INTTYPES_H")
    ]),
    .target(name: "SemanticCore", path: "Sources/SemanticCore", exclude: ["vendor/LICENSE"], publicHeadersPath: "include"),
    .executableTarget(name: "AudioReplay", dependencies: ["RealtimeCore", "FLACCore", "SemanticCore", .product(name: "FluidAudio", package: "FluidAudio")], path: "Sources/Replay")
], swiftLanguageModes: [.v5])
