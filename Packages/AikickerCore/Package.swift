// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AikickerCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "AikickerCore", targets: ["AikickerCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
    ],
    targets: [
        .target(name: "AikickerCore", dependencies: ["Yams"]),
        .testTarget(name: "AikickerCoreTests", dependencies: ["AikickerCore"]),
    ]
)
