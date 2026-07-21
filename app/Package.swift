// swift-tools-version:6.0
import PackageDescription

let swift5Mode: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "txoko",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "txoko", targets: ["Txoko"]),
        .executable(name: "txoko-tests", targets: ["TxokoTests"]),
        .executable(name: "txoko-selftest", targets: ["TxokoSelftest"]),
        .library(name: "TxokoCore", targets: ["TxokoCore"]),
    ],
    targets: [
        .target(name: "TxokoCore", swiftSettings: swift5Mode),
        .executableTarget(name: "Txoko", dependencies: ["TxokoCore"], swiftSettings: swift5Mode),
        // CommandLineTools ships neither XCTest nor swift-testing; tests are a
        // plain executable run via `swift run txoko-tests` (same pattern as taula).
        .executableTarget(name: "TxokoTests", dependencies: ["TxokoCore"], swiftSettings: swift5Mode),
        // Headless client-core e2e against a live local server: `swift run txoko-selftest <url>`.
        .executableTarget(name: "TxokoSelftest", dependencies: ["TxokoCore"], swiftSettings: swift5Mode),
    ]
)
