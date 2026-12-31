// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AgentTray",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AgentTray", targets: ["AgentTray"]),
        .library(name: "AgentTrayCore", targets: ["AgentTrayCore"])
    ],
    dependencies: [.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.11.1")],
    targets: [
        .executableTarget(
            name: "AgentTray",
            dependencies: ["AgentTrayCore"],
            path: "Sources/AgentTray",
            resources: [.copy("Resources/Fonts")]
        ),
        .target(
            name: "CZstd",
            path: "Sources/CZstd",
            exclude: ["LICENSE", "README.md", "zstddeclib.inc"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "AgentTrayCore",
            dependencies: ["CZstd", .product(name: "GRDB", package: "GRDB.swift")],
            resources: [.copy("Resources/model-pricing.json")]
        ),
        .testTarget(name: "AgentTrayCoreTests",
                    dependencies: ["AgentTrayCore", .product(name: "GRDB", package: "GRDB.swift")],
                    resources: [.copy("Fixtures/ServiceStatus")]),
        .testTarget(name: "AgentTrayTests",
                    dependencies: ["AgentTray", "AgentTrayCore", .product(name: "GRDB", package: "GRDB.swift")])
    ]
)
