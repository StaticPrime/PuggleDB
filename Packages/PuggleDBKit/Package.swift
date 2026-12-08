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
        // SQLite itself: the amalgamation (sqlite3.c and sqlite3.h, unchanged; CSQLite.c compiles it), so every Mac opens
        // files with the same SQLite. Nothing is compiled out that an existing SQLite 3 file could need; extensions can't
        // be loaded.
        .target(name: "CSQLite", exclude: ["sqlite3.c"], cSettings: [
            // Serialized: each handle is used from one serial executor at a time, and `sqlite3_interrupt` comes from
            // another thread; the per-handle mutex keeps that safe should a handle ever be reached from elsewhere.
            .define("SQLITE_THREADSAFE", to: "1"),
            .define("SQLITE_ENABLE_FTS3"),
            .define("SQLITE_ENABLE_FTS3_PARENTHESIS"),
            .define("SQLITE_ENABLE_FTS4"),
            .define("SQLITE_ENABLE_FTS5"),
            .define("SQLITE_ENABLE_RTREE"),
            .define("SQLITE_ENABLE_GEOPOLY"),
            .define("SQLITE_ENABLE_MATH_FUNCTIONS"),
            .define("SQLITE_ENABLE_DBSTAT_VTAB"),
            // Plans with what happened (`sqlite3_stmt_scanstatus_v2`): each step's loops, rows and cycles. Collecting
            // costs a little on every statement, so each handle turns it off and on only around a measured run.
            .define("SQLITE_ENABLE_STMT_SCANSTATUS"),
            .define("SQLITE_ENABLE_COLUMN_METADATA"),
            .define("SQLITE_USE_URI", to: "1"),
            .define("SQLITE_ENABLE_API_ARMOR"),
            .define("SQLITE_OMIT_LOAD_EXTENSION"),
            .define("SQLITE_DEFAULT_MEMSTATUS", to: "0"),
            .define("HAVE_LOCALTIME_R", to: "1"),
        ]),
        .target(name: "PuggleDBKit", dependencies: ["CSQLite"]),
        .target(name: "PuggleUpdate"),
        // The Aurora stand-in for tests: a fake Aurora front over local MySQL servers and a fake AWS endpoint. It isn’t a
        // product, so the app never links it.
        .target(name: "AuroraStandIn", dependencies: ["PuggleDBKit"]),
        // The stand-in on its own, for running the app against it.
        .executableTarget(name: "aurora-standin", dependencies: ["AuroraStandIn"]),
        // A local Redshift stand-in for tests: a front that plays Amazon Redshift over a local PostgreSQL server, a fake
        // AWS endpoint and test identity providers, around one shared state. It isn’t a product, so the app never links
        // it. It shares the Aurora stand-in’s HTTP server, request checks and TLS identity. Though the package builds for
        // macOS 14, the stand-in runs only on macOS 15 or later, which reads its TLS identity into memory without a
        // keychain.
        .target(name: "RedshiftStandIn", dependencies: ["PuggleDBKit", "AuroraStandIn"]),
        // The Redshift stand-in on its own, for the live suites and the app to run against.
        .executableTarget(name: "redshift-standin", dependencies: ["RedshiftStandIn"]),
        // A local DynamoDB stand-in for tests: a front that plays Amazon DynamoDB's edge over DynamoDB local. It checks
        // signatures the way AWS does, keeps each account's tables in each region apart, writes the request's region and
        // account into ARNs, and answers what DynamoDB local lacks. It isn't a product, so the app never links it. It
        // shares the Aurora stand-in's HTTP server and request check, and the Redshift stand-in's fake AWS (AWS STS, IAM
        // Identity Center, the test identity providers and Amazon S3).
        .target(name: "DynamoDBStandIn", dependencies: ["PuggleDBKit", "AuroraStandIn", "RedshiftStandIn"]),
        // The DynamoDB stand-in on its own, for the live runs the README describes (Tests).
        .executableTarget(name: "dynamodb-standin", dependencies: ["DynamoDBStandIn"]),
        .testTarget(name: "PuggleDBKitTests", dependencies: ["PuggleDBKit", "AuroraStandIn", "RedshiftStandIn", "DynamoDBStandIn"], resources: [.copy("Fixtures")]),
        .testTarget(name: "PuggleUpdateTests", dependencies: ["PuggleUpdate"]),
    ]
)
