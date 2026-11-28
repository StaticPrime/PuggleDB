import Foundation

/// A role and the database it's defined in: `{ role: "readWrite", db: "shop" }`.
public struct RoleName: Hashable, Sendable, Comparable, Identifiable {
    public var role: String
    public var db: String

    public init(role: String, db: String) {
        self.role = role
        self.db = db
    }

    /// From a `{ role, db }` document, or a bare role name, which means a role of `database`. Nil for anything else,
    /// such as a document without `db` or an empty name.
    public init?(_ value: BSONValue, database: String) {
        switch value {
        case .string(let role) where !role.isEmpty:
            self.init(role: role, db: database)
        case .document(let document):
            guard case .string(let role)? = document["role"], case .string(let db)? = document["db"], !role.isEmpty else { return nil }
            self.init(role: role, db: db)
        default:
            return nil
        }
    }

    public var document: BSONDocument { ["role": .string(role), "db": .string(db)] }
    public var id: String { db + "." + role }

    public static func < (lhs: RoleName, rhs: RoleName) -> Bool {
        (lhs.db, lhs.role) < (rhs.db, rhs.role)
    }
}

/// Where a user may connect from, and to.
public struct AuthenticationRestriction: Hashable, Sendable {
    /// Addresses or CIDR ranges the user may connect from ("192.0.2.0/24").
    public var clientSource: [String]
    /// Addresses or CIDR ranges of the servers the user may connect to.
    public var serverAddress: [String]

    public init(clientSource: [String] = [], serverAddress: [String] = []) {
        self.clientSource = clientSource
        self.serverAddress = serverAddress
    }

    /// From a `{ clientSource, serverAddress }` document; nil when it has neither.
    public init?(document: BSONDocument) {
        let clientSource = Self.addresses(document["clientSource"])
        let serverAddress = Self.addresses(document["serverAddress"])
        guard clientSource != nil || serverAddress != nil else { return nil }
        self.init(clientSource: clientSource ?? [], serverAddress: serverAddress ?? [])
    }

    /// `{ clientSource, serverAddress }`, each only when it lists something.
    public var document: BSONDocument {
        var document = BSONDocument()
        if !clientSource.isEmpty { document.append("clientSource", .array(clientSource.map(BSONValue.string))) }
        if !serverAddress.isEmpty { document.append("serverAddress", .array(serverAddress.map(BSONValue.string))) }
        return document
    }

    private static func addresses(_ value: BSONValue?) -> [String]? {
        switch value {
        case .array(let elements)?: elements.compactMap(\.stringValue)
        case .string(let address)?: [address]
        default: nil
        }
    }

    /// A user's or role's restrictions as a reply lists them: a user's are documents, while `rolesInfo` wraps a role's
    /// in arrays (`[[{ clientSource: […] }]]`), so both are read.
    static func list(_ value: BSONValue?) -> [AuthenticationRestriction] {
        guard case .array(let elements)? = value else { return [] }
        var restrictions: [AuthenticationRestriction] = []
        for element in elements {
            switch element {
            case .document(let document):
                if let restriction = AuthenticationRestriction(document: document) { restrictions.append(restriction) }
            case .array(let inner):
                restrictions += inner.compactMap { $0.documentValue.flatMap(AuthenticationRestriction.init(document:)) }
            default:
                continue
            }
        }
        return restrictions
    }
}

/// A user, as `usersInfo` describes them.
public struct DatabaseUser: Hashable, Sendable, Identifiable {
    public var user: String
    /// The database the user is defined in (and signs in against).
    public var db: String
    public var roles: [RoleName]
    /// "SCRAM-SHA-256", "SCRAM-SHA-1".
    public var mechanisms: [String]
    /// Nil when the user has none, or an empty document (all `updateUser` can leave behind when custom data is taken
    /// away).
    public var customData: BSONDocument?
    public var authenticationRestrictions: [AuthenticationRestriction]
    /// The whole `usersInfo` entry, for Show JSON.
    public var document: BSONDocument

