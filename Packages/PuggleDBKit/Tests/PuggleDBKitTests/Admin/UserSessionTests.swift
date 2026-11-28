import Foundation
import Testing
@testable import PuggleDBKit

/// The user and role session methods, through the client, against the in-memory server.
@Suite("Users and roles through a session", .timeLimit(.minutes(1)))
struct UserSessionTests {
    private static func server() -> InMemoryMongoServer {
        InMemoryMongoServer(configuration: SampleTest.configuration())
    }

    @Test("A user created through the session can sign in with that password, and once dropped can't: catches credentials that don't work")
    func createSignInDrop() async throws {
        let server = InMemoryMongoServer(users: [SampleUser(username: "root", password: "root-pw")], configuration: SampleTest.configuration())
        let session = try await AdminTest.session(server, user: "root", password: "root-pw")
        try await session.createUser(UserDraft(user: "ann", password: "ann-pw", roles: [RoleName(role: "read", db: "shop")]), in: "shop")
        #expect(await AdminTest.signsIn(server, user: "ann", password: "ann-pw", database: "shop"))
        #expect(!(await AdminTest.signsIn(server, user: "ann", password: "wrong", database: "shop")))
        try await session.dropUser("ann", in: "shop")
        #expect(!(await AdminTest.signsIn(server, user: "ann", password: "ann-pw", database: "shop")))
        await session.disconnect()
    }

    @Test("users(in:) lists a database's users by name with their restrictions, which need a second, exact-match usersInfo")
    func listsUsers() async throws {
        let server = Self.server()
        let log = CommandLog()
        try await AdminTest.withSession(RefusingServer(server, refusals: [:], log: log)) { session async throws in
            try await session.createUser(UserDraft(user: "zed", password: "pw"), in: "shop")
            try await session.createUser(UserDraft(user: "Ann", password: "pw", customData: ["team": .string("a")],
                                                   authenticationRestrictions: [AuthenticationRestriction(clientSource: ["10.0.0.0/8"])]), in: "shop")
            try await session.createUser(UserDraft(user: "bob", password: "pw"), in: "shop")
            try await session.createUser(UserDraft(user: "carl", password: "pw"), in: "other")
            let users = try await session.users(in: "shop")
            #expect(users.map(\.user) == ["Ann", "bob", "zed"])
            #expect(users[0].authenticationRestrictions == [AuthenticationRestriction(clientSource: ["10.0.0.0/8"])])
            #expect(users[0].customData == ["team": .string("a")])
            #expect(users[0].mechanisms == ["SCRAM-SHA-1", "SCRAM-SHA-256"])
            let infos = log.named("usersInfo")
            #expect(infos.count == 2)
            #expect(infos[0]["usersInfo"] == .int32(1))
            #expect(infos[1]["showAuthenticationRestrictions"] == .bool(true))
            #expect(infos[1]["usersInfo"]?.arrayValue?.count == 3)

            let all = try await session.allUsers()
            #expect(all.map(\.id) == ["other.carl", "shop.Ann", "shop.bob", "shop.zed"])
            #expect(log.named("usersInfo")[2]["usersInfo"] == .document(["forAllDBs": .bool(true)]))
            #expect(try await session.users(in: "empty").isEmpty)
        }
    }

    @Test("users(withRole:) finds users who have the role directly, in its database or every one")
    func usersWithRole() async throws {
        try await AdminTest.withSession(Self.server()) { session async throws in
            let read = RoleName(role: "read", db: "shop")
            try await session.createUser(UserDraft(user: "ann", password: "pw", roles: [read]), in: "shop")
            try await session.createUser(UserDraft(user: "bob", password: "pw", roles: [RoleName(role: "readWrite", db: "shop")]), in: "shop")
            try await session.createUser(UserDraft(user: "cy", password: "pw", roles: [read]), in: "admin")
            #expect(try await session.users(withRole: read, inAllDatabases: false).map(\.id) == ["shop.ann"])
            #expect(try await session.users(withRole: read, inAllDatabases: true).map(\.id) == ["admin.cy", "shop.ann"])
            // A certificate's user, in $external, has no password.
            try await session.createUser(UserDraft(user: "CN=ann,O=Example", roles: [read]), in: "$external")
            let external = try #require(try await session.users(in: "$external").first)
            #expect(external.mechanisms == ["external"])
            var draft = UserDraft(external)
            #expect(draft.problems(in: "$external", updating: external).isEmpty)
            draft.roles = []
            #expect(CommandBuilder.updateUser(draft, original: external)?.keys == ["updateUser", "roles"])
            try await session.updateUser(draft, original: external)
            #expect(try await session.users(in: "$external").first?.roles == [])
        }
    }

