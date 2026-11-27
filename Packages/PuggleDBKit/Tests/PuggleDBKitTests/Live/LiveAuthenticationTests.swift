import Foundation
import Testing
@testable import PuggleDBKit

/// SCRAM against a real server with access control (`PUGGLEDB_LIVE_AUTH_URI`, signed in as a
/// root user). Each test makes its own users in its own database and drops them after.
@Suite("Live: authentication", .enabled(if: Live.authURI != nil), .timeLimit(.minutes(2)))
struct LiveAuthenticationTests {
    private var rootURI: String { Live.authURI ?? "" }

    /// `mongodb://user@host:port/database` for a user of `database`, from the root URI's host.
    private func uri(user: String, database: String, mechanism: String? = nil) throws -> String {
        let root = try ConnectionString.parse(rootURI)
        var components = ConnectionStringComponents(endpoint: root.endpoint, auth: Authentication(mechanism: .automatic, username: user))
        components.defaultDatabase = database
        if let mechanism {
            components.auth.mechanism = mechanism == "SCRAM-SHA-1" ? .scramSHA1 : .scramSHA256
        }
        return ConnectionString.format(components)
    }

    private func connect(user: String, password: String, database: String, mechanism: String? = nil) async throws -> any MongoSession {
        let request = try Live.request(try uri(user: user, database: database, mechanism: mechanism), secrets: ConnectionSecrets(password: password))
        return try await Live.connector.connect(request)
    }

    /// Makes users in a fresh database, runs `body`, then drops the users and the database.
    private func withUsers(_ users: [(name: String, password: String, mechanisms: [String])], _ body: (String) async throws -> Void) async throws {
        let root = try await Live.connect(rootURI)
        let database = Live.uniqueDatabase("puggledb_auth")
        do {
            for user in users {
                _ = try await root.runCommand([
                    "createUser": .string(user.name),
                    "pwd": .string(user.password),
                    "roles": .array([.document(["role": .string("readWrite"), "db": .string(database)])]),
                    "mechanisms": .array(user.mechanisms.map(BSONValue.string)),
                ], on: database)
            }
            try await body(database)
        } catch {
            _ = try? await root.runCommand(["dropAllUsersFromDatabase": .int32(1)], on: database)
            try? await root.dropDatabase(database)
            await root.disconnect()
            throw error
        }
        _ = try await root.runCommand(["dropAllUsersFromDatabase": .int32(1)], on: database)
        try await root.dropDatabase(database)
        await root.disconnect()
    }

    /// The mechanism the server logged for the last sign-in of `user`.
    private func loggedMechanism(for user: String) async throws -> String? {
        let root = try await Live.connect(rootURI)
        let log: BSONDocument
        do {
            log = try await root.runCommand(["getLog": .string("global")], on: "admin")
        } catch {
            await root.disconnect()
            throw error
        }
        await root.disconnect()
        let lines = log["log"]?.arrayValue?.compactMap(\.stringValue) ?? []
        for line in lines.reversed() where line.contains("Successfully authenticated") && line.contains("\"user\":\"\(user)\"") {
            for mechanism in ["SCRAM-SHA-256", "SCRAM-SHA-1"] where line.contains("\"mechanism\":\"\(mechanism)\"") {
                return mechanism
            }
        }
        return nil
    }

    @Test("The root user signs in with SCRAM-SHA-256 chosen automatically, and Test Connection says so")
    func rootSignsIn() async throws {
        let steps = StepLog()
        let result = try await Live.connector.test(try Live.request(rootURI)) { steps.append($0) }
        let signedIn = try #require(steps.entries.first { $0.kind == .authenticating && $0.outcome == .succeeded })
        #expect(signedIn.detail == "Signed in as puggleroot with SCRAM-SHA-256.")
        #expect(result.databases?.contains("admin") == true)
    }