    /// From a `usersInfo` entry; nil when it lacks `user` or `db`.
    public init?(document: BSONDocument) {
        guard case .string(let user)? = document["user"], case .string(let db)? = document["db"] else { return nil }
        self.user = user
        self.db = db
        roles = (document["roles"]?.arrayValue ?? []).compactMap { RoleName($0, database: db) }
        mechanisms = (document["mechanisms"]?.arrayValue ?? []).compactMap(\.stringValue)
        if case .document(let data)? = document["customData"], !data.isEmpty { customData = data } else { customData = nil }
        authenticationRestrictions = AuthenticationRestriction.list(document["authenticationRestrictions"])
        self.document = document
    }

    public var id: String { db + "." + user }
}

/// What a privilege is on.
public enum PrivilegeResource: Hashable, Sendable {
    /// A collection of a database. An empty database means every database's; an empty collection means every
    /// collection of the database (but not `system.*` ones).
    case collection(database: String, collection: String)
    case cluster
    case anyResource
    /// A resource of another shape, kept as the server sent it so editing a role never loses it: the time series
    /// buckets some built-in roles name (`{ db, system_buckets }`), or one a later server adds.
    case other(BSONDocument)

    /// From a privilege's `resource`; nil only for an empty document.
    public init?(document: BSONDocument) {
        guard !document.isEmpty else { return nil }
        if document.count == 1, document["anyResource"] == .bool(true) {
            self = .anyResource
        } else if document.count == 1, document["cluster"] == .bool(true) {
            self = .cluster
        } else if document.count == 2, case .string(let database)? = document["db"], case .string(let collection)? = document["collection"] {
            self = .collection(database: database, collection: collection)
        } else {
            self = .other(document)
        }
    }

    public var document: BSONDocument {
        switch self {
        case .collection(let database, let collection): ["db": .string(database), "collection": .string(collection)]
        case .cluster: ["cluster": .bool(true)]
        case .anyResource: ["anyResource": .bool(true)]
        case .other(let document): document
        }
    }

    /// "shop.orders", "Every collection in shop", "Every collection in every database", "orders in every database",
    /// "The cluster", "Any resource"; time series buckets as "Time series buckets of shop.weather".
    public var description: String {
        switch self {
        case .collection(let database, let collection):
            switch (database.isEmpty, collection.isEmpty) {
            case (true, true): return "Every collection in every database"
            case (false, true): return "Every collection in \(database)"
            case (true, false): return "\(collection) in every database"
            case (false, false): return "\(database).\(collection)"
            }
        case .cluster:
            return "The cluster"
        case .anyResource:
            return "Any resource"
        case .other(let document):
            if case .string(let buckets)? = document["system_buckets"], document.keys.allSatisfy({ $0 == "system_buckets" || $0 == "db" }) {
                let database = document["db"]?.stringValue ?? ""
                switch (database.isEmpty, buckets.isEmpty) {
                case (true, true): return "Time series buckets of every collection in every database"
                case (false, true): return "Time series buckets of every collection in \(database)"
                case (true, false): return "Time series buckets of \(buckets) in every database"
                case (false, false): return "Time series buckets of \(database).\(buckets)"
                }
            }
            return ShellSyntax.format(.document(document))
        }
    }
}

/// Actions allowed on a resource.
public struct Privilege: Hashable, Sendable {
    public var resource: PrivilegeResource
    /// "find", "insert", "createIndex"… (`PrivilegeActions`).
    public var actions: [String]

    public init(resource: PrivilegeResource, actions: [String]) {
        self.resource = resource
        self.actions = actions
    }

    /// From a `{ resource, actions }` document; nil without a resource.
    public init?(document: BSONDocument) {
        guard let resourceDocument = document["resource"]?.documentValue, let resource = PrivilegeResource(document: resourceDocument) else {
            return nil
        }
        self.init(resource: resource, actions: (document["actions"]?.arrayValue ?? []).compactMap(\.stringValue))
    }

    public var document: BSONDocument {
        ["resource": .document(resource.document), "actions": .array(actions.map(BSONValue.string))]
    }
}

