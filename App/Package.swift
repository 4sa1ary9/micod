// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "micod",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MicodCore", targets: ["MicodCore"]),
        .executable(name: "micod", targets: ["MicodCLI"]),
        .executable(name: "MicodApp", targets: ["MicodApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.10.1"),
    ],
    targets: [
        .target(
            name: "MicodCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .executableTarget(
            name: "MicodCLI",
            dependencies: [
                "MicodCore",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "MicodApp",
            dependencies: ["MicodCore", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
        .testTarget(name: "MicodCoreTests", dependencies: ["MicodCore"], resources: [.copy("Fixtures")]),
    ]
)
