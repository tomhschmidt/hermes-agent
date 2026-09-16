// swift-tools-version: 5.10
// Hermes Desktop for macOS — native client packages.
//
// `HermesContract` and `HermesGateway` are Foundation-only so they build and test on Linux CI as
// well as macOS; the AppKit shell (a later phase) depends on them from an Xcode project.
import PackageDescription

let package = Package(
    name: "HermesDesktopMac",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "HermesContract", targets: ["HermesContract"]),
        .library(name: "HermesGateway", targets: ["HermesGateway"]),
    ],
    targets: [
        .target(
            name: "HermesContract",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .target(
            name: "HermesGateway",
            dependencies: ["HermesContract"],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .testTarget(
            name: "HermesContractTests",
            dependencies: ["HermesContract"]
        ),
        .testTarget(
            name: "HermesGatewayTests",
            dependencies: ["HermesGateway", "HermesContract"]
        ),
    ]
)