/// A role, as `rolesInfo` describes it (with its privileges).
public struct DatabaseRole: Hashable, Sendable, Identifiable {
    public var role: String
    public var db: String
    public var isBuiltin: Bool
    /// The roles it inherits from.
    public var roles: [RoleName]
    /// Its own privileges.
    public var privileges: [Privilege]
    /// Every privilege it has, its own and inherited ones.
    public var inheritedPrivileges: [Privilege]
    public var authenticationRestrictions: [AuthenticationRestriction]
    /// The whole `rolesInfo` entry, for Show JSON.
    public var document: BSONDocument

    /// From a `rolesInfo` entry; nil when it lacks `role` or `db`.
    public init?(document: BSONDocument) {
        guard case .string(let role)? = document["role"], case .string(let db)? = document["db"] else { return nil }
        self.role = role
        self.db = db
        isBuiltin = document["isBuiltin"]?.flag ?? false
        roles = (document["roles"]?.arrayValue ?? []).compactMap { RoleName($0, database: db) }
        privileges = Self.privileges(document["privileges"])
        inheritedPrivileges = Self.privileges(document["inheritedPrivileges"])
        authenticationRestrictions = AuthenticationRestriction.list(document["authenticationRestrictions"])
        self.document = document
    }

    public var name: RoleName { RoleName(role: role, db: db) }
    public var id: String { db + "." + role }

    private static func privileges(_ value: BSONValue?) -> [Privilege] {
        (value?.arrayValue ?? []).compactMap { $0.documentValue.flatMap(Privilege.init(document:)) }
    }
}

/// A user to create, or a user as edited. Printing or dumping it shows `****` for the password.
public struct UserDraft: Hashable, Sendable {
    public var user: String
    /// Needed to create a user; nil (or empty) keeps the password when updating.
    public var password: String?
    public var roles: [RoleName]
    /// Nil or an empty document: no custom data. Updating a user that has some to nil sends `customData: {}`, since
    /// `updateUser` can't remove the field.
    public var customData: BSONDocument?
    /// "SCRAM-SHA-256", "SCRAM-SHA-1"; empty for the server's default (both).
    public var mechanisms: [String]
    public var authenticationRestrictions: [AuthenticationRestriction]

    public init(user: String = "", password: String? = nil, roles: [RoleName] = [], customData: BSONDocument? = nil, mechanisms: [String] = [],
                authenticationRestrictions: [AuthenticationRestriction] = []) {
        self.user = user
        self.password = password
        self.roles = roles
        self.customData = customData
        self.mechanisms = mechanisms
        self.authenticationRestrictions = authenticationRestrictions
    }

    /// A user's draft, for editing them; the password is nil (unchanged).
    public init(_ user: DatabaseUser) {
        self.init(user: user.user, password: nil, roles: user.roles, customData: user.customData, mechanisms: user.mechanisms,
                  authenticationRestrictions: user.authenticationRestrictions)
    }
}

/// A role to create, or a role as edited.
public struct RoleDraft: Hashable, Sendable {
    public var role: String
    public var privileges: [Privilege]
    /// The roles it inherits from.
    public var roles: [RoleName]
    public var authenticationRestrictions: [AuthenticationRestriction]

    public init(role: String = "", privileges: [Privilege] = [], roles: [RoleName] = [], authenticationRestrictions: [AuthenticationRestriction] = []) {
        self.role = role
        self.privileges = privileges
        self.roles = roles
        self.authenticationRestrictions = authenticationRestrictions
    }

    public init(_ role: DatabaseRole) {
        self.init(role: role.role, privileges: role.privileges, roles: role.roles, authenticationRestrictions: role.authenticationRestrictions)
    }
}

// MARK: Commands

extension CommandBuilder {
    /// `createUser` with the password (unless there's none, as for a `$external` user), the roles (always, even none),
    /// and the custom data, mechanisms and restrictions when there are any. Each role names its database.
    public static func createUser(_ draft: UserDraft) -> BSONDocument {
        var command: BSONDocument = ["createUser": .string(draft.user)]
        if let password = draft.password, !password.isEmpty { command.append("pwd", .string(password)) }
        if let customData = draft.customData, !customData.isEmpty { command.append("customData", .document(customData)) }
        command.append("roles", .array(draft.roles.map { .document($0.document) }))
        if !draft.authenticationRestrictions.isEmpty {
            command.append("authenticationRestrictions", .array(draft.authenticationRestrictions.map { .document($0.document) }))
        }
        if !draft.mechanisms.isEmpty { command.append("mechanisms", .array(draft.mechanisms.map(BSONValue.string))) }
        return command
    }

