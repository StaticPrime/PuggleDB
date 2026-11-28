import Foundation
import Testing
@testable import PuggleDBKit

/// Users and roles through the session against a real server with access control (`PUGGLEDB_LIVE_AUTH_URI`, signed in
/// as a root user), and the sample server's replies checked against the real ones. Each test works in its own
/// database, and drops what it made.
@Suite("Live: users and roles", .enabled(if: Live.authURI != nil), .timeLimit(.minutes(3)))
struct LiveUserAdminTests {
    private var uri: String { Live.authURI ?? "" }

    /// Runs `body` with a root session and a fresh database, then drops the database's users, roles and data.
    private func withDatabase(_ body: (any MongoSession, String) async throws -> Void) async throws {
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase("puggledb_admin")
        do {
            try await body(session, database)
        } catch {
            _ = try? await session.runCommand(["dropAllUsersFromDatabase": .int32(1)], on: database)
            _ = try? await session.runCommand(["dropAllRolesFromDatabase": .int32(1)], on: database)
            try? await session.dropDatabase(database)
            await session.disconnect()
            throw error
        }
        _ = try await session.runCommand(["dropAllUsersFromDatabase": .int32(1)], on: database)
        _ = try await session.runCommand(["dropAllRolesFromDatabase": .int32(1)], on: database)
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    /// Whether a user of `database` signs in with `password`.
    private func signsIn(_ user: String, _ password: String, database: String) async -> Bool {
        do {
            let root = try ConnectionString.parse(uri)
            var components = ConnectionStringComponents(endpoint: root.endpoint, auth: Authentication(mechanism: .automatic, username: user))
            components.defaultDatabase = database
            let request = try Live.request(ConnectionString.format(components), secrets: ConnectionSecrets(password: password))
            let session = try await Live.connector.connect(request)
            await session.disconnect()
            return true
        } catch {
            return false
        }
    }

    @Test("Users are created, signed in as, listed with restrictions, updated in parts, granted and revoked roles, and dropped")
    func users() async throws {
        try await withDatabase { session, database in
            let read = RoleName(role: "read", db: database)
            try await session.createUser(UserDraft(user: "ann", password: "ann-pw-1", roles: [read], customData: ["team": .string("sales")],
                                                   authenticationRestrictions: [AuthenticationRestriction(clientSource: ["0.0.0.0/0", "::/0"])]), in: database)
            try await session.createUser(UserDraft(user: "bob", password: "bob-pw-1", mechanisms: ["SCRAM-SHA-1"]), in: database)
            #expect(await signsIn("ann", "ann-pw-1", database: database))
            #expect(!(await signsIn("ann", "wrong", database: database)))

            let users = try await session.users(in: database)
            #expect(users.map(\.user) == ["ann", "bob"])
            let ann = users[0]
            #expect(ann.roles == [read])
            #expect(ann.customData == ["team": .string("sales")])
            #expect(ann.mechanisms == ["SCRAM-SHA-1", "SCRAM-SHA-256"])
            #expect(ann.authenticationRestrictions == [AuthenticationRestriction(clientSource: ["0.0.0.0/0", "::/0"])])
            #expect(users[1].mechanisms == ["SCRAM-SHA-1"])
            #expect(try await session.allUsers().contains { $0.id == "\(database).ann" })
            #expect(try await session.users(withRole: read, inAllDatabases: false).map(\.user) == ["ann"])
            #expect(try await session.users(withRole: read, inAllDatabases: true).map(\.id) == ["\(database).ann"])

            // Nothing changed, nothing sent; then a password, cleared custom data, and a mechanism added with it.
            try await session.updateUser(UserDraft(ann), original: ann)
            var draft = UserDraft(users[1])
            draft.mechanisms = ["SCRAM-SHA-1", "SCRAM-SHA-256"]
            await #expect(throws: DatabaseError.self) { try await session.updateUser(draft, original: users[1]) }
            draft.password = "bob-pw-2"
            try await session.updateUser(draft, original: users[1])
            #expect(await signsIn("bob", "bob-pw-2", database: database))
            var cleared = UserDraft(ann)
            cleared.customData = nil
            cleared.authenticationRestrictions = []
            try await session.updateUser(cleared, original: ann)
            let updated = try #require(try await session.users(in: database).first)
            #expect(updated.customData == nil)
            #expect(updated.document["customData"] == .document([:]))
            #expect(updated.authenticationRestrictions.isEmpty)

            try await session.grantRoles([RoleName(role: "readWrite", db: database)], toUser: "ann", in: database)
            try await session.revokeRoles([read], fromUser: "ann", in: database)
            #expect(try await session.users(in: database).first?.roles == [RoleName(role: "readWrite", db: database)])
            try await session.dropUser("ann", in: database)
            #expect(!(await signsIn("ann", "ann-pw-1", database: database)))
            #expect(try await session.users(in: database).map(\.user) == ["bob"])

            // A new password keeps the user's mechanisms: sent alone, it would bring back SCRAM-SHA-1.
            try await session.createUser(UserDraft(user: "cy", password: "cy-pw-1", mechanisms: ["SCRAM-SHA-256"]), in: database)
            let cy = try #require(try await session.users(in: database).first { $0.user == "cy" })
            var newPassword = UserDraft(cy)
            newPassword.password = "cy-pw-2"
            try await session.updateUser(newPassword, original: cy)
            #expect(try await session.users(in: database).first { $0.user == "cy" }?.mechanisms == ["SCRAM-SHA-256"])
            #expect(await signsIn("cy", "cy-pw-2", database: database))

            // A certificate's user, in $external, is made without a password.
            let external = "CN=\(database),O=PuggleDB Tests"
            try await session.createUser(UserDraft(user: external, roles: [read]), in: "$external")
            let made = try await session.users(in: "$external").first { $0.user == external }
            try await session.dropUser(external, in: "$external")
            #expect(made?.mechanisms == ["external"])
            #expect(made?.roles == [read])
        }
    }

    @Test("Roles are created with privileges and restrictions, listed with built-in ones, updated in parts and dropped")
    func roles() async throws {
        try await withDatabase { session, database in
            let orders = Privilege(resource: .collection(database: database, collection: "orders"), actions: ["insert", "find"])
            try await session.createRole(RoleDraft(role: "writer", privileges: [orders], roles: [RoleName(role: "read", db: database)],
                                                   authenticationRestrictions: [AuthenticationRestriction(clientSource: ["10.0.0.0/8"])]), in: database)
            try await session.createRole(RoleDraft(role: "chief", roles: [RoleName(role: "writer", db: database)]), in: database)
            let roles = try await session.roles(in: database, includingBuiltin: false)
            #expect(roles.map(\.role) == ["chief", "writer"])
            let writer = roles[1]
            #expect(writer.privileges == [Privilege(resource: .collection(database: database, collection: "orders"), actions: ["find", "insert"])])
            #expect(writer.authenticationRestrictions == [AuthenticationRestriction(clientSource: ["10.0.0.0/8"])])
            #expect(roles[0].inheritedPrivileges.contains { $0.resource == .collection(database: database, collection: "orders") })
            let builtin = try await session.roles(in: database, includingBuiltin: true)
            #expect(Set(builtin.filter(\.isBuiltin).map(\.role)) == ["dbAdmin", "dbOwner", "enableSharding", "read", "readWrite", "userAdmin"])
            #expect(builtin.first { $0.role == "read" }?.privileges.isEmpty == false)

            try await session.updateRole(RoleDraft(writer), original: writer)
            var draft = RoleDraft(writer)
            draft.privileges.append(Privilege(resource: .collection(database: database, collection: ""), actions: ["collStats"]))
            draft.authenticationRestrictions = []
            try await session.updateRole(draft, original: writer)
            let updated = try #require(try await session.roles(in: database, includingBuiltin: false).first { $0.role == "writer" })
            #expect(updated.privileges.count == 2)
            #expect(updated.authenticationRestrictions.isEmpty)
            #expect(CommandBuilder.updateRole(RoleDraft(updated), original: updated) == nil)

            let chief = try #require(try await session.roles(in: database, includingBuiltin: false).first { $0.role == "chief" })
            do {
                try await session.updateRole(RoleDraft(role: "writer", privileges: updated.privileges, roles: [chief.name]), original: updated)
                Issue.record("A role cycle was made")
            } catch {
                #expect((error as? DatabaseError)?.serverCode == 49)
            }
            try await session.dropRole("writer", in: database)
            #expect(try await session.roles(in: database, includingBuiltin: false).first?.roles == [])
        }
    }

    @Test("The sample server's usersInfo and rolesInfo fields match the real server's, in order, for the same commands")
    func sampleMatches() async throws {
        let sample = InMemoryMongoServer(configuration: SampleTest.configuration())
        try await withDatabase { session, database in
            let commands: [BSONDocument] = [
                ["createRole": .string("base"), "privileges": .array([.document(["resource": .document(["db": .string(database), "collection": .string("o")]),
                                                                                    "actions": .array([.string("insert"), .string("find")])])]),
                 "roles": .array([]), "authenticationRestrictions": .array([.document(["clientSource": .array([.string("10.0.0.0/8")])])])],
                ["createRole": .string("mid"), "privileges": .array([]), "roles": .array([.string("base"), .string("read")])],
                ["createUser": .string("ann"), "pwd": .string("pw-ann-1"), "customData": .document(["a": .int32(1)]), "roles": .array([.string("mid")]),
                 "authenticationRestrictions": .array([.document(["clientSource": .array([.string("127.0.0.1")])])])],
                ["createUser": .string("bob"), "pwd": .string("pw-bob-1"), "roles": .array([]), "mechanisms": .array([.string("SCRAM-SHA-1")])],
            ]
            for command in commands {
                _ = try await session.runCommand(command, on: database)
                #expect(SampleTest.isOK(await SampleTest.run(sample, command, on: database)))
            }
            let reads: [BSONDocument] = [
                ["usersInfo": .int32(1)],
                ["usersInfo": .string("ann"), "showAuthenticationRestrictions": .bool(true)],
                ["usersInfo": .string("ann"), "showPrivileges": .bool(true)],
                ["rolesInfo": .int32(1)],
                ["rolesInfo": .int32(1), "showPrivileges": .bool(true), "showAuthenticationRestrictions": .bool(true)],
                ["rolesInfo": .string("mid"), "showPrivileges": .bool(true)],
                ["rolesInfo": .string("read")],
            ]
            for read in reads {
                let real = try await session.runCommand(read, on: database)
                let mine = await SampleTest.run(sample, read, on: database)
                let key = read["usersInfo"] != nil ? "users" : "roles"
                let realEntries = real[key]?.arrayValue?.compactMap(\.documentValue) ?? []
                let sampleEntries = mine[key]?.arrayValue?.compactMap(\.documentValue) ?? []
                #expect(realEntries.map(\.keys) == sampleEntries.map(\.keys), "\(read)")
                for (realEntry, sampleEntry) in zip(realEntries, sampleEntries) {
                    for field in ["user", "db", "role", "roles", "customData", "mechanisms", "privileges", "authenticationRestrictions", "isBuiltin"] {
                        guard let realValue = realEntry[field] else { continue }
                        if field == "roles" || field == "privileges" {
                            // Sets on the real server: the same members, perhaps in another order.
                            #expect(Set(realValue.arrayValue ?? []) == Set(sampleEntry[field]?.arrayValue ?? []), "\(read) \(field)")
                        } else {
                            #expect(realValue == sampleEntry[field], "\(read) \(field)")
                        }
                    }
                }
            }
            // The same refusals, with the same codes.
            let refusals: [BSONDocument] = [
                ["createUser": .string("ann"), "pwd": .string("x"), "roles": .array([])],
                ["createUser": .string("carl"), "pwd": .string("x"), "roles": .array([.string("nope")])],
                ["createRole": .string("x"), "privileges": .array([.document(["resource": .document(["cluster": .bool(true)]), "actions": .array([.string("find")])])]),
                 "roles": .array([])],
                ["grantRolesToRole": .string("base"), "roles": .array([.string("mid")])],
                ["updateUser": .string("bob"), "mechanisms": .array([.string("SCRAM-SHA-256")])],
                ["dropRole": .string("read")],
                ["usersInfo": .int32(1), "showPrivileges": .bool(true)],
            ]
            for refusal in refusals {
                let mine = await SampleTest.run(sample, refusal, on: database)
                do {
                    _ = try await session.runCommand(refusal, on: database)
                    Issue.record("The real server accepted \(refusal)")
                } catch {
                    let real = try #require((error as? DatabaseError).flatMap { if case .server(let refusal) = $0 { refusal } else { nil } })
                    #expect(mine["code"]?.exactInteger == real.code, "\(refusal)")
                    #expect(mine["errmsg"]?.stringValue == real.message, "\(refusal)")
                }
            }
        }
    }
}

/// Index definitions, statistics and validation against a real standalone (`PUGGLEDB_LIVE_URI`), each test in its own
/// database; and the sample server's answers checked against the real ones.
@Suite("Live: indexes and validation", .enabled(if: Live.plainURI != nil), .timeLimit(.minutes(3)))
struct LiveIndexAndValidationTests {
    private var uri: String { Live.plainURI ?? "" }

