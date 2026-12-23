// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Cue",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CueCore", targets: ["CueCore"]),
        .library(name: "MacDesktop", targets: ["MacDesktop"]),
        .library(name: "Providers", targets: ["Providers"]),
        .library(name: "LiveBrain", targets: ["LiveBrain"]),
        .executable(name: "CueApp", targets: ["CueApp"]),
    ],
    targets: [
        .target(name: "CueCore"),
        .target(name: "MacDesktop", dependencies: ["CueCore"]),
        .target(name: "Providers", dependencies: ["CueCore"]),
        .target(name: "LiveBrain", dependencies: ["CueCore", "Providers"]),
        .executableTarget(name: "CueApp", dependencies: ["CueCore", "MacDesktop", "Providers", "LiveBrain"]),
        .testTarget(name: "CoreTests", dependencies: ["CueCore"]),
        .testTarget(name: "MacTests", dependencies: ["MacDesktop", "CueCore"]),
        .testTarget(name: "ProviderTests", dependencies: ["Providers", "CueCore"]),
        .testTarget(name: "LiveBrainTests", dependencies: ["LiveBrain", "Providers", "CueCore"]),
        .testTarget(name: "AppTests", dependencies: ["CueApp", "CueCore"]),
    ]
)
