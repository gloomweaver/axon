// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "axon-daemon",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "axon-daemon", targets: ["axon-daemon"]), .library(name: "AxonDaemonCore", targets: ["AxonDaemonCore"])],
    targets: [
        .target(name: "AxonDaemonCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "axon-daemon", dependencies: ["AxonDaemonCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]),
        // A small app with known controls. The guest tests act on it and check the log it writes.
        .executableTarget(name: "axon-testapp", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(
            name: "AxonDaemonCoreTests", dependencies: ["AxonDaemonCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
