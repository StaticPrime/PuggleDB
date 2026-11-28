import Foundation
import Testing
@testable import PuggleDBKit

/// The sample server's user and role commands answer as MongoDB 8.0 does: reply shapes, the role graph, and errors.
@Suite("Sample server: users and roles")
struct UserAdminServerTests {
    private static func error(_ reply: BSONDocument) -> String {
        "\(reply["code"]?.exactInteger ?? 0) \(reply["codeName"]?.stringValue ?? "") \(reply["errmsg"]?.stringValue ?? "")"
    }

    private static func run(_ server: InMemoryMongoServer, _ text: String, on database: String = "shop") async throws -> BSONDocument {
        try await SampleTest.run(server, text, on: database)
    }

    private static func ok(_ server: InMemoryMongoServer, _ text: String, on database: String = "shop") async throws {
        let reply = try await run(server, text, on: database)
        #expect(SampleTest.isOK(reply), "\(text): \(reply)")
    }

    private static func users(_ reply: BSONDocument) -> [BSONDocument] {
        reply["users"]?.arrayValue?.compactMap(\.documentValue) ?? []
    }

    private static func roles(_ reply: BSONDocument) -> [BSONDocument] {
        reply["roles"]?.arrayValue?.compactMap(\.documentValue) ?? []
    }

