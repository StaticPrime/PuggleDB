import Foundation
import Testing
@testable import PuggleDBKit

/// Users and roles as replies describe them, the commands that change them, and the catalogs.
@Suite("Users and roles")
struct UsersAndRolesTests {
    // Entries as MongoDB 8.0.38 sent them.
    private static let plainUser = #"""
        { _id: "shop.ann", userId: BinData(4, "NFbSR/dYR+2mng9DMN1nqA=="), user: "ann", db: "shop", customData: { team: "sales" },
          roles: [{ role: "readWrite", db: "shop" }, { role: "read", db: "shop" }], mechanisms: ["SCRAM-SHA-1", "SCRAM-SHA-256"] }
        """#
    private static let detailedUser = #"""
        { _id: "shop.ann", userId: BinData(4, "NFbSR/dYR+2mng9DMN1nqA=="), user: "ann", db: "shop", mechanisms: ["SCRAM-SHA-1", "SCRAM-SHA-256"],
          authenticationRestrictions: [{ clientSource: ["127.0.0.1", "10.0.0.0/8"], serverAddress: ["127.0.0.1"] }],
          customData: { team: "sales" }, roles: [{ role: "readWrite", db: "shop" }, { role: "read", db: "shop" }],
          inheritedRoles: [{ role: "readWrite", db: "shop" }, { role: "read", db: "shop" }],
          inheritedPrivileges: [{ resource: { db: "shop", collection: "" }, actions: ["find", "insert"] }],
          inheritedAuthenticationRestrictions: [] }
        """#
    private static let customRole = #"""
        { _id: "shop.mid", role: "mid", db: "shop", privileges: [{ resource: { db: "shop", collection: "" }, actions: ["createIndex"] }],
          roles: [{ role: "read", db: "shop" }, { role: "base", db: "shop" }], authenticationRestrictions: [[{ serverAddress: ["127.0.0.1"] }]],
          isBuiltin: false, inheritedRoles: [{ role: "read", db: "shop" }, { role: "base", db: "shop" }],
          inheritedPrivileges: [{ resource: { db: "shop", collection: "" }, actions: ["createIndex"] },
                                { resource: { db: "shop", collection: "orders" }, actions: ["find", "insert"] }],
          inheritedAuthenticationRestrictions: [[{ serverAddress: ["127.0.0.1"] }], [{ clientSource: ["10.0.0.0/8"] }]] }
        """#
    private static let builtinRole = #"""
        { role: "backup", db: "admin", isBuiltin: true, roles: [], inheritedRoles: [],
          privileges: [{ resource: { anyResource: true }, actions: ["collStats", "listCollections"] },
                       { resource: { db: "", collection: "" }, actions: ["find"] }, { resource: { system_buckets: "" }, actions: ["find"] },
                       { resource: { cluster: true }, actions: ["serverStatus"] }],
          inheritedPrivileges: [], authenticationRestrictions: [], inheritedAuthenticationRestrictions: [] }
        """#

    private static func user(_ text: String) throws -> DatabaseUser {
        try #require(DatabaseUser(document: try SampleTest.document(text)))
    }

    private static func role(_ text: String) throws -> DatabaseRole {
        try #require(DatabaseRole(document: try SampleTest.document(text)))
    }

    // MARK: Reading replies

    @Test("A usersInfo entry reads with its roles, mechanisms and custom data; restrictions only come with the details")
    func readsUsers() throws {
        let plain = try Self.user(Self.plainUser)
        #expect(plain.user == "ann")
        #expect(plain.db == "shop")
        #expect(plain.id == "shop.ann")
        #expect(plain.roles == [RoleName(role: "readWrite", db: "shop"), RoleName(role: "read", db: "shop")])
        #expect(plain.mechanisms == ["SCRAM-SHA-1", "SCRAM-SHA-256"])
        #expect(plain.customData == ["team": .string("sales")])
        #expect(plain.authenticationRestrictions.isEmpty)
        #expect(plain.document == (try SampleTest.document(Self.plainUser)))
        let detailed = try Self.user(Self.detailedUser)
        #expect(detailed.authenticationRestrictions == [AuthenticationRestriction(clientSource: ["127.0.0.1", "10.0.0.0/8"], serverAddress: ["127.0.0.1"])])
        let cleared = try Self.user(#"{ user: "bo", db: "shop", customData: {}, roles: [], mechanisms: ["SCRAM-SHA-256"] }"#)
        #expect(cleared.customData == nil)
        #expect(DatabaseUser(document: ["user": .string("x")]) == nil)
    }

    @Test("A rolesInfo entry reads with its own and inherited privileges, and restrictions in either nesting: catches a role's [[…]] restrictions read as none")
    func readsRoles() throws {
        let custom = try Self.role(Self.customRole)
        #expect(custom.name == RoleName(role: "mid", db: "shop"))
        #expect(custom.isBuiltin == false)
        #expect(custom.roles == [RoleName(role: "read", db: "shop"), RoleName(role: "base", db: "shop")])
        #expect(custom.privileges == [Privilege(resource: .collection(database: "shop", collection: ""), actions: ["createIndex"])])
        #expect(custom.inheritedPrivileges.count == 2)
        #expect(custom.authenticationRestrictions == [AuthenticationRestriction(serverAddress: ["127.0.0.1"])])
        let builtin = try Self.role(Self.builtinRole)
        #expect(builtin.isBuiltin)
        #expect(builtin.privileges.map(\.resource) == [
            .anyResource, .collection(database: "", collection: ""), .other(["system_buckets": .string("")]), .cluster,
        ])
        #expect(builtin.authenticationRestrictions.isEmpty)
    }

    @Test("Role names read from strings (the given database) and { role, db }; anything else is nil")
    func roleNames() {
        #expect(RoleName(.string("read"), database: "shop") == RoleName(role: "read", db: "shop"))
        #expect(RoleName(.document(["role": .string("root"), "db": .string("admin")]), database: "shop") == RoleName(role: "root", db: "admin"))
        #expect(RoleName(.document(["role": .string("root")]), database: "shop") == nil)
        #expect(RoleName(.string(""), database: "shop") == nil)
        #expect(RoleName(.int32(1), database: "shop") == nil)
        #expect(RoleName(role: "b", db: "a") < RoleName(role: "a", db: "b"))
        #expect(RoleName(role: "read", db: "shop").document == ["role": .string("read"), "db": .string("shop")])
    }

    @Test("Restrictions write only the lists they have, and read a lone address; one with neither list is nil")
    func restrictions() {
        let restriction = AuthenticationRestriction(clientSource: ["192.0.2.0/24"])
        #expect(restriction.document == ["clientSource": .array([.string("192.0.2.0/24")])])
        #expect(AuthenticationRestriction(document: restriction.document) == restriction)
        #expect(AuthenticationRestriction(document: ["serverAddress": .string("10.1.1.1")]) == AuthenticationRestriction(serverAddress: ["10.1.1.1"]))
        #expect(AuthenticationRestriction(document: [:]) == nil)
    }

    @Test("Resources read and write every shape, keep unknown ones whole, and describe themselves plainly: catches a role losing a privilege it can't name")
    func resources() {
        let cases: [(BSONDocument, PrivilegeResource, String)] = [
            (["db": .string("shop"), "collection": .string("orders")], .collection(database: "shop", collection: "orders"), "shop.orders"),
            (["db": .string("shop"), "collection": .string("")], .collection(database: "shop", collection: ""), "Every collection in shop"),
            (["db": .string(""), "collection": .string("")], .collection(database: "", collection: ""), "Every collection in every database"),
            (["db": .string(""), "collection": .string("system.js")], .collection(database: "", collection: "system.js"), "system.js in every database"),
            (["cluster": .bool(true)], .cluster, "The cluster"),
            (["anyResource": .bool(true)], .anyResource, "Any resource"),
            (["system_buckets": .string("")], .other(["system_buckets": .string("")]), "Time series buckets of every collection in every database"),
            (["db": .string("shop"), "system_buckets": .string("weather")], .other(["db": .string("shop"), "system_buckets": .string("weather")]),
             "Time series buckets of shop.weather"),
            (["db": .string("shop"), "collection": .string("a"), "extra": .int32(1)],
             .other(["db": .string("shop"), "collection": .string("a"), "extra": .int32(1)]), #"{ db: "shop", collection: "a", extra: 1 }"#),
        ]
        for (document, resource, description) in cases {
            #expect(PrivilegeResource(document: document) == resource)
            #expect(resource.document == document)
            #expect(resource.description == description)
        }
        #expect(PrivilegeResource(document: [:]) == nil)
        let privilege = Privilege(resource: .cluster, actions: ["serverStatus"])
        #expect(Privilege(document: privilege.document) == privilege)
        #expect(Privilege(document: ["actions": .array([])]) == nil)
    }

    // MARK: Commands

    @Test("createUser always sends the roles, and mechanisms, custom data and restrictions only when there are some")
    func createUserCommand() throws {
        let minimal = CommandBuilder.createUser(UserDraft(user: "ann", password: "pw"))
        #expect(minimal == ["createUser": .string("ann"), "pwd": .string("pw"), "roles": .array([])])
        // A $external user has no password here, and sending one is refused.
        #expect(CommandBuilder.createUser(UserDraft(user: "CN=ann")) == ["createUser": .string("CN=ann"), "roles": .array([])])
        #expect(CommandBuilder.createUser(UserDraft(user: "CN=ann", password: "")) == ["createUser": .string("CN=ann"), "roles": .array([])])
        let full = CommandBuilder.createUser(UserDraft(
            user: "ann", password: "pw", roles: [RoleName(role: "read", db: "shop")], customData: ["team": .string("sales")],
            mechanisms: ["SCRAM-SHA-256"], authenticationRestrictions: [AuthenticationRestriction(clientSource: ["10.0.0.0/8"])]
        ))
        #expect(full == (try SampleTest.document(#"""
            { createUser: "ann", pwd: "pw", customData: { team: "sales" }, roles: [{ role: "read", db: "shop" }],
              authenticationRestrictions: [{ clientSource: ["10.0.0.0/8"] }], mechanisms: ["SCRAM-SHA-256"] }
            """#)))
    }

    @Test("updateUser sends only what changed, compares lists as sets, and is nil when nothing did: catches a reordered list rewriting a user")
    func updateUserDiff() throws {
        let original = try Self.user(Self.detailedUser)
        var draft = UserDraft(original)
        #expect(CommandBuilder.updateUser(draft, original: original) == nil)
        draft.roles.reverse()
        draft.mechanisms.reverse()
        #expect(CommandBuilder.updateUser(draft, original: original) == nil)
        draft.password = ""
        #expect(CommandBuilder.updateUser(draft, original: original) == nil)

        draft.password = "new secret"
        draft.roles.append(RoleName(role: "dbAdmin", db: "shop"))
        let changed = try #require(CommandBuilder.updateUser(draft, original: original))
        // A new password brings the mechanisms along, unchanged: alone, it would give the user every mechanism.
        #expect(changed.keys == ["updateUser", "pwd", "roles", "mechanisms"])
        #expect(changed["pwd"] == .string("new secret"))
        #expect(changed["roles"]?.arrayValue?.count == 3)
        #expect(Set(changed["mechanisms"]?.arrayValue ?? []) == [.string("SCRAM-SHA-1"), .string("SCRAM-SHA-256")])
        let only256 = try Self.user(#"{ user: "cy", db: "shop", roles: [], mechanisms: ["SCRAM-SHA-256"] }"#)
        var password = UserDraft(only256)
        password.password = "new"
        #expect(CommandBuilder.updateUser(password, original: only256)
            == ["updateUser": .string("cy"), "pwd": .string("new"), "mechanisms": .array([.string("SCRAM-SHA-256")])])

        var cleared = UserDraft(original)
        cleared.customData = nil
        cleared.authenticationRestrictions = []
        cleared.mechanisms = ["SCRAM-SHA-256"]
        #expect(CommandBuilder.updateUser(cleared, original: original) == (try SampleTest.document(
            #"{ updateUser: "ann", customData: {}, authenticationRestrictions: [], mechanisms: ["SCRAM-SHA-256"] }"#)))

        // An empty list of mechanisms means both, which this user has.
        var defaults = UserDraft(original)
        defaults.mechanisms = []
        #expect(CommandBuilder.updateUser(defaults, original: original) == nil)
        // Empty custom data is none, as the original has none here.
        var renamed = UserDraft(try Self.user(#"{ user: "bo", db: "shop", roles: [], mechanisms: ["SCRAM-SHA-1"] }"#))
        renamed.customData = [:]
        renamed.user = "other"
        let named = CommandBuilder.updateUser(renamed, original: try Self.user(#"{ user: "bo", db: "shop", roles: [], mechanisms: ["SCRAM-SHA-1"] }"#))
        #expect(named == nil)
    }

    @Test("createRole always sends privileges and roles; updateRole sends changed parts whole, privileges compared as the server keeps them")
    func roleCommands() throws {
        #expect(CommandBuilder.createRole(RoleDraft(role: "auditor")) == ["createRole": .string("auditor"), "privileges": .array([]), "roles": .array([])])
        let original = try Self.role(Self.customRole)
        var draft = RoleDraft(original)
        #expect(CommandBuilder.updateRole(draft, original: original) == nil)
        // The same actions on the same resource, split in two and reordered: the server would keep the same thing.
        draft.privileges = [
            Privilege(resource: .collection(database: "shop", collection: ""), actions: []),
            Privilege(resource: .collection(database: "shop", collection: ""), actions: ["createIndex"]),
        ]
        draft.roles.reverse()
        #expect(CommandBuilder.updateRole(draft, original: original) == nil)
        draft.privileges.append(Privilege(resource: .collection(database: "shop", collection: "orders"), actions: ["find"]))
        draft.authenticationRestrictions = []
        let changed = try #require(CommandBuilder.updateRole(draft, original: original))
        #expect(changed.keys == ["updateRole", "privileges", "authenticationRestrictions"])
        #expect(changed["privileges"]?.arrayValue?.count == 3)
        #expect(changed["authenticationRestrictions"] == .array([]))
    }

    @Test("Show Code writes runCommand on the user's database with passwordPrompt(), never the password: catches a password in Show Code")
    func shellCode() throws {
        let secret = "Tr0ub4dor&3-quiet"
        let command = CommandBuilder.createUser(UserDraft(user: "ann", password: secret, roles: [RoleName(role: "read", db: "shop")]))
        let code = CommandBuilder.shellCode(command, database: "shop")
        #expect(code == #"""
            db.getSiblingDB("shop").runCommand({
              createUser: "ann",
              pwd: passwordPrompt(),
              roles: [{ role: "read", db: "shop" }]
            })
            """#)
        #expect(!code.contains(secret))
        let update = try #require(CommandBuilder.updateUser(UserDraft(user: "ann", password: secret), original: try Self.user(Self.plainUser)))
        let updateCode = CommandBuilder.shellCode(update, database: "sh\"op")
        #expect(!updateCode.contains(secret))
        #expect(updateCode.hasPrefix(#"db.getSiblingDB("sh\"op").runCommand({"#))
        #expect(updateCode.contains("pwd: passwordPrompt()"))
        // A long command breaks into lines.
        #expect(updateCode.contains("\n"))
        #expect(CommandBuilder.shellCode(CommandBuilder.dropUser("ann"), database: "shop") == #"db.getSiblingDB("shop").runCommand({ dropUser: "ann" })"#)
    }

    @Test("Printing or dumping a draft shows **** for its password: catches a password in a log")
    func draftRedaction() {
        let draft = UserDraft(user: "ann", password: "hunter2-secret", roles: [RoleName(role: "read", db: "shop")])
        var dumped = ""
        dump(draft, to: &dumped)
        for text in [String(describing: draft), String(reflecting: draft), "\(draft)", dumped] {
            #expect(!text.contains("hunter2-secret"))
        }
        #expect(String(describing: draft).contains("password: ****"))
        #expect(String(describing: UserDraft(user: "x")).contains("password: none"))
    }

    // MARK: Checking drafts

    @Test("A user draft's problems are those the server would refuse, in sentences, before anything is sent")
    func userProblems() throws {
        #expect(UserDraft(user: "ann", password: "pw").problems(in: "shop").isEmpty)
        #expect(UserDraft(user: "", password: "").problems(in: "shop") == ["Enter a user name.", "Enter a password."])
        #expect(UserDraft(user: "CN=ann").problems(in: "$external").isEmpty)
        #expect(UserDraft(user: "CN=ann", password: "pw").problems(in: "$external")
            == ["Users of $external sign in with a certificate or LDAP, so they can’t have a password here."])
        #expect(UserDraft(user: "ann", password: "pw", mechanisms: ["PLAIN"]).problems(in: "shop")
            == ["“PLAIN” isn’t a mechanism users can have: choose SCRAM-SHA-256, SCRAM-SHA-1 or both."])
        let restricted = UserDraft(user: "ann", password: "pw", authenticationRestrictions: [
            AuthenticationRestriction(clientSource: ["10.0.0.0/8", "999.1.1.1", "2001:db8::/32", "10.0.0.0/33"]), AuthenticationRestriction(),
        ])
        #expect(restricted.problems(in: "shop") == [
            "“999.1.1.1” isn’t an IP address or a CIDR range such as 192.0.2.0/24.",
            "“10.0.0.0/33” isn’t an IP address or a CIDR range such as 192.0.2.0/24.",
            "An authentication restriction needs a client source or a server address.",
        ])
        let original = try Self.user(#"{ user: "bo", db: "shop", roles: [], mechanisms: ["SCRAM-SHA-1"] }"#)
        var draft = UserDraft(original)
        #expect(draft.problems(in: "shop", updating: original).isEmpty)
        draft.mechanisms = ["SCRAM-SHA-1", "SCRAM-SHA-256"]
        #expect(draft.problems(in: "shop", updating: original)
            == ["Adding SCRAM-SHA-256 needs a new password: the server keeps only what each mechanism derives from the password, so it can’t add one without it."])
        draft.password = "new"
        #expect(draft.problems(in: "shop", updating: original).isEmpty)
        draft.user = "robert"
        #expect(draft.problems(in: "shop", updating: original) == ["A user can’t be renamed. Create a user named “robert” and drop “bo” instead."])
    }

    @Test("A role draft's problems: built-in names, empty or unknown actions, other databases outside admin, inheriting itself")
    func roleProblems() throws {
        #expect(RoleDraft(role: "auditor", privileges: [Privilege(resource: .collection(database: "shop", collection: "orders"), actions: ["find"])])
            .problems(in: "shop").isEmpty)
        #expect(RoleDraft(role: "read").problems(in: "shop") == ["“read” is the name of a built-in role. Choose another name."])
        #expect(RoleDraft(role: "root").problems(in: "shop").isEmpty)
        #expect(RoleDraft(role: "root").problems(in: "admin") == ["“root” is the name of a built-in role. Choose another name."])
        let bad = RoleDraft(role: "x", privileges: [
            Privilege(resource: .cluster, actions: []),
            Privilege(resource: .collection(database: "other", collection: ""), actions: ["fly", "replSetResizeOplog"]),
        ], roles: [RoleName(role: "read", db: "other"), RoleName(role: "x", db: "shop")])
        #expect(bad.problems(in: "shop") == [
            "Choose at least one action for The cluster.",
            "“fly” isn’t a privilege action MongoDB knows.",
            "A role in shop can have privileges only on shop’s collections. Create the role in admin to give it privileges on other databases or the cluster.",
            "A role in shop can inherit only roles of shop, not read of other. Create the role in admin to inherit roles of other databases.",
            "A role can’t inherit itself.",
        ])
        let anywhere = RoleDraft(role: "ops", privileges: [Privilege(resource: .cluster, actions: ["serverStatus"])], roles: [RoleName(role: "read", db: "shop")])
        #expect(anywhere.problems(in: "admin").isEmpty)
        let builtin = try Self.role(Self.builtinRole)
        #expect(RoleDraft(builtin).problems(in: "admin", updating: builtin) == ["Built-in roles can’t be changed."])
        let custom = try Self.role(Self.customRole)
        var renamed = RoleDraft(custom)
        renamed.role = "middle"
        #expect(renamed.problems(in: "shop", updating: custom) == ["A role can’t be renamed. Create a role named “middle” and drop “mid” instead."])
    }

    @Test("Addresses and CIDR ranges are checked as MongoDB reads them: IPv4 and IPv6, with an optional prefix that fits")
    func addresses() {
        for valid in ["127.0.0.1", "10.0.0.0/8", "0.0.0.0/0", "::1", "2001:db8::/32", "192.0.2.1/32", "::/0"] {
            #expect(UserAdministration.isAddressOrRange(valid), "\(valid)")
        }
        for invalid in ["", "localhost", "999.1.1.1", "10.0.0.0/", "10.0.0.0/x", "10.0.0.0/33", "::1/129", "1.2.3", "10.0.0.0/8/8", "fe80::1%en0", "/8"] {
            #expect(!UserAdministration.isAddressOrRange(invalid), "\(invalid)")
        }
    }

    // MARK: Catalogs

    @Test("The privilege actions are MongoDB 8.0's documented 119, in its 11 groups, each once with a summary: catches a missing or doubled action")
    func privilegeActions() {
        let groups = PrivilegeActions.groups
        #expect(groups.map(\.name) == [
            "Query and Write Actions", "Database Management Actions", "Deployment Management Actions", "Change Stream Actions", "Replication Actions",
            "Sharding Actions", "Server Administration Actions", "Session Actions", "Search Index Actions", "Diagnostic Actions", "Internal Actions",
        ])
        #expect(groups.map(\.actions.count) == [6, 23, 9, 1, 7, 20, 27, 3, 4, 16, 3])
        let actions = groups.flatMap(\.actions)
        #expect(Set(actions.map(\.name)).count == 119)
        for action in actions {
            #expect(!action.summary.isEmpty && action.summary.hasSuffix("."), "\(action.name)")
            #expect(PrivilegeActions.knownNames.contains(action.name))
        }
        #expect(PrivilegeActions.action(named: "find")?.scope == .collection)
        #expect(PrivilegeActions.action(named: "serverStatus")?.scope == .cluster)
        #expect(PrivilegeActions.action(named: "enableSharding")?.scope == .both)
        #expect(PrivilegeActions.action(named: "fly") == nil)
        // MongoDB 8.0 knows 171 action names; the rest are its own roles' and machinery's.
        #expect(PrivilegeActions.knownNames.count == 171)
        #expect(PrivilegeActions.knownNames.contains("replSetResizeOplog"))
    }

    @Test("The built-in roles are MongoDB 8.0's, each once, in the documented groups, with which ones live only in admin")
    func builtinRoles() {
        let roles = BuiltinRoles.all
        #expect(roles.map(\.name) == [
            "read", "readWrite", "dbAdmin", "dbOwner", "userAdmin", "clusterAdmin", "clusterManager", "clusterMonitor", "directShardOperations",
            "enableSharding", "hostManager", "searchCoordinator", "backup", "restore", "readAnyDatabase", "readWriteAnyDatabase",
            "userAdminAnyDatabase", "dbAdminAnyDatabase", "root",
        ])
        #expect(Set(roles.map(\.group)) == [
            "Database User Roles", "Database Administration Roles", "Cluster Administration Roles", "Backup and Restoration Roles", "All-Database Roles",
            "Superuser Roles",
        ])
        #expect(roles.filter { !$0.isAdminOnly }.map(\.name) == ["read", "readWrite", "dbAdmin", "dbOwner", "userAdmin", "enableSharding"])
        #expect(roles.allSatisfy { !$0.summary.isEmpty && $0.summary.hasSuffix(".") })
        #expect(BuiltinRoles.named("__system") == nil)
        #expect(BuiltinRoles.named("root")?.group == "Superuser Roles")
    }
}
