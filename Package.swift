// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Pacer",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "PacerCore", targets: ["PacerCore"]),
        .executable(name: "pacer", targets: ["pacer"])
    ],
    dependencies: [
        // Used by the PacerApp target only; PacerCore and the pacer CLI stay dependency-free.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0")
    ],
    targets: [
        .target(name: "PacerCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "pacer", dependencies: ["PacerCore"], path: "Sources/pacer"),
        // The menu bar app executable; scripts/build.sh wraps it into build/Pacer.app.
        .executableTarget(
            name: "PacerApp",
            dependencies: ["PacerCore", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/PacerApp"
        ),
        .testTarget(name: "PacerCoreTests", dependencies: ["PacerCore"], resources: [.copy("Fixtures")])
    ]
)