    @Test("usersInfo lists users with MongoDB's fields, in its order; credentials never show")
    func usersInfoShapes() async throws {
        let server = InMemoryMongoServer(configuration: SampleTest.configuration())
        try await Self.ok(server, #"""
            { createUser: "ann", pwd: "secret1", customData: { team: "sales" }, roles: [{ role: "readWrite", db: "shop" }, "read"],
              authenticationRestrictions: [{ clientSource: ["127.0.0.1", "10.0.0.0/8"], serverAddress: ["127.0.0.1"] }] }
            """#)
        try await Self.ok(server, #"{ createUser: "bob", pwd: "secret2", roles: [], mechanisms: ["SCRAM-SHA-1"] }"#)
        try await Self.ok(server, #"{ createUser: "root", pwd: "pw", roles: ["root"] }"#, on: "admin")
        let plain = Self.users(try await Self.run(server, "{ usersInfo: 1 }"))
        #expect(plain.map { $0["user"] } == [.string("ann"), .string("bob")])
        #expect(plain[0].keys == ["_id", "userId", "user", "db", "customData", "roles", "mechanisms"])
        #expect(plain[0]["_id"] == .string("shop.ann"))
        #expect(plain[0]["userId"]?.type == .binary)
        #expect(plain[0]["roles"] == (try SampleTest.value(#"[{ role: "readWrite", db: "shop" }, { role: "read", db: "shop" }]"#)))
        #expect(plain[0]["mechanisms"] == .array([.string("SCRAM-SHA-1"), .string("SCRAM-SHA-256")]))
        #expect(plain[1].keys == ["_id", "userId", "user", "db", "roles", "mechanisms"])
        #expect(plain[1]["mechanisms"] == .array([.string("SCRAM-SHA-1")]))

        let all = Self.users(try await Self.run(server, "{ usersInfo: { forAllDBs: true } }"))
        #expect(all.map { $0["_id"] } == [.string("shop.ann"), .string("shop.bob"), .string("admin.root")])
        #expect(Self.users(try await Self.run(server, "{ usersInfo: 1, showCustomData: false }")).first?["customData"] == nil)
        #expect(Self.users(try await Self.run(server, "{ usersInfo: 1, showCredentials: true }")).allSatisfy { $0["credentials"] == nil })

        let detailed = Self.users(try await Self.run(server, #"{ usersInfo: [{ user: "ann", db: "shop" }, "nobody", "bob"], showAuthenticationRestrictions: true }"#))
        #expect(detailed.map { $0["user"] } == [.string("ann"), .string("bob")])
        #expect(detailed[0].keys == [
            "_id", "userId", "user", "db", "mechanisms", "authenticationRestrictions", "customData", "roles", "inheritedRoles", "inheritedPrivileges",
            "inheritedAuthenticationRestrictions",
        ])
        #expect(detailed[0]["authenticationRestrictions"] == (try SampleTest.value(#"[{ clientSource: ["127.0.0.1", "10.0.0.0/8"], serverAddress: ["127.0.0.1"] }]"#)))
        #expect(detailed[0]["inheritedAuthenticationRestrictions"] == .array([]))
        let privileges = Self.users(try await Self.run(server, #"{ usersInfo: "ann", showPrivileges: true }"#))[0]
        #expect(privileges["authenticationRestrictions"] == nil)
        #expect(privileges["inheritedPrivileges"]?.arrayValue?.isEmpty == false)

        let refused = try await Self.run(server, "{ usersInfo: 1, showPrivileges: true }")
        #expect(Self.error(refused) == "20 IllegalOperation Privilege or restriction details require exact-match usersInfo queries")
        let filtered = Self.users(try await Self.run(server, #"{ usersInfo: 1, filter: { roles: { $elemMatch: { role: "read", db: "shop" } } } }"#))
        #expect(filtered.map { $0["user"] } == [.string("ann")])
        #expect(Self.error(try await Self.run(server, "{ usersInfo: 5 }")) == "2 BadValue UserName must be either a string or an object")
        #expect(Self.error(try await Self.run(server, #"{ usersInfo: { user: "x" } }"#)) == "2 BadValue UserName must contain a field named: db")
    }

    @Test("rolesInfo shows roles with their privileges, restrictions in [[…]], and what they inherit through the role graph")
    func rolesInfoShapes() async throws {
        let server = InMemoryMongoServer(configuration: SampleTest.configuration())
        try await Self.ok(server, #"""
            { createRole: "base", privileges: [{ resource: { db: "shop", collection: "orders" }, actions: ["insert", "find"] }], roles: [],
              authenticationRestrictions: [{ clientSource: ["10.0.0.0/8"] }] }
            """#)
        try await Self.ok(server, #"""
            { createRole: "mid", privileges: [{ resource: { db: "shop", collection: "" }, actions: ["createIndex"] }], roles: ["base", { role: "read", db: "shop" }],
              authenticationRestrictions: [{ serverAddress: ["127.0.0.1"] }] }
            """#)
        try await Self.ok(server, #"{ createRole: "top", privileges: [], roles: ["mid"] }"#)

        let plain = Self.roles(try await Self.run(server, "{ rolesInfo: 1 }"))
        #expect(plain.map { $0["role"] } == [.string("base"), .string("mid"), .string("top")])
        #expect(plain[0].keys == ["_id", "role", "db", "roles", "isBuiltin", "inheritedRoles"])
        #expect(plain[2]["inheritedRoles"] == (try SampleTest.value(
            #"[{ role: "base", db: "shop" }, { role: "mid", db: "shop" }, { role: "read", db: "shop" }]"#)))

        let full = Self.roles(try await Self.run(server, "{ rolesInfo: 1, showPrivileges: true, showAuthenticationRestrictions: true }"))
        #expect(full[1].keys == [
            "_id", "role", "db", "privileges", "roles", "authenticationRestrictions", "isBuiltin", "inheritedRoles", "inheritedPrivileges",
            "inheritedAuthenticationRestrictions",
        ])
        #expect(full[0]["privileges"] == (try SampleTest.value(#"[{ resource: { db: "shop", collection: "orders" }, actions: ["find", "insert"] }]"#)))
        #expect(full[0]["authenticationRestrictions"] == (try SampleTest.value(#"[[{ clientSource: ["10.0.0.0/8"] }]]"#)))
        #expect(full[2]["authenticationRestrictions"] == .array([]))
        #expect(full[2]["inheritedAuthenticationRestrictions"] == (try SampleTest.value(#"[[{ clientSource: ["10.0.0.0/8"] }], [{ serverAddress: ["127.0.0.1"] }]]"#)))
        let inheritedValues = full[2]["inheritedPrivileges"]?.arrayValue?.compactMap(\.documentValue)
        let inherited = try #require(inheritedValues)
        #expect(inherited.map { $0["resource"] } == (try [
            SampleTest.value(#"{ db: "shop", collection: "orders" }"#), SampleTest.value(#"{ db: "shop", collection: "" }"#),
            SampleTest.value(#"{ db: "shop", collection: "system.js" }"#),
        ]))
        // The read role's actions on the database merged with mid's own createIndex, sorted.
        let actions = inherited[1]["actions"]?.arrayValue?.compactMap(\.stringValue)
        let database = try #require(actions)
        #expect(database.contains("createIndex") && database.contains("find"))
        #expect(database == database.sorted())

        let named = Self.roles(try await Self.run(server, #"{ rolesInfo: ["top", "read", "nope"], showPrivileges: true }"#))
        #expect(named.map { $0["role"] } == [.string("top"), .string("read")])
        #expect(named[0].keys == ["_id", "role", "db", "privileges", "roles", "inheritedRoles", "inheritedPrivileges", "isBuiltin"])
        #expect(named[1].keys == ["db", "role", "roles", "privileges", "inheritedRoles", "inheritedPrivileges", "isBuiltin"])

        let builtin = Self.roles(try await Self.run(server, "{ rolesInfo: 1, showBuiltinRoles: true }"))
        #expect(builtin.map { $0["role"]?.stringValue ?? "" } == ["dbAdmin", "dbOwner", "enableSharding", "read", "readWrite", "userAdmin", "base", "mid", "top"])
        #expect(builtin[0].keys == ["role", "db", "isBuiltin", "roles", "inheritedRoles"])
        let admin = Self.roles(try await Self.run(server, "{ rolesInfo: 1, showBuiltinRoles: true }", on: "admin"))
        #expect(admin.count == 21)
        #expect(admin.contains { $0["role"] == .string("root") })
        #expect(Self.roles(try await Self.run(server, "{ rolesInfo: 1, showBuiltinRoles: true }", on: "$external")).isEmpty)
        #expect(Self.error(try await Self.run(server, "{ rolesInfo: { forAllDBs: true } }", on: "admin")) == "2 BadValue RoleName must contain a field named: role")
        #expect(Self.error(try await Self.run(server, #"{ rolesInfo: 1, showPrivileges: "asUserFragment" }"#))
            == "20 IllegalOperation Cannot get user fragment for all roles in a database")
    }

    @Test("Users' errors are MongoDB's: existing, missing, empty password, unknown roles and mechanisms, bad restrictions")
    func userErrors() async throws {
        let server = InMemoryMongoServer(configuration: SampleTest.configuration())
        try await Self.ok(server, #"{ createUser: "ann", pwd: "pw", roles: [] }"#)
        let cases: [(String, String, String)] = [
            (#"{ createUser: "ann", pwd: "x", roles: [] }"#, "shop", #"51003 Location51003 User "ann@shop" already exists"#),
            (#"{ createUser: "carl", pwd: "", roles: [] }"#, "shop", "50687 Location50687 Error preflighting UTF-8 conversion: U_STRING_NOT_TERMINATED_WARNING"),
            (#"{ createUser: "carl", pwd: "x" }"#, "shop", "40414 IDLFailedToParse BSON field 'createUser.roles' is missing but a required field"),
            (#"{ createUser: "carl", pwd: "x", roles: ["nope"] }"#, "shop", "31 RoleNotFound Could not find role: nope@shop"),
            (#"{ createUser: "carl", pwd: "x", roles: ["root"] }"#, "shop", "31 RoleNotFound Could not find role: root@shop"),
            (#"{ createUser: "carl", pwd: "x", roles: [], mechanisms: ["PLAIN"] }"#, "shop", "2 BadValue Unknown auth mechanism 'PLAIN'"),
            (#"{ createUser: "carl", pwd: "x", roles: [], mechanisms: [] }"#, "shop", "2 BadValue mechanisms field must not be empty"),
            (#"{ createUser: "", pwd: "x", roles: [] }"#, "shop", "2 BadValue User document needs 'user' field to be non-empty"),
            (#"{ createUser: "carl", roles: [] }"#, "shop",
             "2 BadValue Must provide a 'pwd' field for all user documents, except those with '$external' as the user's source db"),
            (#"{ createUser: "carl", pwd: "x", roles: [], customData: 5 }"#, "shop",
             "14 TypeMismatch BSON field 'createUser.customData' is the wrong type 'int', expected type 'object'"),
            (#"{ createUser: "carl", pwd: "x", roles: [], authenticationRestrictions: [{ clientSource: ["notanip"] }] }"#, "shop",
             "2 BadValue Invalid IP address in CIDR string"),
            (#"{ createUser: "carl", pwd: "x", roles: [], authenticationRestrictions: [{ foo: ["1.2.3.4"] }] }"#, "shop",
             "40415 IDLUnknownField BSON field 'createUser.authenticationRestrictions.foo' is an unknown field."),
            (#"{ createUser: "carl", pwd: "x", roles: [], authenticationRestrictions: [{ clientSource: "1.2.3.4" }] }"#, "shop",
             "14 TypeMismatch BSON field 'createUser.authenticationRestrictions.clientSource' is the wrong type 'string', expected type 'array'"),
            (#"{ createUser: "carl", pwd: "x", roles: [], authenticationRestrictions: [{}] }"#, "shop",
             "162 CollectionIsEmpty At least one of 'clientSource' or 'serverAddress' must be set"),
            (#"{ createUser: "CN=x", pwd: "x", roles: [] }"#, "$external", "2 BadValue Cannot set the password for users defined on the '$external' database"),
            (#"{ createUser: "carl", pwd: "x", roles: [5] }"#, "shop", "2 BadValue Role name must be either a document or string"),
            (#"{ createUser: "carl", pwd: "x", roles: [{ role: "read" }] }"#, "shop", "2 BadValue RoleName must contain a field named: db"),
            (#"{ updateUser: "nobody", pwd: "x" }"#, "shop", "11 UserNotFound User nobody@shop not found"),
            (#"{ updateUser: "ann" }"#, "shop", "2 BadValue Must specify at least one field to update in updateUser"),
            (#"{ updateUser: "ann", customData: null }"#, "shop", "2 BadValue Must specify at least one field to update in updateUser"),
            (#"{ updateUser: "ann", pwd: "" }"#, "shop", "50687 Location50687 Error preflighting UTF-8 conversion: U_STRING_NOT_TERMINATED_WARNING"),
            (#"{ updateUser: "ann", mechanisms: [] }"#, "shop", "2 BadValue mechanisms field must not be empty"),
            (#"{ dropUser: "nobody" }"#, "shop", "11 UserNotFound User 'nobody@shop' not found"),
            (#"{ grantRolesToUser: "nobody", roles: ["read"] }"#, "shop", #"11 UserNotFound Could not find user "nobody" for db "shop""#),
            (#"{ grantRolesToUser: "ann", roles: ["nope"] }"#, "shop", "31 RoleNotFound Could not find role: nope@shop"),
            (#"{ grantRolesToUser: "ann", roles: [] }"#, "shop", #"2 BadValue grantRolesToUser command requires a non-empty "roles" array"#),
            (#"{ grantRolesToUser: "ann" }"#, "shop", "40414 IDLFailedToParse BSON field 'grantRolesToUser.roles' is missing but a required field"),
            (#"{ revokeRolesFromUser: "ann", roles: ["nope"] }"#, "shop", "31 RoleNotFound Could not find role: nope@shop"),
            (#"{ revokeRolesFromUser: "nobody", roles: ["read"] }"#, "shop", #"11 UserNotFound Could not find user "nobody" for db "shop""#),
            (#"{ revokeRolesFromUser: "ann", roles: [] }"#, "shop", #"2 BadValue revokeRolesFromUser command requires a non-empty "roles" array"#),
        ]
        for (command, database, expected) in cases {
            #expect(Self.error(try await Self.run(server, command, on: database)) == expected, "\(command)")
        }
        // Adding a mechanism needs the password; taking one away doesn't.
        try await Self.ok(server, #"{ createUser: "bob", pwd: "pw", roles: [], mechanisms: ["SCRAM-SHA-1"] }"#)
        #expect(Self.error(try await Self.run(server, #"{ updateUser: "bob", mechanisms: ["SCRAM-SHA-1", "SCRAM-SHA-256"] }"#))
            == "2 BadValue mechanisms field must be a subset of previously set mechanisms")
        try await Self.ok(server, #"{ updateUser: "ann", mechanisms: ["SCRAM-SHA-256"] }"#)
        try await Self.ok(server, #"{ updateUser: "bob", pwd: "new", mechanisms: ["SCRAM-SHA-1", "SCRAM-SHA-256"] }"#)
        // A new password without mechanisms gets every mechanism, as MongoDB 8.0 does.
        try await Self.ok(server, #"{ createUser: "cy", pwd: "pw", roles: [], mechanisms: ["SCRAM-SHA-1"] }"#)
        try await Self.ok(server, #"{ updateUser: "cy", pwd: "new" }"#)
        #expect(Self.users(try await Self.run(server, #"{ usersInfo: "cy" }"#)).first?["mechanisms"]
            == .array([.string("SCRAM-SHA-1"), .string("SCRAM-SHA-256")]))
        try await Self.ok(server, #"{ dropUser: "cy" }"#)
        // Granting twice keeps one; revoking a role the user lacks is fine.
        try await Self.ok(server, #"{ grantRolesToUser: "ann", roles: ["read", "read", { role: "read", db: "other" }] }"#)
        try await Self.ok(server, #"{ revokeRolesFromUser: "ann", roles: ["dbAdmin"] }"#)
        #expect(Self.users(try await Self.run(server, #"{ usersInfo: "ann" }"#)).first?["roles"]
            == (try SampleTest.value(#"[{ role: "read", db: "shop" }, { role: "read", db: "other" }]"#)))
        try await Self.ok(server, #"{ updateUser: "ann", customData: {} }"#)
        #expect(Self.users(try await Self.run(server, #"{ usersInfo: "ann" }"#)).first?["customData"] == .document([:]))
        let dropped = try await Self.run(server, "{ dropAllUsersFromDatabase: 1 }")
        #expect(dropped == ["n": .int32(2), "ok": .double(1)])
    }

    @Test("Roles' errors are MongoDB's: existing and built-in names, unknown actions, other databases, cycles, built-in roles unchangeable")
    func roleErrors() async throws {
        let server = InMemoryMongoServer(configuration: SampleTest.configuration())
        try await Self.ok(server, #"{ createRole: "base", privileges: [], roles: [] }"#)
        try await Self.ok(server, #"{ createRole: "top", privileges: [], roles: ["base"] }"#)
        let cases: [(String, String, String)] = [
            (#"{ createRole: "base", privileges: [], roles: [] }"#, "shop", #"51002 Location51002 Role "base@shop" already exists"#),
            (#"{ createRole: "read", privileges: [], roles: [] }"#, "shop", "2 BadValue Cannot create roles with the same name as a built-in role"),
            (#"{ createRole: "x", roles: [] }"#, "shop", "40414 IDLFailedToParse BSON field 'createRole.privileges' is missing but a required field"),
            (#"{ createRole: "x", privileges: [] }"#, "shop", "40414 IDLFailedToParse BSON field 'createRole.roles' is missing but a required field"),
            (#"{ createRole: "x", privileges: [{ resource: { db: "shop", collection: "" }, actions: ["fly"] }], roles: [] }"#, "shop",
             "2 BadValue Unknown action type in privilege set: 'fly'"),
            (#"{ createRole: "x", privileges: [{ resource: { db: "shop", collection: "" }, actions: [] }], roles: [] }"#, "shop",
             "2 BadValue 'actions' field of privilege resource must not be empty"),
            (#"{ createRole: "x", privileges: [{ resource: { cluster: true }, actions: ["serverStatus"] }], roles: [] }"#, "shop",
             "49 InvalidRoleModification Roles on the 'shop' database cannot be granted privileges that target other databases or the cluster"),
            (#"{ createRole: "x", privileges: [{ resource: { db: "other", collection: "" }, actions: ["find"] }], roles: [] }"#, "shop",
             "49 InvalidRoleModification Roles on the 'shop' database cannot be granted privileges that target other databases or the cluster"),
            (#"{ createRole: "x", privileges: [{ resource: { db: "shop", system_buckets: "w" }, actions: ["find"] }], roles: [] }"#, "shop",
             "49 InvalidRoleModification Roles on the 'shop' database cannot be granted privileges that target other databases or the cluster"),
            (#"{ createRole: "x", privileges: [], roles: [{ role: "read", db: "other" }] }"#, "shop",
             "49 InvalidRoleModification Roles on the 'shop' database cannot be granted roles from other databases"),
            (#"{ createRole: "x", privileges: [], roles: ["nope"] }"#, "shop", "31 RoleNotFound Cannot grant roles to 'x@shop': Could not find role: nope@shop"),
            (#"{ createRole: "x", privileges: [{ resource: { foo: 1 }, actions: ["find"] }], roles: [] }"#, "admin",
             "2 BadValue resource pattern must contain 'collection' or 'systemBuckets' specifier"),
            (#"{ createRole: "x", privileges: [{ resource: { db: "shop" }, actions: ["find"] }], roles: [] }"#, "admin",
             "2 BadValue resource pattern must contain 'collection' or 'systemBuckets' specifier"),
            (#"{ createRole: "x", privileges: [{ resource: { cluster: false }, actions: ["find"] }], roles: [] }"#, "admin",
             "2 BadValue resource: {cluster: false} must be true"),
            (#"{ createRole: "x", privileges: [{ resource: { collection: "a" }, actions: ["find"] }], roles: [] }"#, "admin",
             "2 BadValue resource {collection: '...'} must include 'db' field as well"),
            (#"{ createRole: "x", privileges: [5], roles: [] }"#, "shop",
             "14 TypeMismatch BSON field 'createRole.privileges.0' is the wrong type 'int', expected type 'object'"),
            (#"{ createRole: "x", privileges: [{ resource: { db: "shop", collection: "" }, actions: [5] }], roles: [] }"#, "shop",
             "14 TypeMismatch BSON field 'createRole.privileges.actions.0' is the wrong type 'int', expected type 'string'"),
            (#"{ createRole: "", privileges: [], roles: [] }"#, "shop", "2 BadValue Role name must be non-empty"),
            (#"{ createRole: "x", privileges: [], roles: [], authenticationRestrictions: { clientSource: ["1.2.3.4"] } }"#, "shop",
             "14 TypeMismatch BSON field 'createRole.authenticationRestrictions' is the wrong type 'object', expected type 'array'"),
            (#"{ grantRolesToRole: "base", roles: ["top"] }"#, "shop",
             "49 InvalidRoleModification Granting roles to base@shop would introduce a cycle in the role graph"),
            (#"{ grantRolesToRole: "base", roles: ["base"] }"#, "shop", "49 InvalidRoleModification Cannot grant role base@shop to itself."),
            (#"{ grantRolesToRole: "base", roles: [{ role: "read", db: "other" }] }"#, "shop",
             "49 InvalidRoleModification Roles on the 'shop' database cannot be granted roles from other databases"),
            (#"{ grantRolesToRole: "nope", roles: ["read"] }"#, "shop", "31 RoleNotFound Role nope@shop not found"),
            (#"{ grantRolesToRole: "read", roles: ["base"] }"#, "shop", "2 BadValue read@shop is a built-in role and cannot be modified"),
            (#"{ grantRolesToRole: "base", roles: ["nope"] }"#, "shop", "31 RoleNotFound Cannot grant roles to 'base@shop': Could not find role: nope@shop"),
            (#"{ grantRolesToRole: "base", roles: [] }"#, "shop", #"2 BadValue grantRolesToRole command requires a non-empty "roles" array"#),
            (#"{ updateRole: "base", roles: ["top"] }"#, "shop",
             "49 InvalidRoleModification Granting roles to base@shop would introduce a cycle in the role graph"),
            (#"{ updateRole: "base" }"#, "shop", "2 BadValue Must specify at least one field to update in updateRole"),
            (#"{ updateRole: "nope", privileges: [] }"#, "shop", "31 RoleNotFound Could not find role: nope@shop"),
            (#"{ updateRole: "read", privileges: [] }"#, "shop", "31 RoleNotFound Role read@shop not found"),
            (#"{ dropRole: "nope" }"#, "shop", "31 RoleNotFound Could not find role: nope@shop"),
            (#"{ dropRole: "read" }"#, "shop", "2 BadValue read@shop is a built-in role and cannot be modified"),
            (#"{ grantPrivilegesToRole: "nope", privileges: [{ resource: { db: "shop", collection: "" }, actions: ["find"] }] }"#, "shop",
             "31 RoleNotFound Role nope@shop not found"),
            (#"{ grantPrivilegesToRole: "read", privileges: [{ resource: { db: "shop", collection: "" }, actions: ["find"] }] }"#, "shop",
             "2 BadValue read@shop is a built-in role and cannot be modified"),
            (#"{ grantPrivilegesToRole: "base", privileges: [] }"#, "shop",
             #"2 BadValue grantPrivilegesToRole command requires a non-empty "privileges" array"#),
            (#"{ revokePrivilegesFromRole: "base", privileges: [{ resource: { db: "shop", collection: "" }, actions: ["fly"] }] }"#, "shop",
             "2 BadValue Unknown action type in privilege set: 'fly'"),
            (#"{ revokeRolesFromRole: "nope", roles: ["read"] }"#, "shop", "31 RoleNotFound Role nope@shop not found"),
            (#"{ revokeRolesFromRole: "read", roles: ["read"] }"#, "shop", "2 BadValue read@shop is a built-in role and cannot be modified"),
            (#"{ revokeRolesFromRole: "base", roles: [] }"#, "shop", #"2 BadValue revokeRolesFromRole command requires a non-empty "roles" array"#),
        ]
        for (command, database, expected) in cases {
            #expect(Self.error(try await Self.run(server, command, on: database)) == expected, "\(command)")
        }
        // In admin a role may reach other databases, the cluster and any resource.
        try await Self.ok(server, #"""
            { createRole: "ops", privileges: [{ resource: { cluster: true }, actions: ["serverStatus"] }, { resource: { anyResource: true }, actions: ["find"] },
              { resource: { system_buckets: "" }, actions: ["find"] }, { resource: { db: "shop", collection: "a" }, actions: ["find"] }],
              roles: [{ role: "read", db: "shop" }, { role: "base", db: "shop" }] }
            """#, on: "admin")
        // Actions MongoDB knows but doesn't document are accepted too.
        try await Self.ok(server, #"{ createRole: "resize", privileges: [{ resource: { cluster: true }, actions: ["replSetResizeOplog"] }], roles: [] }"#, on: "admin")
        // Revoking a role a role doesn't have, or one that doesn't exist, is fine.
        try await Self.ok(server, #"{ revokeRolesFromRole: "top", roles: ["base", "nope"] }"#)
    }

    @Test("Grants and revokes of privileges merge and split by resource; dropping a role takes it from users and roles")
    func privilegesAndDrops() async throws {
        let server = InMemoryMongoServer(configuration: SampleTest.configuration())
        try await Self.ok(server, #"{ createRole: "base", privileges: [{ resource: { db: "shop", collection: "orders" }, actions: ["find", "insert"] }], roles: [] }"#)
        try await Self.ok(server, #"""
            { grantPrivilegesToRole: "base", privileges: [{ resource: { db: "shop", collection: "orders" }, actions: ["update"] },
              { resource: { db: "shop", collection: "b" }, actions: ["find"] }] }
            """#)
        try await Self.ok(server, #"""
            { revokePrivilegesFromRole: "base", privileges: [{ resource: { db: "shop", collection: "orders" }, actions: ["find", "remove"] },
              { resource: { db: "shop", collection: "zzz" }, actions: ["find"] }] }
            """#)
        let base = Self.roles(try await Self.run(server, #"{ rolesInfo: "base", showPrivileges: true }"#))[0]
        #expect(base["privileges"] == (try SampleTest.value(#"""
            [{ resource: { db: "shop", collection: "orders" }, actions: ["insert", "update"] }, { resource: { db: "shop", collection: "b" }, actions: ["find"] }]
            """#)))
        try await Self.ok(server, #"{ createRole: "mid", privileges: [], roles: ["base"] }"#)
        try await Self.ok(server, #"{ createUser: "ann", pwd: "pw", roles: ["base", "mid", "read"] }"#)
        try await Self.ok(server, #"{ createRole: "adm", privileges: [], roles: [{ role: "base", db: "shop" }, { role: "read", db: "shop" }] }"#, on: "admin")
        try await Self.ok(server, #"{ dropRole: "base" }"#)
        #expect(Self.users(try await Self.run(server, #"{ usersInfo: "ann" }"#))[0]["roles"]
            == (try SampleTest.value(#"[{ role: "mid", db: "shop" }, { role: "read", db: "shop" }]"#)))
        #expect(Self.roles(try await Self.run(server, #"{ rolesInfo: "mid" }"#))[0]["roles"] == .array([]))
        #expect(Self.roles(try await Self.run(server, #"{ rolesInfo: "adm" }"#, on: "admin"))[0]["roles"] == (try SampleTest.value(#"[{ role: "read", db: "shop" }]"#)))
        // Dropping every role of a database also takes away its built-in roles' grants, as MongoDB does.
        let dropped = try await Self.run(server, "{ dropAllRolesFromDatabase: 1 }")
        #expect(dropped == ["n": .int32(1), "ok": .double(1)])
        #expect(Self.users(try await Self.run(server, #"{ usersInfo: "ann" }"#))[0]["roles"] == .array([]))
        #expect(Self.roles(try await Self.run(server, #"{ rolesInfo: "adm" }"#, on: "admin"))[0]["roles"] == .array([]))
    }

    @Test("Sign-in is decided at start: an open server stays open after createUser, and a server with users checks created ones for real")
    func signInRule() async throws {
        let open = InMemoryMongoServer(configuration: SampleTest.configuration())
        try await Self.ok(open, #"{ createUser: "ann", pwd: "pw", roles: [] }"#)
        #expect(SampleTest.isOK(try await SampleTest.run(open, "{ listDatabases: 1 }", on: "admin")))
        let status = try await SampleTest.run(open, "{ connectionStatus: 1, showPrivileges: true }", on: "admin")
        #expect(status["authInfo"]?.documentValue?["authenticatedUserPrivileges"]?.arrayValue?.count == 1)

        let closed = InMemoryMongoServer(users: [SampleUser(username: "root", password: "pw", roles: [RoleName(role: "root", db: "admin")])],
                                         configuration: SampleTest.configuration())
        #expect(Self.error(try await SampleTest.run(closed, "{ listDatabases: 1 }", on: "admin")) == "13 Unauthorized Command listDatabases requires authentication")
        let session = try await AdminTest.session(closed, user: "root", password: "pw")
        _ = try await session.runCommand(["createUser": .string("ann"), "pwd": .string("ann-pw"), "roles": .array([])], on: "shop")
        #expect(await AdminTest.signsIn(closed, user: "ann", password: "ann-pw", database: "shop"))
        _ = try await session.runCommand(["updateUser": .string("ann"), "pwd": .string("changed")], on: "shop")
        #expect(!(await AdminTest.signsIn(closed, user: "ann", password: "ann-pw", database: "shop")))
        #expect(await AdminTest.signsIn(closed, user: "ann", password: "changed", database: "shop"))
        _ = try await session.runCommand(["dropAllUsersFromDatabase": .int32(1)], on: "shop")
        #expect(!(await AdminTest.signsIn(closed, user: "ann", password: "changed", database: "shop")))
        let seeded = try #require(try await session.users(in: "admin").first)
        #expect(seeded.roles == [RoleName(role: "root", db: "admin")])
        await session.disconnect()
    }
}
