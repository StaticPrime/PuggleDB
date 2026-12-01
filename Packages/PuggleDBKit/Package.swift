// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PuggleDBKit",
    platforms: [.macOS(.v14)],
    products: [
        // Everything PuggleDB knows about databases: values, documents, the MongoDB client, queries.
        .library(name: "PuggleDBKit", targets: ["PuggleDBKit"]),
        // Keeping the app up to date: shared by the app and its update installer service.
        .library(name: "PuggleUpdate", targets: ["PuggleUpdate"]),
    ],
    targets: [
        .target(name: "PuggleDBKit"),
        .target(name: "PuggleUpdate"),
        // The Aurora stand-in for tests: a fake Aurora front over local MySQL servers and a fake AWS endpoint. It isn’t a
        // product, so the app never links it.
        .target(name: "AuroraStandIn", dependencies: ["PuggleDBKit"]),
        // The stand-in on its own, for running the app against it.
        .executableTarget(name: "aurora-standin", dependencies: ["AuroraStandIn"]),
        .testTarget(name: "PuggleDBKitTests", dependencies: ["PuggleDBKit", "AuroraStandIn"], resources: [.copy("Fixtures")]),
        .testTarget(name: "PuggleUpdateTests", dependencies: ["PuggleUpdate"]),
    ]
)
