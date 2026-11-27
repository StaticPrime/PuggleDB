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
        .testTarget(name: "PuggleDBKitTests", dependencies: ["PuggleDBKit"], resources: [.copy("Fixtures")]),
        .testTarget(name: "PuggleUpdateTests", dependencies: ["PuggleUpdate"]),
    ]
)