    @Test("Automatic picks the mechanism each user has; a named mechanism the user lacks fails without leaking the password")
    func mechanisms() async throws {
        try await withUsers([
            ("sha1only", "pencil-one-1", ["SCRAM-SHA-1"]),
            ("sha256only", "pencil-two-2", ["SCRAM-SHA-256"]),
            ("bothmechs", "pencil-three-3", ["SCRAM-SHA-1", "SCRAM-SHA-256"]),
        ]) { database in
            for (user, password, expected) in [("sha1only", "pencil-one-1", "SCRAM-SHA-1"), ("sha256only", "pencil-two-2", "SCRAM-SHA-256"),
                                               ("bothmechs", "pencil-three-3", "SCRAM-SHA-256")] {
                let session = try await connect(user: user, password: password, database: database)
                _ = try await session.collections(in: database)
                await session.disconnect()
                #expect(try await loggedMechanism(for: user) == expected, "\(user)")
            }
            let sha1 = try await connect(user: "bothmechs", password: "pencil-three-3", database: database, mechanism: "SCRAM-SHA-1")
            await sha1.disconnect()
            #expect(try await loggedMechanism(for: "bothmechs") == "SCRAM-SHA-1")

            for (user, password, mechanism) in [("sha1only", "pencil-one-1", "SCRAM-SHA-256"), ("sha256only", "pencil-two-2", "SCRAM-SHA-1")] {
                let error = await #expect(throws: DatabaseError.self) {
                    _ = try await connect(user: user, password: password, database: database, mechanism: mechanism)
                }
                #expect(error?.errorDescription?.contains(password) == false)
                #expect(error?.isConnectionFailure == false)
            }
        }
    }

    @Test("A wrong password is AuthenticationFailed (18) with a plain sentence, never quoting the password")
    func wrongPassword() async throws {
        try await withUsers([("reader", "right-horse-9", ["SCRAM-SHA-256"])]) { database in
            let steps = StepLog()
            let request = try Live.request(try uri(user: "reader", database: database), secrets: ConnectionSecrets(password: "wrong-zebra-8"))
            let error = await #expect(throws: DatabaseError.self) {
                _ = try await Live.connector.test(request) { steps.append($0) }
            }
            #expect(error?.serverCode == 18)
            #expect(error?.errorDescription == "Authentication failed: the user name or password is wrong. (code 18, AuthenticationFailed)")
            #expect(error?.errorDescription?.contains("wrong-zebra") == false)
            let failed = try #require(steps.entries.last)
            #expect(failed.kind == .authenticating)
            #expect(failed.outcome == .failed)
        }
    }

    @Test("SASLprep: a password in another Unicode spelling signs in, as MongoDB's auth spec requires")
    func saslPrep() async throws {
        // The server stores SCRAM-SHA-256 keys from the SASLprepped password: Ⅸ becomes IX, and a
        // soft hyphen disappears.
        try await withUsers([("IX", "IX", ["SCRAM-SHA-256"]), ("\u{2168}", "\u{2163}", ["SCRAM-SHA-256"])]) { database in
            for (user, password) in [("IX", "IX"), ("IX", "I\u{00AD}X"), ("\u{2168}", "IV"), ("\u{2168}", "I\u{00AD}V"), ("\u{2168}", "\u{2163}")] {
                let session = try await connect(user: user, password: password, database: database)
                _ = try await session.collections(in: database)
                await session.disconnect()
            }
        }
    }

    @Test("Without authSource, a user of the connection string's database signs in there; a user limited to it sees only it")
    func defaultDatabaseIsTheSource() async throws {
        try await withUsers([("scoped", "scoped-pass-5", ["SCRAM-SHA-256"])]) { database in
            let root = try await Live.connect(rootURI)
            _ = try await root.insert(try RawDocumentBatch([["n": .int32(1)]]), into: CollectionNamespace(database: database, collection: "items"), options: WriteOptions())
            await root.disconnect()

            let session = try await connect(user: "scoped", password: "scoped-pass-5", database: database)
            let databases = try await session.databases()
            #expect(databases.map(\.name) == [database])
            #expect(try await session.collections(in: database).map(\.name) == ["items"])
            await session.disconnect()
        }
    }

    @Test("Without a password, the sign-in step fails before anything is sent")
    func missingPassword() async throws {
        let steps = StepLog()
        let request = try Live.request(try uri(user: "nobody", database: "admin"), secrets: ConnectionSecrets())
        let error = await #expect(throws: DatabaseError.self) { _ = try await Live.connector.test(request) { steps.append($0) } }
        #expect(error == .configuration(message: "Enter the password for nobody."))
        #expect(steps.entries.last?.kind == .authenticating)
    }
}