    /// `updateUser` with only what changed from `original` (a new password, roles, custom data, mechanisms,
    /// restrictions); nil when nothing did. Roles, mechanisms and restrictions are compared as sets, and a list that
    /// changed is sent whole. Custom data taken away is sent as `{}`, and empty mechanisms mean both SCRAM ones (a
    /// `$external` user's are never sent). A new password always comes with the mechanisms, since the server otherwise
    /// gives the user every mechanism it allows, bringing back one that was taken away. The command names the original
    /// user: a user can't be renamed.
    public static func updateUser(_ draft: UserDraft, original: DatabaseUser) -> BSONDocument? {
        var command: BSONDocument = ["updateUser": .string(original.user)]
        let password = draft.password.flatMap { $0.isEmpty ? nil : $0 }
        if let password { command.append("pwd", .string(password)) }
        let customData = draft.customData.flatMap { $0.isEmpty ? nil : $0 }
        if customData != original.customData.flatMap({ $0.isEmpty ? nil : $0 }) {
            command.append("customData", .document(customData ?? [:]))
        }
        if Set(draft.roles) != Set(original.roles) {
            command.append("roles", .array(draft.roles.map { .document($0.document) }))
        }
        if Set(draft.authenticationRestrictions) != Set(original.authenticationRestrictions) {
            command.append("authenticationRestrictions", .array(draft.authenticationRestrictions.map { .document($0.document) }))
        }
        // A $external user's mechanism ("external") isn't the user's to choose.
        let mechanisms = UserAdministration.effectiveMechanisms(draft.mechanisms)
        if original.db != "$external", password != nil || Set(mechanisms) != Set(original.mechanisms) {
            command.append("mechanisms", .array(mechanisms.map(BSONValue.string)))
        }
        return command.count > 1 ? command : nil
    }

    /// `createRole` with its privileges and roles (both always, even when empty), and its restrictions when there are
    /// any.
    public static func createRole(_ draft: RoleDraft) -> BSONDocument {
        var command: BSONDocument = [
            "createRole": .string(draft.role),
            "privileges": .array(draft.privileges.map { .document($0.document) }),
            "roles": .array(draft.roles.map { .document($0.document) }),
        ]
        if !draft.authenticationRestrictions.isEmpty {
            command.append("authenticationRestrictions", .array(draft.authenticationRestrictions.map { .document($0.document) }))
        }
        return command
    }

    /// `updateRole` with only what changed from `original`; nil when nothing did. Each part that changed is sent
    /// whole, as the server replaces it whole. Privileges compare as the server keeps them (actions as sets, merged
    /// by resource), roles and restrictions as sets.
    public static func updateRole(_ draft: RoleDraft, original: DatabaseRole) -> BSONDocument? {
        var command: BSONDocument = ["updateRole": .string(original.role)]
        if UserAdministration.privilegeSets(draft.privileges) != UserAdministration.privilegeSets(original.privileges) {
            command.append("privileges", .array(draft.privileges.map { .document($0.document) }))
        }
        if Set(draft.roles) != Set(original.roles) {
            command.append("roles", .array(draft.roles.map { .document($0.document) }))
        }
        if Set(draft.authenticationRestrictions) != Set(original.authenticationRestrictions) {
            command.append("authenticationRestrictions", .array(draft.authenticationRestrictions.map { .document($0.document) }))
        }
        return command.count > 1 ? command : nil
    }

    /// `dropUser`.
    public static func dropUser(_ user: String) -> BSONDocument {
        ["dropUser": .string(user)]
    }

    /// `grantRolesToUser`, each role naming its database.
    public static func grantRolesToUser(_ user: String, roles: [RoleName]) -> BSONDocument {
        ["grantRolesToUser": .string(user), "roles": .array(roles.map { .document($0.document) })]
    }

    /// `revokeRolesFromUser`, each role naming its database.
    public static func revokeRolesFromUser(_ user: String, roles: [RoleName]) -> BSONDocument {
        ["revokeRolesFromUser": .string(user), "roles": .array(roles.map { .document($0.document) })]
    }

