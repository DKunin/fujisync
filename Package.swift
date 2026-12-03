// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FujiSync",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FujiCore", targets: ["FujiCore"]),
        .executable(name: "fuji-diagnostics", targets: ["FujiDiagnostics"])
    ],
    targets: [
        .target(name: "CFuji", exclude: ["vendor/libfuji/LICENSE", "vendor/libpict/LICENSE"],
                cSettings: [.headerSearchPath("vendor/libfuji"), .headerSearchPath("vendor/libpict")]),
        .target(name: "FujiCore", dependencies: ["CFuji"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "FujiDiagnostics", dependencies: ["FujiCore"]),
        .testTarget(name: "FujiCoreTests", dependencies: ["FujiCore"])
    ]
)
