// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HyperMac",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "HyperMac", targets: ["HyperMacApp"]),
        .executable(name: "hypermacctl", targets: ["hypermacctl"]),
        .library(name: "HyperMacLang", targets: ["HyperMacLang"]),
        .library(name: "HyperMacCore", targets: ["HyperMacCore"]),
        .library(name: "HyperMacMetal", targets: ["HyperMacMetal"]),
        .library(name: "HyperMacUI", targets: ["HyperMacUI"])
    ],
    targets: [
        .target(
            name: "HyperMacLang",
            dependencies: []
        ),
        .target(
            name: "HyperMacCore",
            dependencies: ["HyperMacLang"]
        ),
        .target(
            name: "HyperMacMetal",
            dependencies: ["HyperMacLang", "HyperMacCore"]
        ),
        .target(
            name: "HyperMacUI",
            dependencies: ["HyperMacLang", "HyperMacCore", "HyperMacMetal"]
        ),
        .executableTarget(
            name: "HyperMacApp",
            dependencies: ["HyperMacLang", "HyperMacCore", "HyperMacMetal", "HyperMacUI"]
        ),
        .executableTarget(
            name: "hypermacctl",
            dependencies: ["HyperMacLang"]
        ),
        .testTarget(
            name: "HyperMacTests",
            dependencies: ["HyperMacLang", "HyperMacCore", "HyperMacMetal", "HyperMacUI"]
        )
    ],
    swiftLanguageModes: [.v5]
)