    /// `dropRole`.
    public static func dropRole(_ role: String) -> BSONDocument {
        ["dropRole": .string(role)]
    }

    /// A user or role command as a shell statement, for Show Code:
    /// `db.getSiblingDB("shop").runCommand({ createUser: "ann", pwd: passwordPrompt(), roles: [ … ] })`, laid out over
    /// several lines when it's long. A password is never written out: it becomes `passwordPrompt()`.
    public static func shellCode(_ command: BSONDocument, database: String) -> String {
        let fields = command.map { element -> CodeLayout in
            let value: CodeLayout = element.key == "pwd" ? .text("passwordPrompt()") : ShellQueryCode.value(element.value)
            return ShellQueryCode.key(element.key) + ": " + value
        }
        let layout = "db.getSiblingDB(" + ShellQueryCode.quoted(database) + ").runCommand("
            + CodeLayout.bracketed("{", fields, "}", padded: true) + ")"
        return ShellQueryCode.renderer.render(layout, level: 0)
    }
}

// MARK: The session

extension MongoSession {
    /// The users defined in a database, by name, with their authentication restrictions (which take a second,
    /// exact-match `usersInfo`, since the server shows them only for users asked for by name).
    public func users(in database: String) async throws -> [DatabaseUser] {
        let listed = try UserAdministration.users(try await runCommand(["usersInfo": .int32(1)], on: database))
        return UserAdministration.sortedByName(try await detailedUsers(listed, on: database))
    }

    /// Every database's users (asking `admin` for all of them), by database and name.
    public func allUsers() async throws -> [DatabaseUser] {
        let listed = try UserAdministration.users(try await runCommand(["usersInfo": .document(["forAllDBs": .bool(true)])], on: "admin"))
        return UserAdministration.sortedByDatabaseAndName(try await detailedUsers(listed, on: "admin"))
    }

    /// The roles defined in a database, with their privileges and restrictions; with `includingBuiltin`, the built-in
    /// roles too. By name.
    public func roles(in database: String, includingBuiltin: Bool) async throws -> [DatabaseRole] {
        var command: BSONDocument = ["rolesInfo": .int32(1), "showPrivileges": .bool(true), "showAuthenticationRestrictions": .bool(true)]
        if includingBuiltin { command.append("showBuiltinRoles", .bool(true)) }
        return UserAdministration.sortedByName(try UserAdministration.roles(try await runCommand(command, on: database)))
    }

    /// The users who have a role directly: of the role's database, or of every database. By database and name.
    public func users(withRole role: RoleName, inAllDatabases: Bool) async throws -> [DatabaseUser] {
        let filter: BSONDocument = ["roles": .document(["$elemMatch": .document(role.document)])]
        let scope: BSONValue = inAllDatabases ? .document(["forAllDBs": .bool(true)]) : .int32(1)
        let database = inAllDatabases ? "admin" : role.db
        let listed = try UserAdministration.users(try await runCommand(["usersInfo": scope, "filter": .document(filter)], on: database))
        return UserAdministration.sortedByDatabaseAndName(try await detailedUsers(listed, on: database))
    }

    /// Creates a user in `database`, after checking the draft (`UserDraft.problems`).
    public func createUser(_ draft: UserDraft, in database: String) async throws {
        try refuseUserAdministrationIfReadOnly()
        try UserAdministration.refuse(draft.problems(in: database))
        _ = try await runUserAdministration(CommandBuilder.createUser(draft), on: database, password: draft.password)
    }

    /// Changes what differs between `draft` and `original` (nothing, when nothing does), after checking the draft
    /// (`UserDraft.problems`): adding a mechanism needs a new password.
    public func updateUser(_ draft: UserDraft, original: DatabaseUser) async throws {
        try refuseUserAdministrationIfReadOnly()
        try UserAdministration.refuse(draft.problems(in: original.db, updating: original))
        guard let command = CommandBuilder.updateUser(draft, original: original) else { return }
        _ = try await runUserAdministration(command, on: original.db, password: draft.password)
    }