    @Test("updateUser sends only the changes, and its password and mechanisms work for signing in")
    func updatesUsers() async throws {
        let server = Self.server()
        let log = CommandLog()
        try await AdminTest.withSession(RefusingServer(server, refusals: [:], log: log)) { session async throws in
            try await session.createUser(UserDraft(user: "ann", password: "old-pw", customData: ["a": .int32(1)], mechanisms: ["SCRAM-SHA-1"]), in: "shop")
            var original = try #require(try await session.users(in: "shop").first)
            var draft = UserDraft(original)
            try await session.updateUser(draft, original: original)
            #expect(log.named("updateUser").isEmpty)

            draft.mechanisms = ["SCRAM-SHA-1", "SCRAM-SHA-256"]
            await #expect(throws: DatabaseError.invalidWrite(message: "Adding SCRAM-SHA-256 needs a new password: the server keeps only what each mechanism derives from the password, so it can’t add one without it.")) {
                try await session.updateUser(draft, original: original)
            }
            #expect(log.named("updateUser").isEmpty)
            draft.password = "new-pw"
            draft.customData = nil
            draft.roles = [RoleName(role: "read", db: "shop")]
            try await session.updateUser(draft, original: original)
            let sent = try #require(log.named("updateUser").first)
            #expect(sent.keys.filter { !$0.hasPrefix("$") && $0 != "lsid" } == ["updateUser", "pwd", "customData", "roles", "mechanisms"])
            original = try #require(try await session.users(in: "shop").first)
            #expect(original.mechanisms == ["SCRAM-SHA-1", "SCRAM-SHA-256"])
            #expect(original.customData == nil)
            #expect(original.document["customData"] == .document([:]))
            #expect(original.roles == [RoleName(role: "read", db: "shop")])
        }
        // Changing only the password keeps the mechanisms the user has: alone, a new password gets every one.
        try await AdminTest.withSession(server) { session async throws in
            try await session.createUser(UserDraft(user: "cy", password: "pw-1", mechanisms: ["SCRAM-SHA-256"]), in: "shop")
            let cy = try #require(try await session.users(in: "shop").first { $0.user == "cy" })
            var draft = UserDraft(cy)
            draft.password = "pw-2"
            try await session.updateUser(draft, original: cy)
            #expect(try await session.users(in: "shop").first { $0.user == "cy" }?.mechanisms == ["SCRAM-SHA-256"])
        }
        let fresh = InMemoryMongoServer(users: [SampleUser(username: "root", password: "pw")], configuration: SampleTest.configuration())
        let session = try await AdminTest.session(fresh, user: "root", password: "pw")
        try await session.createUser(UserDraft(user: "ann", password: "old-pw", mechanisms: ["SCRAM-SHA-1"]), in: "shop")
        let ann = try #require(try await session.users(in: "shop").first)
        try await session.updateUser(UserDraft(user: "ann", password: "new-pw", roles: [], mechanisms: ["SCRAM-SHA-256"]), original: ann)
        #expect(await AdminTest.signsIn(fresh, user: "ann", password: "new-pw", database: "shop"))
        #expect(!(await AdminTest.signsIn(fresh, user: "ann", password: "old-pw", database: "shop")))
        await session.disconnect()
    }

    @Test("Granting and revoking roles change the user's roles; none to grant sends nothing")
    func grantsAndRevokes() async throws {
        let log = CommandLog()
        try await AdminTest.withSession(RefusingServer(Self.server(), refusals: [:], log: log)) { session async throws in
            try await session.createUser(UserDraft(user: "ann", password: "pw"), in: "shop")
            try await session.grantRoles([RoleName(role: "read", db: "shop"), RoleName(role: "readWrite", db: "other")], toUser: "ann", in: "shop")
            #expect(try await session.users(in: "shop").first?.roles == [RoleName(role: "read", db: "shop"), RoleName(role: "readWrite", db: "other")])
            try await session.revokeRoles([RoleName(role: "read", db: "shop")], fromUser: "ann", in: "shop")
            #expect(try await session.users(in: "shop").first?.roles == [RoleName(role: "readWrite", db: "other")])
            try await session.grantRoles([], toUser: "ann", in: "shop")
            try await session.revokeRoles([], fromUser: "ann", in: "shop")
            #expect(log.named("grantRolesToUser").count == 1)
            #expect(log.named("revokeRolesFromUser").count == 1)
            do {
                try await session.grantRoles([RoleName(role: "nope", db: "shop")], toUser: "ann", in: "shop")
                Issue.record("A missing role was granted")
            } catch {
                #expect(AdminTest.refusal(error) == "31 RoleNotFound Could not find role: nope@shop")
            }
        }
    }

    @Test("Roles are created, listed by name with their privileges and restrictions, updated in parts and dropped")
    func roles() async throws {
        let log = CommandLog()
        try await AdminTest.withSession(RefusingServer(Self.server(), refusals: [:], log: log)) { session async throws in
            let orders = Privilege(resource: .collection(database: "shop", collection: "orders"), actions: ["insert", "find"])
            try await session.createRole(RoleDraft(role: "writer", privileges: [orders], roles: [RoleName(role: "read", db: "shop")],
                                                   authenticationRestrictions: [AuthenticationRestriction(clientSource: ["10.0.0.0/8"])]), in: "shop")
            try await session.createRole(RoleDraft(role: "Auditor"), in: "shop")
            let listed = try await session.roles(in: "shop", includingBuiltin: false)
            #expect(listed.map(\.role) == ["Auditor", "writer"])
            let writer = listed[1]
            #expect(writer.privileges == [Privilege(resource: .collection(database: "shop", collection: "orders"), actions: ["find", "insert"])])
            #expect(writer.authenticationRestrictions == [AuthenticationRestriction(clientSource: ["10.0.0.0/8"])])
            #expect(writer.inheritedPrivileges.contains { $0.resource == .collection(database: "shop", collection: "") && $0.actions.contains("find") })
            let info = try #require(log.named("rolesInfo").last)
            #expect(info["showPrivileges"] == .bool(true))
            #expect(info["showAuthenticationRestrictions"] == .bool(true))
            #expect(info["showBuiltinRoles"] == nil)

            let withBuiltin = try await session.roles(in: "shop", includingBuiltin: true)
            #expect(withBuiltin.map(\.role) == ["Auditor", "dbAdmin", "dbOwner", "enableSharding", "read", "readWrite", "userAdmin", "writer"])
            #expect(withBuiltin.first { $0.role == "read" }?.privileges.isEmpty == false)

            var draft = RoleDraft(writer)
            try await session.updateRole(draft, original: writer)
            #expect(log.named("updateRole").isEmpty)
            draft.roles = []
            try await session.updateRole(draft, original: writer)
            #expect(log.named("updateRole").first?.keys.filter { !$0.hasPrefix("$") && $0 != "lsid" } == ["updateRole", "roles"])
            #expect(try await session.roles(in: "shop", includingBuiltin: false).last?.roles == [])
            try await session.dropRole("writer", in: "shop")
            #expect(try await session.roles(in: "shop", includingBuiltin: false).map(\.role) == ["Auditor"])
        }
    }

    @Test("Problems and read-only connections refuse before anything is sent: catches a write sent from a read-only window")
    func refusesBeforeSending() async throws {
        let log = CommandLog()
        let server = RefusingServer(Self.server(), refusals: [:], log: log)
        try await AdminTest.withSession(server) { session async throws in
            await #expect(throws: DatabaseError.invalidWrite(message: "Enter a password.")) {
                try await session.createUser(UserDraft(user: "ann"), in: "shop")
            }
            await #expect(throws: DatabaseError.invalidWrite(message: "“read” is the name of a built-in role. Choose another name.")) {
                try await session.createRole(RoleDraft(role: "read"), in: "shop")
            }
        }
        try await AdminTest.withSession(server, readOnly: true) { session async throws in
            await #expect(throws: DatabaseError.readOnly) { try await session.createUser(UserDraft(user: "ann", password: "pw"), in: "shop") }
            await #expect(throws: DatabaseError.readOnly) { try await session.dropUser("ann", in: "shop") }
            await #expect(throws: DatabaseError.readOnly) { try await session.grantRoles([RoleName(role: "read", db: "shop")], toUser: "a", in: "shop") }
            await #expect(throws: DatabaseError.readOnly) { try await session.createRole(RoleDraft(role: "r"), in: "shop") }
            await #expect(throws: DatabaseError.readOnly) { try await session.dropRole("r", in: "shop") }
            // Reading users is fine.
            #expect(try await session.users(in: "shop").isEmpty)
        }
        #expect(log.all.allSatisfy { !["createUser", "createRole", "dropUser", "dropRole", "grantRolesToUser"].contains($0.keys.first ?? "") })
    }

    @Test("A refusal that quotes the password shows **** instead: catches a password echoed into the UI")
    func scrubsPasswords() async throws {
        let secret = "s3cret-Passw0rd"
        let echo: BSONDocument = [
            "ok": .double(0), "code": .int32(13), "codeName": .string("Unauthorized"),
            "errmsg": .string("not authorized on shop to execute command { createUser: \"ann\", pwd: \"\(secret)\", roles: [] }; \(secret)"),
        ]
        let server = RefusingServer(Self.server(), refusals: ["createUser": echo, "updateUser": echo])
        try await AdminTest.withSession(server) { session async throws in
            for attempt in 0..<2 {
                do {
                    if attempt == 0 {
                        try await session.createUser(UserDraft(user: "ann", password: secret), in: "shop")
                    } else {
                        let original = try #require(DatabaseUser(document: ["user": .string("ann"), "db": .string("shop"), "mechanisms": .array([])]))
                        try await session.updateUser(UserDraft(user: "ann", password: secret), original: original)
                    }
                    Issue.record("The refusal didn't come through")
                } catch {
                    let text = (error as? DatabaseError)?.errorDescription ?? ""
                    #expect(!text.contains(secret))
                    #expect(text.contains("pwd: \"****\""))
                    #expect(AdminTest.refusal(error).hasPrefix("13 Unauthorized"))
                }
            }
        }
    }

    @Test("The server's own refusals come through as they are: an existing user, a role cycle")
    func serverRefusals() async throws {
        try await AdminTest.withSession(Self.server()) { session async throws in
            try await session.createUser(UserDraft(user: "ann", password: "pw"), in: "shop")
            do {
                try await session.createUser(UserDraft(user: "ann", password: "pw"), in: "shop")
                Issue.record("A second ann was created")
            } catch {
                #expect(AdminTest.refusal(error) == "51003 Location51003 User \"ann@shop\" already exists")
            }
            try await session.createRole(RoleDraft(role: "a"), in: "shop")
            try await session.createRole(RoleDraft(role: "b", roles: [RoleName(role: "a", db: "shop")]), in: "shop")
            let a = try #require(try await session.roles(in: "shop", includingBuiltin: false).first { $0.role == "a" })
            do {
                try await session.updateRole(RoleDraft(role: "a", roles: [RoleName(role: "b", db: "shop")]), original: a)
                Issue.record("A cycle was made")
            } catch {
                #expect(AdminTest.refusal(error) == "49 InvalidRoleModification Granting roles to a@shop would introduce a cycle in the role graph")
            }
        }
    }
}
