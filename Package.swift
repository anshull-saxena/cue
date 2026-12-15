// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SkySteer",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SkySteerCore", targets: ["SkySteerCore"]),
        .library(name: "MacDesktop", targets: ["MacDesktop"]),
        .library(name: "Providers", targets: ["Providers"]),
        .library(name: "SkySteerSim", targets: ["SkySteerSim"]),
        .executable(name: "SkySteerApp", targets: ["SkySteerApp"]),
        .executable(name: "skysteer", targets: ["skysteer"]),
    ],
    targets: [
        .target(name: "SkySteerCore"),
        .target(name: "MacDesktop", dependencies: ["SkySteerCore"]),
        .target(name: "Providers", dependencies: ["SkySteerCore"]),
        .target(name: "SkySteerSim", dependencies: ["SkySteerCore"]),
        .executableTarget(name: "SkySteerApp", dependencies: ["SkySteerCore", "MacDesktop", "Providers", "SkySteerSim"]),
        .executableTarget(name: "skysteer", dependencies: ["SkySteerCore", "Providers", "SkySteerSim"]),
        .testTarget(name: "CoreTests", dependencies: ["SkySteerCore"]),
        .testTarget(name: "MacTests", dependencies: ["MacDesktop", "SkySteerCore"]),
        .testTarget(name: "ProviderTests", dependencies: ["Providers", "SkySteerCore"]),
        .testTarget(name: "SimTests", dependencies: ["SkySteerSim", "SkySteerCore"]),
        .testTarget(name: "AppTests", dependencies: ["SkySteerApp", "SkySteerCore"]),
        .testTarget(name: "CLITests", dependencies: ["skysteer", "SkySteerCore"]),
    ]
)