    private func withDatabase(_ body: (any MongoSession, String) async throws -> Void) async throws {
        let session = try await Live.connect(uri)
        let database = Live.uniqueDatabase("puggledb_index")
        do {
            try await body(session, database)
        } catch {
            try? await session.dropDatabase(database)
            await session.disconnect()
            throw error
        }
        try await session.dropDatabase(database)
        await session.disconnect()
    }

    private static let definitions: [String] = [
        #"{ key: { a: 1, b: -1 }, name: "a_1_b_-1" }"#,
        #"{ key: { title: "text", body: "text" }, name: "title_text_body_text", weights: { title: 10 }, default_language: "english", language_override: "lang" }"#,
        #"{ key: { "$**": 1 }, name: "$**_1", wildcardProjection: { a: 1, b: 1 } }"#,
        #"{ key: { "meta.$**": 1 }, name: "meta.$**_1" }"#,
        #"{ key: { loc: "2d" }, name: "loc_2d", min: -500, max: 500, bits: 20 }"#,
        #"{ key: { geo: "2dsphere" }, name: "geo_2dsphere" }"#,
        #"{ key: { h: "hashed" }, name: "h_hashed" }"#,
        #"{ key: { when: 1 }, name: "when_1", expireAfterSeconds: 3600 }"#,
        #"{ key: { u: 1 }, name: "u_1", unique: true, hidden: true, partialFilterExpression: { u: { $exists: true } }, collation: { locale: "fr", strength: 2 } }"#,
        #"{ key: { s: -1 }, name: "s_-1", unique: true, sparse: true }"#,
        #"{ key: { c: 1 }, name: "c_1", storageEngine: { wiredTiger: { configString: "block_compressor=zlib" } } }"#,
    ]

