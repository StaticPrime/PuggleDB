import Foundation

// MARK: Checking drafts

extension UserDraft {
    /// What would make the server refuse the draft, in sentences, before anything is sent: no name, a missing or empty
    /// password, a mechanism other than SCRAM-SHA-1 and SCRAM-SHA-256, an authentication restriction that isn't an
    /// address or CIDR range, a password for a `$external` user; when `original` is given, a new name (users can't be
    /// renamed) and a mechanism added without a new password, which the server needs to derive the new credentials.
    public func problems(in database: String, updating original: DatabaseUser? = nil) -> [String] {
        var problems: [String] = []
        let password = password ?? ""
        let isExternal = database == "$external"
        if user.isEmpty { problems.append("Enter a user name.") }
        if isExternal, !password.isEmpty {
            problems.append("Users of $external sign in with a certificate or LDAP, so they can’t have a password here.")
        } else if !isExternal, original == nil, password.isEmpty {
            problems.append("Enter a password.")
        }
        if let original {
            if user != original.user {
                problems.append("A user can’t be renamed. Create a user named “\(user)” and drop “\(original.user)” instead.")
            }
            let added = UserAdministration.effectiveMechanisms(mechanisms).filter { !original.mechanisms.contains($0) }
            if !isExternal, !added.isEmpty, password.isEmpty {
                let names = added.joined(separator: " and ")
                problems.append("Adding \(names) needs a new password: the server keeps only what each mechanism derives from the password, so it can’t add one without it.")
            }
        }
        for mechanism in mechanisms where !isExternal && !UserAdministration.mechanisms.contains(mechanism) {
            problems.append("“\(mechanism)” isn’t a mechanism users can have: choose SCRAM-SHA-256, SCRAM-SHA-1 or both.")
        }
        problems += UserAdministration.restrictionProblems(authenticationRestrictions)
        return problems
    }
}

extension UserDraft: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        let password = password == nil ? "none" : ConnectionString.redactionMark
        return "UserDraft(user: \(user), password: \(password), roles: \(roles.map(\.id)), mechanisms: \(mechanisms))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

extension RoleDraft {
    /// What would make the server refuse the draft, in sentences, before anything is sent: no name, a built-in role's
    /// name, a privilege without actions or with an action MongoDB doesn't know, privileges on other databases or the
    /// cluster or roles of other databases for a role outside `admin`, the role inheriting itself, and an
    /// authentication restriction that isn't an address or CIDR range; when `original` is given, a new name (roles
    /// can't be renamed) and a built-in role (which can't be changed).
    public func problems(in database: String, updating original: DatabaseRole? = nil) -> [String] {
        var problems: [String] = []
        if role.isEmpty {
            problems.append("Enter a role name.")
        } else if original == nil, UserAdministration.builtinRoleNames(in: database).contains(role) {
            problems.append("“\(role)” is the name of a built-in role. Choose another name.")
        }
        if let original {
            if original.isBuiltin { problems.append("Built-in roles can’t be changed.") }
            if role != original.role {
                problems.append("A role can’t be renamed. Create a role named “\(role)” and drop “\(original.role)” instead.")
            }
        }
        for privilege in privileges {
            if privilege.actions.isEmpty {
                problems.append("Choose at least one action for \(privilege.resource.description).")
            }
            for action in privilege.actions where !PrivilegeActions.knownNames.contains(action) {
                problems.append("“\(action)” isn’t a privilege action MongoDB knows.")
            }
        }
        if database != "admin" {
            // Only the database's own collections: not the cluster, not every database, not even its time series buckets.
            let elsewhere = privileges.contains { privilege in
                if case .collection(let target, _) = privilege.resource { return target != database }
                return true
            }
            if elsewhere {
                problems.append("A role in \(database) can have privileges only on \(database)’s collections. Create the role in admin to give it privileges on other databases or the cluster.")
            }
            let foreign = roles.filter { $0.db != database }
            if !foreign.isEmpty {
                problems.append("A role in \(database) can inherit only roles of \(database), not \(foreign.map { "\($0.role) of \($0.db)" }.joined(separator: ", ")). Create the role in admin to inherit roles of other databases.")
            }
        }
        if !role.isEmpty, roles.contains(RoleName(role: role, db: database)) {
            problems.append("A role can’t inherit itself.")
        }
        problems += UserAdministration.restrictionProblems(authenticationRestrictions)
        return problems
    }
}

// MARK: Helpers

/// What the user and role session methods share: reading replies, sorting, comparing, checking and sending.
enum UserAdministration {
    /// The mechanisms a user can have credentials for.
    static let mechanisms = ["SCRAM-SHA-1", "SCRAM-SHA-256"]

    /// A draft's mechanisms as an update means them: empty means both.
    static func effectiveMechanisms(_ mechanisms: [String]) -> [String] {
        mechanisms.isEmpty ? Self.mechanisms : mechanisms
    }

    /// How many users one exact-match `usersInfo` asks for.
    static let detailBatchSize = 100

    static func users(_ reply: BSONDocument) throws -> [DatabaseUser] {
        guard let entries = reply["users"]?.arrayValue else { throw DatabaseError.invalidReply(InvalidReplyError(field: "users")) }
        return try entries.map { entry in
            guard let document = entry.documentValue, let user = DatabaseUser(document: document) else {
                throw DatabaseError.invalidReply(InvalidReplyError(field: "users.user"))
            }
            return user
        }
    }

    static func roles(_ reply: BSONDocument) throws -> [DatabaseRole] {
        guard let entries = reply["roles"]?.arrayValue else { throw DatabaseError.invalidReply(InvalidReplyError(field: "roles")) }
        return try entries.map { entry in
            guard let document = entry.documentValue, let role = DatabaseRole(document: document) else {
                throw DatabaseError.invalidReply(InvalidReplyError(field: "roles.role"))
            }
            return role
        }
    }