    public func dropUser(_ user: String, in database: String) async throws {
        try refuseUserAdministrationIfReadOnly()
        _ = try await runUserAdministration(CommandBuilder.dropUser(user), on: database, password: nil)
    }

    /// Grants roles to a user; granting none does nothing.
    public func grantRoles(_ roles: [RoleName], toUser user: String, in database: String) async throws {
        try refuseUserAdministrationIfReadOnly()
        guard !roles.isEmpty else { return }
        _ = try await runUserAdministration(CommandBuilder.grantRolesToUser(user, roles: roles), on: database, password: nil)
    }

    /// Revokes roles from a user; revoking none does nothing.
    public func revokeRoles(_ roles: [RoleName], fromUser user: String, in database: String) async throws {
        try refuseUserAdministrationIfReadOnly()
        guard !roles.isEmpty else { return }
        _ = try await runUserAdministration(CommandBuilder.revokeRolesFromUser(user, roles: roles), on: database, password: nil)
    }

    /// Creates a role in `database`, after checking the draft (`RoleDraft.problems`).
    public func createRole(_ draft: RoleDraft, in database: String) async throws {
        try refuseUserAdministrationIfReadOnly()
        try UserAdministration.refuse(draft.problems(in: database))
        _ = try await runUserAdministration(CommandBuilder.createRole(draft), on: database, password: nil)
    }

    /// Changes what differs between `draft` and `original` (nothing, when nothing does), after checking the draft.
    public func updateRole(_ draft: RoleDraft, original: DatabaseRole) async throws {
        try refuseUserAdministrationIfReadOnly()
        try UserAdministration.refuse(draft.problems(in: original.db, updating: original))
        guard let command = CommandBuilder.updateRole(draft, original: original) else { return }
        _ = try await runUserAdministration(command, on: original.db, password: nil)
    }

    public func dropRole(_ role: String, in database: String) async throws {
        try refuseUserAdministrationIfReadOnly()
        _ = try await runUserAdministration(CommandBuilder.dropRole(role), on: database, password: nil)
    }
}

// MARK: Catalogs

/// Every privilege action MongoDB has, in the groups its documentation uses.
public enum PrivilegeActions {
    public enum Scope: Hashable, Sendable {
        /// Granted on databases and collections.
        case collection
        /// Granted on the cluster.
        case cluster
        /// Either.
        case both
    }

    public struct Action: Hashable, Sendable, Identifiable {
        public var name: String
        /// What it allows, in a sentence.
        public var summary: String
        public var scope: Scope

        public init(name: String, summary: String, scope: Scope) {
            self.name = name
            self.summary = summary
            self.scope = scope
        }

        public var id: String { name }
    }

    public struct Group: Hashable, Sendable, Identifiable {
        /// "Query and Write Actions", "Database Management Actions"…
        public var name: String
        public var actions: [Action]

        public init(name: String, actions: [Action]) {
            self.name = name
            self.actions = actions
        }

        public var id: String { name }
    }

    /// The 119 actions MongoDB 8.0's documentation describes, in its eleven groups and order.
    public static var groups: [Group] {
        catalog
    }

    public static func action(named name: String) -> Action? {
        groups.lazy.flatMap(\.actions).first { $0.name == name }
    }
}

/// MongoDB's built-in roles, with what each allows.
public enum BuiltinRoles {
    public struct Role: Hashable, Sendable, Identifiable {
        public var name: String
        public var summary: String
        /// "Database User Roles", "Database Administration Roles", "Cluster Administration Roles", "Backup and
        /// Restoration Roles", "All-Database Roles", "Superuser Roles".
        public var group: String
        /// Defined only in `admin`.
        public var isAdminOnly: Bool

        public init(name: String, summary: String, group: String, isAdminOnly: Bool) {
            self.name = name
            self.summary = summary
            self.group = group
            self.isAdminOnly = isAdminOnly
        }

        public var id: String { name }
    }

    /// Every built-in role of MongoDB 8.0 people may be given, in the documentation's groups and order: the internal
    /// `__system` and `__queryableBackup` aren't listed.
    public static var all: [Role] {
        catalog
    }

    public static func named(_ name: String) -> Role? {
        all.first { $0.name == name }
    }
}
