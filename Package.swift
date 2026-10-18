// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Truesize",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Truesize", targets: ["Truesize"]),
        .executable(name: "truesize-cli", targets: ["truesize-cli"]),
        .library(name: "TruesizeCore", targets: ["TruesizeCore"]),
    ],
    targets: [
        .target(name: "TruesizeCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "Truesize", dependencies: ["TruesizeCore"]),
        .executableTarget(name: "truesize-cli", dependencies: ["TruesizeCore"]),
        .testTarget(name: "TruesizeCoreTests", dependencies: ["TruesizeCore"]),
    ]
)
