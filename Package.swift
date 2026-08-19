// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "layear",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "layear", targets: ["layear"]),
        .library(name: "LayearKit", targets: ["LayearKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/LebJe/TOMLKit", from: "0.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "layear",
            dependencies: [
                "LayearKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "LayearKit",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "TOMLKit", package: "TOMLKit"),
            ],
            resources: [.copy("AgentDocs")]
        ),
        .testTarget(
            name: "LayearKitTests",
            dependencies: ["LayearKit"]
        ),
    ]
)
