import Foundation
import Testing
@testable import PuggleDBKit

/// Live suites run only when an environment variable names a server, so plain `swift test` passes
/// on any Mac. Every variable holds a connection string; passwords in it are used as the secret.
///
/// - `PUGGLEDB_LIVE_URI`: a plain standalone, `mongodb://127.0.0.1:27991`
/// - `PUGGLEDB_LIVE_AUTH_URI`: a server with access control, signed in as a root user, `mongodb://root:…@127.0.0.1:27992/?authSource=admin`
/// - `PUGGLEDB_LIVE_RS_URI`: a replica set, `mongodb://127.0.0.1:27993/?replicaSet=rs0`
/// - `PUGGLEDB_LIVE_TLS_URI` with `PUGGLEDB_LIVE_TLS_CA` (the CA's PEM file): a server that requires TLS,
///   addressed by a host name its certificate lists, `mongodb://localhost:27994/?tls=true`. Optional:
///   `PUGGLEDB_LIVE_TLS_WRONG_CA` (another CA's PEM), `PUGGLEDB_LIVE_TLS_CLIENT_P12` and
///   `PUGGLEDB_LIVE_TLS_CLIENT_P12_PASSWORD` (a client certificate the server's CA signed, for X.509).
enum Live {
    static let environment = ProcessInfo.processInfo.environment

    static var plainURI: String? { environment["PUGGLEDB_LIVE_URI"] }
    static var authURI: String? { environment["PUGGLEDB_LIVE_AUTH_URI"] }
    static var replicaSetURI: String? { environment["PUGGLEDB_LIVE_RS_URI"] }
    static var tlsURI: String? { environment["PUGGLEDB_LIVE_TLS_URI"] }
    static var tlsCAPath: String? { environment["PUGGLEDB_LIVE_TLS_CA"] }
    static var tlsWrongCAPath: String? { environment["PUGGLEDB_LIVE_TLS_WRONG_CA"] }
    static var tlsClientP12Path: String? { environment["PUGGLEDB_LIVE_TLS_CLIENT_P12"] }
    static var tlsClientP12Password: String? { environment["PUGGLEDB_LIVE_TLS_CLIENT_P12_PASSWORD"] }

    static let connector = MongoClientConnector(appVersion: "0.0.0-tests")

    /// A request for `uri`, with the string's password as the secret; `configure` changes the
    /// profile after.
    static func request(
        _ uri: String,
        secrets: ConnectionSecrets? = nil,
        configure: (inout ConnectionProfile) -> Void = { _ in }
    ) throws -> ConnectionRequest {
        let components = try ConnectionString.parse(uri)
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Live test")
        profile.apply(components)
        profile.connectTimeoutMS = profile.connectTimeoutMS ?? 5_000
        configure(&profile)
        return ConnectionRequest(profile: profile, secrets: secrets ?? ConnectionSecrets(password: components.password))
    }

    static func connect(_ uri: String, configure: (inout ConnectionProfile) -> Void = { _ in }) async throws -> any MongoSession {
        try await connector.connect(try request(uri, configure: configure))
    }

    /// A database name no other test uses.
    static func uniqueDatabase(_ prefix: String = "puggledb_test") -> String {
        prefix + "_" + String(UInt64.random(in: 0 ... .max), radix: 16)
    }

    static func pem(at path: String) throws -> CACertificate {
        CACertificate(fileName: URL(fileURLWithPath: path).lastPathComponent, pem: try String(contentsOfFile: path, encoding: .utf8))
    }

    /// Waits for `condition` to hold, checking every 50 ms, up to `limit`.
    static func eventually(within limit: Duration = .seconds(10), _ condition: () async throws -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while clock.now < deadline {
            if try await condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await condition()
    }

    /// Operations in `$currentOp` whose comment is `comment`, as an admin sees them.
    static func runningOperations(comment: String, on session: any MongoSession) async throws -> [BSONDocument] {
        let reply = try await session.runCommand([
            "aggregate": .int32(1),
            "pipeline": .array([
                .document(["$currentOp": .document(["allUsers": .bool(true), "idleCursors": .bool(true)])]),
                .document(["$match": .document(["$or": .array([
                    .document(["command.comment": .string(comment)]),
                    .document(["cursor.originatingCommand.comment": .string(comment)]),
                ])])]),
            ]),
            "cursor": .document([:]),
        ], on: "admin")
        return reply["cursor"]?.documentValue?["firstBatch"]?.arrayValue?.compactMap(\.documentValue) ?? []
    }
}
