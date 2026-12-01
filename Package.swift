// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PeoplemapsCore",
    platforms: [.macOS(.v14), .iOS("27.0")],
    products: [.library(name: "PeoplemapsCore", targets: ["PeoplemapsCore"]), .executable(name: "peoplemaps-audit", targets: ["RouteAudit"]),
               .executable(name: "peoplemaps-bench", targets: ["RouterBench"]), .executable(name: "peoplemaps-logkey", targets: ["LogKey"]),
               .executable(name: "peoplemaps-learn", targets: ["Learn"])],
    targets: [
        .systemLibrary(name: "CZlib", path: "Sources/CZlib", providers: [.apt(["zlib1g-dev"])]),
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "PeoplemapsCore", dependencies: ["CZlib", "CSQLite"], path: "Core", resources: [.process("Resources")]),
        .executableTarget(name: "RouteAudit", dependencies: ["PeoplemapsCore"], path: "Tools"),
        .executableTarget(name: "RouterBench", dependencies: ["PeoplemapsCore"], path: "Bench"),
        .executableTarget(name: "LogKey", dependencies: ["PeoplemapsCore"], path: "LogKey"),
        .executableTarget(name: "Learn", dependencies: ["PeoplemapsCore", "CSQLite"], path: "Learn", exclude: ["criteria.json"]),
        .testTarget(name: "PeoplemapsCoreTests", dependencies: ["PeoplemapsCore"], path: "Tests", exclude: ["Fixtures"])
    ]
)
