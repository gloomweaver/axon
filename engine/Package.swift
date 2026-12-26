// swift-tools-version: 6.0
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]
let package = Package(
    name: "axon-engine",
    platforms: [.macOS(.v15)],
    products: [.library(name: "AxonEngine", targets: ["AxonEngine"]), .executable(name: "axon", targets: ["axon"])],
    dependencies: [
        .package(path: "../daemon"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift", exact: "1.2.0"),
    ],
    targets: [
        .target(name: "COrt", exclude: ["LICENSE.onnxruntime"]),
        .target(
            name: "AxonEngine", dependencies: ["COrt", .product(name: "AxonDaemonCore", package: "daemon"), .product(name: "WhisperKit", package: "argmax-oss-swift")],
            resources: [.copy("Resources/languages"), .embedInCode("Resources/distill.js")], swiftSettings: v5),
        .executableTarget(name: "axon", dependencies: ["AxonEngine"], swiftSettings: v5),
        // Runs in the macOS guest of a profile and leads a virtual socket to its SSH server.
        .executableTarget(name: "axon-relay", swiftSettings: v5),
        // Makes training data for the wake word. Only wakeword/train.py uses its output.
        .executableTarget(name: "axon-features", dependencies: ["AxonEngine"], swiftSettings: v5),
        // Stands in for the microphone in a guest, for the test that plays a video there.
        .executableTarget(name: "axon-room", dependencies: ["AxonEngine"], swiftSettings: v5),
        .testTarget(name: "AxonEngineTests", dependencies: ["AxonEngine"], swiftSettings: v5),
        // These boot real VMs, so they run only with AXON_GUEST_TESTS=1.
        .testTarget(name: "AxonGuestTests", dependencies: ["AxonEngine"], exclude: ["tasks.json", "loose.json"], swiftSettings: v5),
    ]
)