    /// The way people read names: without regard to case, numbers by value, then by bytes so the order is total.
    static func nameOrder(_ lhs: String, _ rhs: String) -> Bool {
        switch lhs.compare(rhs, options: [.caseInsensitive, .numeric]) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
    }

    static func sortedByName(_ users: [DatabaseUser]) -> [DatabaseUser] {
        users.sorted { $0.user == $1.user ? nameOrder($0.db, $1.db) : nameOrder($0.user, $1.user) }
    }

    static func sortedByDatabaseAndName(_ users: [DatabaseUser]) -> [DatabaseUser] {
        users.sorted { $0.db == $1.db ? nameOrder($0.user, $1.user) : nameOrder($0.db, $1.db) }
    }

    static func sortedByName(_ roles: [DatabaseRole]) -> [DatabaseRole] {
        roles.sorted { $0.role == $1.role ? nameOrder($0.db, $1.db) : nameOrder($0.role, $1.role) }
    }

    /// Privileges as the server keeps them: by resource, each with its set of actions.
    static func privilegeSets(_ privileges: [Privilege]) -> [PrivilegeResource: Set<String>] {
        var sets: [PrivilegeResource: Set<String>] = [:]
        for privilege in privileges { sets[privilege.resource, default: []].formUnion(privilege.actions) }
        return sets
    }

    /// The built-in roles a database has: those of every database, and in `admin` the ones across all of them (with
    /// the internal ones, whose names can't be taken either).
    static func builtinRoleNames(in database: String) -> Set<String> {
        guard database != "$external" else { return [] }
        let roles = BuiltinRoles.all.filter { database == "admin" || !$0.isAdminOnly }.map(\.name)
        return Set(roles + (database == "admin" ? ["__system", "__queryableBackup"] : []))
    }

    static func restrictionProblems(_ restrictions: [AuthenticationRestriction]) -> [String] {
        var problems: [String] = []
        for restriction in restrictions {
            if restriction.clientSource.isEmpty, restriction.serverAddress.isEmpty {
                problems.append("An authentication restriction needs a client source or a server address.")
            }
            for address in restriction.clientSource + restriction.serverAddress where !isAddressOrRange(address) {
                problems.append("“\(address)” isn’t an IP address or a CIDR range such as 192.0.2.0/24.")
            }
        }
        return problems
    }

    /// An IPv4 or IPv6 address, optionally followed by `/` and a prefix length it allows: what `clientSource` and
    /// `serverAddress` take.
    static func isAddressOrRange(_ text: String) -> Bool {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let address = parts.first, !address.isEmpty, !address.contains("%") else { return false }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        let bits: Int
        if inet_pton(AF_INET, address, &ipv4) == 1 {
            bits = 32
        } else if inet_pton(AF_INET6, address, &ipv6) == 1 {
            bits = 128
        } else {
            return false
        }
        guard parts.count == 2 else { return true }
        let prefix = parts[1]
        let digits = prefix.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
        guard !prefix.isEmpty, prefix.utf8.count <= 3, digits, let length = Int(prefix) else { return false }
        return length <= bits
    }

    /// Throws the problems as one refusal, before anything is sent.
    static func refuse(_ problems: [String]) throws {
        guard !problems.isEmpty else { return }
        throw DatabaseError.invalidWrite(message: problems.joined(separator: " "))
    }

    /// `error` with every mention of `password` replaced by `****`, so no refusal quotes it (servers redact it in
    /// their own messages, but the app never relies on that).
    static func scrubbing(_ error: any Error, password: String?) -> any Error {
        guard let password, !password.isEmpty, case .server(let refusal)? = error as? DatabaseError else { return error }
        var message = refusal.message
        for quoted in ["\"\(password)\"", "'\(password)'"] {
            message = message.replacingOccurrences(of: quoted, with: "\"\(ConnectionString.redactionMark)\"")
        }
        // A short password could be part of any word; a longer one is taken out wherever it appears.
        if password.count >= 4 { message = message.replacingOccurrences(of: password, with: ConnectionString.redactionMark) }
        return DatabaseError.server(ServerError(code: refusal.code, codeName: refusal.codeName, message: message, errorLabels: refusal.errorLabels))
    }
}

extension MongoSession {
    /// Users as an exact-match `usersInfo` describes them, with their authentication restrictions: the server shows
    /// those only for users asked for by name. Users dropped meanwhile are left out.
    func detailedUsers(_ listed: [DatabaseUser], on database: String) async throws -> [DatabaseUser] {
        guard !listed.isEmpty else { return [] }
        var details: [String: DatabaseUser] = [:]
        var start = 0
        while start < listed.count {
            let batch = listed[start..<min(start + UserAdministration.detailBatchSize, listed.count)]
            let names = batch.map { BSONValue.document(["user": .string($0.user), "db": .string($0.db)]) }
            let reply = try await runCommand(["usersInfo": .array(names), "showAuthenticationRestrictions": .bool(true)], on: database)
            for user in try UserAdministration.users(reply) { details[user.id] = user }
            start += UserAdministration.detailBatchSize
        }
        return listed.compactMap { details[$0.id] }
    }

    /// Refuses before anything is checked or sent when the connection is read-only, as every write does.
    func refuseUserAdministrationIfReadOnly() throws {
        if profile.isReadOnly { throw DatabaseError.readOnly }
    }

    /// Runs a user or role command; a refusal never quotes the password the command carried.
    func runUserAdministration(_ command: BSONDocument, on database: String, password: String?) async throws -> BSONDocument {
        do {
            return try await runCommand(command, on: database)
        } catch {
            throw UserAdministration.scrubbing(error, password: password)
        }
    }
}
