// swift-tools-version: 6.0
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]
let package = Package(
    name: "axon-menubar",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../engine"), .package(path: "../daemon")],
    targets: [
        .target(name: "AxonUI", dependencies: [.product(name: "AxonEngine", package: "engine"), .product(name: "AxonDaemonCore", package: "daemon")], swiftSettings: v5),
        .executableTarget(name: "axon-app", dependencies: ["AxonUI", .product(name: "AxonDaemonCore", package: "daemon")], swiftSettings: v5),
        .executableTarget(name: "axon-vnc", dependencies: ["AxonUI"], swiftSettings: v5), // drives a VM's screen in tests
        .executableTarget(name: "axon-linux-view", dependencies: ["AxonUI"], swiftSettings: v5),
        .testTarget(name: "AxonUITests", dependencies: ["AxonUI"], swiftSettings: v5),
    ]
)
