// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Pacer",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "PacerCore", targets: ["PacerCore"]),
        .executable(name: "pacer", targets: ["pacer"])
    ],
    targets: [
        .target(name: "PacerCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "pacer", dependencies: ["PacerCore"], path: "Sources/pacer"),
        .testTarget(name: "PacerCoreTests", dependencies: ["PacerCore"], resources: [.copy("Fixtures")])
    ]
)