    @Test("Every kind of index survives listIndexes → IndexDefinition → createIndexes on a real server and makes the same index")
    func roundTrips() async throws {
        try await withDatabase { session, database in
            for (index, text) in Self.definitions.enumerated() {
                // Each in its own collection, since a collection has one text index and one wildcard on $**.
                let namespace = CollectionNamespace(database: database, collection: "c\(index)")
                try await session.createIndexes([try SampleTest.document(text)], on: namespace)
                let listed = try #require(try await session.indexes(of: namespace).last)
                let definition = IndexDefinition(document: listed.document)
                #expect(definition.problems.isEmpty, "\(text)")
                // Made again from the definition, the index lists the same.
                try await session.dropIndexes([listed.name], on: namespace)
                try await session.createIndexes([definition.document], on: namespace)
                let again = try #require(try await session.indexes(of: namespace).last)
                #expect(again.document == listed.document, "\(text)")
                #expect(IndexDefinition.change(from: definition, to: IndexDefinition(document: again.document)) == .none)
            }
            // On a collection with a default collation, an index with the simple one lists without any, and is rebuilt
            // with the simple one: a unique index stays case-sensitive, and a text index can be made at all.
            let caseless = CollectionNamespace(database: database, collection: "caseless")
            try await session.createCollection(caseless, options: ["collation": .document(["locale": .string("en"), "strength": .int32(2)])])
            try await session.createIndexes([
                ["key": .document(["email": .int32(1)]), "name": .string("email_1"), "unique": .bool(true),
                 "collation": .document(["locale": .string("simple")])],
                ["key": .document(["t": .string("text")]), "name": .string("t_text"), "collation": .document(["locale": .string("simple")])],
            ], on: caseless)
            for listed in try await session.indexes(of: caseless) where listed.name != "_id_" {
                #expect(listed.document["collation"] == nil)
                var definition = IndexDefinition(document: listed.document)
                definition.isSparse = listed.name == "email_1"
                #expect(IndexDefinition.change(from: IndexDefinition(document: listed.document), to: definition) == (listed.name == "email_1" ? .rebuild : .none))
                try await session.dropIndexes([listed.name], on: caseless)
                try await session.createIndexes([definition.document], on: caseless)
                let rebuilt = try #require(try await session.indexes(of: caseless).first { $0.name == listed.name })
                #expect(rebuilt.document["collation"] == nil, "\(listed.name)")
            }
            _ = try await session.insert(try RawDocumentBatch([["_id": .int32(1), "email": .string("A@x")], ["_id": .int32(2), "email": .string("a@x")]]),
                                         into: caseless, options: WriteOptions())
            #expect(try await session.count(of: caseless, spec: QuerySpec()) == 2)

            let clustered = CollectionNamespace(database: database, collection: "clustered")
            try await session.createCollection(clustered, options: ["clusteredIndex": .document(["key": .document(["_id": .int32(1)]), "unique": .bool(true)])])
            let id = IndexDefinition(document: try #require(try await session.indexes(of: clustered).first).document)
            #expect(id.typeDescription == "Clustered")
        }
    }

    @Test("Generated names are what the server and drivers name indexes, and problems are exactly what the server refuses")
    func namesAndProblems() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "rules")
            _ = try await session.insert(try RawDocumentBatch([["_id": .int32(1)]]), into: namespace, options: WriteOptions())
            typealias F = IndexDefinition.Field
            let candidates: [(fields: [F], configure: (inout IndexDefinition) -> Void)] = [
                ([F(path: "a"), F(path: "b", kind: .descending)], { _ in }),
                ([F(path: "a"), F(path: "a", kind: .descending)], { _ in }),
                ([F(path: "a..b")], { _ in }),
                ([F(path: "$a")], { _ in }),
                ([F(path: "a"), F(path: "b")], { $0.expireAfterSeconds = 10 }),
                ([F(path: "_id")], { $0.expireAfterSeconds = 10 }),
                ([F(path: "$**", kind: .wildcard)], { $0.expireAfterSeconds = 10 }),
                ([F(path: "h", kind: .hashed)], { $0.expireAfterSeconds = 10 }),
                ([F(path: "h", kind: .hashed)], { $0.isUnique = true }),
                ([F(path: "h", kind: .hashed), F(path: "i", kind: .hashed)], { _ in }),
                ([F(path: "$**", kind: .wildcard)], { $0.isSparse = true }),
                ([F(path: "$**", kind: .wildcard), F(path: "b")], { _ in }),
                ([F(path: "$**", kind: .wildcard), F(path: "b")], { $0.wildcardProjection = ["a": .int32(1)] }),
                ([F(path: "$**", kind: .wildcard), F(path: "b")], { $0.wildcardProjection = ["b": .int32(1)] }),
                ([F(path: "a.$**", kind: .wildcard), F(path: "b.$**", kind: .wildcard)], { _ in }),
                ([F(path: "t", kind: .text), F(path: "a"), F(path: "u", kind: .text)], { _ in }),
                ([F(path: "t", kind: .text), F(path: "g", kind: .twoDSphere)], { _ in }),
                ([F(path: "a"), F(path: "g", kind: .twoD)], { _ in }),
                ([F(path: "g", kind: .twoD), F(path: "h", kind: .twoD)], { _ in }),
                ([F(path: "g", kind: .twoD)], { $0.bits = 33 }),
                ([F(path: "g", kind: .twoD)], { $0.min = 10; $0.max = 10 }),
                ([F(path: "g", kind: .twoD)], { $0.collation = ["locale": .string("fr")] }),
                ([F(path: "g", kind: .twoDSphere), F(path: "h", kind: .twoDSphere)], { _ in }),
                ([F(path: "a")], { $0.isSparse = true; $0.partialFilterExpression = ["a": .int32(1)] }),
                ([F(path: "_id", kind: .descending)], { $0.isHidden = true }),
                ([F(path: "a")], { $0.name = "_id_" }),
                ([F(path: "x.y"), F(path: "z", kind: .hashed)], { _ in }),
            ]
            for (fields, configure) in candidates {
                var definition = IndexDefinition(fields: fields)
                configure(&definition)
                var accepted = true
                do {
                    try await session.createIndexes([definition.document], on: namespace)
                    let listed = try await session.indexes(of: namespace)
                    #expect(listed.contains { $0.name == definition.effectiveName }, "\(definition.document)")
                    try await session.dropIndexes([definition.effectiveName], on: namespace)
                } catch {
                    accepted = false
                }
                #expect(accepted == definition.problems.isEmpty, "\(definition.document): \(definition.problems)")
            }
            // The same path twice, which only a BSON document (not typed text) can hold.
            let twice = IndexDefinition(fields: [F(path: "a"), F(path: "a", kind: .descending)])
            await #expect(throws: DatabaseError.self) { try await session.createIndexes([twice.document], on: namespace) }
        }
    }

    @Test("collMod hides, shows and re-times indexes, and statistics read sizes and uses from the real server")
    func collModAndStatistics() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "orders")
            _ = try await session.insert(try RawDocumentBatch((1...10).map { ["_id": .int32(Int32($0)), "sku": .string("S\($0)")] }), into: namespace, options: WriteOptions())
            try await session.createIndexes([["key": .document(["sku": .int32(1)]), "name": .string("sku_1")],
                                             ["key": .document(["at": .int32(1)]), "name": .string("at_1"), "expireAfterSeconds": .int32(60)]], on: namespace)
            try await session.setIndexHidden("sku_1", hidden: true, on: namespace)
            #expect(try await session.indexes(of: namespace).first { $0.name == "sku_1" }?.document["hidden"] == .bool(true))
            try await session.setIndexHidden("sku_1", hidden: false, on: namespace)
            #expect(try await session.indexes(of: namespace).first { $0.name == "sku_1" }?.document["hidden"] == nil)
            try await session.setIndexExpiry("at_1", seconds: 120, on: namespace)
            #expect(try await session.indexes(of: namespace).first { $0.name == "at_1" }?.document["expireAfterSeconds"]?.exactInteger == 120)

            _ = try await session.count(of: namespace, spec: QuerySpec(filter: ["sku": .string("S1")]))
            let statistics = try await session.indexStatistics(of: namespace)
            #expect(Set(statistics.keys) == ["_id_", "sku_1", "at_1"])
            #expect(statistics["sku_1"]?.operations.map { $0 >= 1 } == true)
            #expect(statistics["sku_1"]?.size.map { $0 > 0 } == true)
            #expect(statistics["sku_1"]?.since != nil)
        }
    }

    @Test("Validation rules set, count failing documents, and refuse writes on a real server as on the sample server")
    func validation() async throws {
        try await withDatabase { session, database in
            let namespace = CollectionNamespace(database: database, collection: "people")
            _ = try await session.insert(try RawDocumentBatch([["_id": .int32(1), "name": .string("Ann")], ["_id": .int32(2), "name": .int32(5)], ["_id": .int32(3)]]),
                                         into: namespace, options: WriteOptions())
            let rules = ValidationRules(validator: try SampleTest.document(#"{ $jsonSchema: { required: ["name"], properties: { name: { bsonType: "string" } } } }"#))
            #expect(try await session.countDocumentsFailing(rules, in: namespace) == 2)
            try await session.setValidationRules(rules, on: namespace)
            let options = try #require(try await session.collections(in: database).first { $0.name == "people" }?.options)
            #expect(ValidationRules(options: options) == rules)
            try await session.setValidationRules(ValidationRules(validator: ValidationRules.template), on: namespace)

            // The same writes refused the same way on both, with the same details.
            let sample = try SampleTest.server(database, collections: ["people": []])
            _ = await SampleTest.run(sample, ValidationRules(validator: ValidationRules.template).collMod("people"), on: database)
            let writes: [BSONDocument] = [["_id": .int32(10)], ["_id": .int32(11), "name": .int32(1)], ["_id": .int32(12), "name": .string("ok"), "createdAt": .string("x")]]
            for document in writes {
                let real = try await session.runCommand(["insert": .string("people"), "documents": .array([.document(document)])], on: database)
                let mine = await SampleTest.run(sample, ["insert": .string("people"), "documents": .array([.document(document)])], on: database)
                let realError = real["writeErrors"]?.arrayValue?.first?.documentValue
                let sampleError = mine["writeErrors"]?.arrayValue?.first?.documentValue
                #expect(realError?["code"] == sampleError?["code"], "\(document)")
                #expect(realError?["errInfo"] == sampleError?["errInfo"], "\(document)")
            }
        }
    }

    @Test("A schema made from documents validates them on a real server, and $jsonSchema finds what the sample server finds")
    func schemas() async throws {
        try await withDatabase { session, database in
            let documents = try [
                #"{ _id: ObjectId("650000000000000000000001"), name: "Ann", age: 31, tags: ["a"], address: { city: "Oslo", zip: "0150" }, items: [{ sku: "A1", qty: 2 }] }"#,
                #"{ _id: ObjectId("650000000000000000000002"), name: "Bo", age: NumberLong(40), address: { city: "Rome" }, items: [{ sku: "C3", qty: 1.5 }], note: null }"#,
                #"{ _id: ObjectId("650000000000000000000003"), name: "Cy", age: 2.5, address: "unknown", items: [], mixed: [1, "x", { y: true }] }"#,
            ].map(SampleTest.document)
            let validator = JSONSchemaGenerator.schema(for: documents)
            let namespace = CollectionNamespace(database: database, collection: "generated")
            try await session.createCollection(namespace, options: ["validator": .document(validator)])
            let inserted = try await session.insert(try RawDocumentBatch(documents), into: namespace, options: WriteOptions())
            #expect(inserted.inserted == 3)
            #expect(inserted.writeErrors.isEmpty)

            let values = CollectionNamespace(database: database, collection: "values")
            let valueDocuments = try [
                "{ _id: 1, a: 1 }", "{ _id: 2, a: NumberLong(2) }", "{ _id: 3, a: 1.5 }", #"{ _id: 4, a: "héllo" }"#, #"{ _id: 5, a: "😀😀" }"#,
                "{ _id: 6, a: [1, 1] }", "{ _id: 7, a: [{ x: 1, y: 2 }, { y: 2, x: 1 }] }", "{ _id: 8 }", "{ _id: 9, a: { x: 1 } }", "{ _id: 10, a: null }",
            ].map(SampleTest.document)
            _ = try await session.insert(try RawDocumentBatch(valueDocuments), into: values, options: WriteOptions())
            let schemas = [
                #"{ properties: { a: { bsonType: "number" } } }"#, #"{ properties: { a: { type: ["string", "null"] } } }"#,
                "{ properties: { a: { minimum: 1, exclusiveMinimum: true } } }", "{ properties: { a: { multipleOf: 0.5 } } }",
                "{ properties: { a: { minLength: 3 } } }", "{ properties: { a: { uniqueItems: true } } }", "{ properties: { a: { enum: [{ y: 2, x: 1 }, 1] } } }",
                #"{ required: ["a"], additionalProperties: false, properties: { _id: {}, a: {} } }"#, "{ minProperties: 2 }",
                #"{ oneOf: [{ properties: { a: { bsonType: "number" } } }, { properties: { a: { bsonType: "int" } } }] }"#,
                #"{ properties: { a: { items: { properties: { x: { bsonType: "int" } } } } } }"#, #"{ properties: { "a.x": { bsonType: "int" } } }"#,
            ]
            for schema in schemas {
                let filter = try SampleTest.document("{ $jsonSchema: \(schema) }")
                let page = try await session.page(of: values, spec: QuerySpec(filter: filter, sort: ["_id": .int32(1)]), window: PageWindow(skip: 0, limit: 100))
                let real = page.documents.compactMap { $0["_id"]?.exactInteger }
                let matcher = try QueryMatcher(filter)
                #expect(real == valueDocuments.filter { matcher.matches($0) }.compactMap { $0["_id"]?.exactInteger }, "\(schema)")
            }
        }
    }
}
