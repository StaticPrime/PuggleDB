import Foundation

/// A role defined with `createRole`.
struct StoredRole: Sendable {
    let role: String
    let database: String
    /// `{ resource, actions }` documents, one per resource, actions sorted.
    var privileges: [BSONDocument]
    var roles: [RoleName]
    /// As `createRole` or `updateRole` gave them.
    var authenticationRestrictions: [BSONDocument]
    /// When it was defined, for listing roles in that order as MongoDB does.
    let sequence: Int

    var name: RoleName { RoleName(role: role, db: database) }

    /// Privileges with the same resource made one, its actions every action any of them had (sorted when several
    /// gave some), in the order the resources first appear.
    static func merged(_ privileges: [BSONDocument]) -> [BSONDocument] {
        var resources: [BSONDocument] = []
        var actions: [BSONDocument: [String]] = [:]
        var sources: [BSONDocument: Int] = [:]
        for privilege in privileges {
            guard case .document(let resource)? = privilege["resource"] else { continue }
            if actions[resource] == nil { resources.append(resource) }
            sources[resource, default: 0] += 1
            for case .string(let action) in privilege["actions"]?.arrayValue ?? [] where actions[resource]?.contains(action) != true {
                actions[resource, default: []].append(action)
            }
        }
        return resources.map { resource in
            var list = actions[resource] ?? []
            if (sources[resource] ?? 0) > 1 { list.sort { BSONValue.compareUTF8($0, $1) == .orderedAscending } }
            return ["resource": .document(resource), "actions": .array(list.map(BSONValue.string))]
        }
    }
}

/// The user and role commands, with MongoDB 8.0's checks, replies and errors: an existing user or role, one that
/// doesn't exist, an empty or missing password, an unknown mechanism or privilege action, a malformed resource or
/// restriction, privileges or inherited roles outside a role's database (allowed only in `admin`), a role cycle,
/// built-in roles, which can't be changed, and empty lists. `createUser` and `updateUser` derive real SCRAM credentials
/// from `pwd`, so the user can sign in with it; dropping a user means it can't any more.
///
/// Roles aren't enforced (a signed-in user may do anything), and authentication restrictions are kept and shown but
/// don't limit where anyone signs in from. Dropping a role takes it away from the users and roles that had it;
/// `dropAllRolesFromDatabase` also takes away every grant of the database's built-in roles, as MongoDB does.
extension InMemoryMongoServer {
    // MARK: Users

    func createUser(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try Self.commandName(command, "createUser")
        guard !name.isEmpty else { throw .badValue("User document needs 'user' field to be non-empty") }
        guard users["\(database).\(name)"] == nil else { throw .location(51003, "User \"\(name)@\(database)\" already exists") }
        let password = try fields.string("pwd")
        if database == "$external" {
            if password != nil { throw .badValue("Cannot set the password for users defined on the '$external' database") }
        } else {
            guard let password else {
                throw .badValue("Must provide a 'pwd' field for all user documents, except those with '$external' as the user's source db")
            }
            try Self.checkPassword(password)
        }
        let customData = try fields.document("customData")
        guard let roleValues = try fields.array("roles") else { throw .missingField("createUser.roles") }
        let roles = try parseRoles(roleValues, database: database, prefix: nil)
        let restrictions = try Self.restrictions(command["authenticationRestrictions"], command: "createUser", checksAddresses: true)
        let mechanisms = try Self.mechanisms(command["mechanisms"]) ?? SampleUser.Mechanism.allCases
        users["\(database).\(name)"] = StoredUser(
            username: name, database: database, password: password, mechanisms: mechanisms, roles: roles,
            customData: customData, authenticationRestrictions: restrictions
        )
        return ["ok": .double(1)]
    }

    func updateUser(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try Self.commandName(command, "updateUser")
        guard var user = users["\(database).\(name)"] else {
            throw ServerError(code: 11, codeName: "UserNotFound", message: "User \(name)@\(database) not found")
        }
        let password = try fields.string("pwd")
        let customData = try fields.document("customData")
        let roleValues = try fields.array("roles")
        let restrictionsValue = command["authenticationRestrictions"].flatMap { $0 == .null ? nil : $0 }
        let mechanisms = try Self.mechanisms(command["mechanisms"])
        guard password != nil || customData != nil || roleValues != nil || restrictionsValue != nil || mechanisms != nil else {
            throw .badValue("Must specify at least one field to update in updateUser")
        }
        if let password {
            if database == "$external" { throw .badValue("Cannot set the password for users defined on the '$external' database") }
            try Self.checkPassword(password)
        }
        if let mechanisms, password == nil, !mechanisms.allSatisfy({ user.credentials[$0] != nil }) {
            throw .badValue("mechanisms field must be a subset of previously set mechanisms")
        }
        let roles = try roleValues.map { values throws(ServerError) in try parseRoles(values, database: database, prefix: nil) }
        let restrictions = try restrictionsValue.map { value throws(ServerError) in
            try Self.restrictions(value, command: "updateUser", checksAddresses: true)
        }
        if let password {
            // Without mechanisms, MongoDB gives a new password every mechanism it allows: both.
            user.setPassword(password, mechanisms: mechanisms ?? SampleUser.Mechanism.allCases)
        } else if let mechanisms {
            user.credentials = user.credentials.filter { mechanisms.contains($0.key) }
        }
        if let customData { user.customData = customData }
        if let roles { user.roles = roles }
        if let restrictions { user.authenticationRestrictions = restrictions }
        users["\(database).\(name)"] = user
        return ["ok": .double(1)]
    }

    func dropUser(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let name = try Self.commandName(command, "dropUser")
        guard users.removeValue(forKey: "\(database).\(name)") != nil else {
            throw ServerError(code: 11, codeName: "UserNotFound", message: "User '\(name)@\(database)' not found")
        }
        return ["ok": .double(1)]
    }

    func dropAllUsers(database: String) -> BSONDocument {
        let keys = users.filter { $0.value.database == database }.map(\.key)
        for key in keys { users[key] = nil }
        return ["n": .integer(keys.count), "ok": .double(1)]
    }

    /// `grantRolesToUser` or `revokeRolesFromUser`.
    func changeUserRoles(_ command: BSONDocument, database: String, granting: Bool) throws(ServerError) -> BSONDocument {
        let commandName = granting ? "grantRolesToUser" : "revokeRolesFromUser"
        let name = try Self.commandName(command, commandName)
        guard var user = users["\(database).\(name)"] else {
            throw ServerError(code: 11, codeName: "UserNotFound", message: "Could not find user \"\(name)\" for db \"\(database)\"")
        }
        guard let values = try CommandFields(command).array("roles") else { throw .missingField("\(commandName).roles") }
        guard !values.isEmpty else { throw .badValue("\(commandName) command requires a non-empty \"roles\" array") }
        let roles = try parseRoles(values, database: database, prefix: nil)
        if granting {
            for role in roles where !user.roles.contains(role) { user.roles.append(role) }
        } else {
            user.roles.removeAll { roles.contains($0) }
        }
        users["\(database).\(name)"] = user
        return ["ok": .double(1)]
    }

    // MARK: Roles

    func createRole(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try Self.commandName(command, "createRole")
        guard !name.isEmpty else { throw .badValue("Role name must be non-empty") }
        let role = RoleName(role: name, db: database)
        if isBuiltinRole(role) { throw .badValue("Cannot create roles with the same name as a built-in role") }
        guard roles[role.id] == nil else { throw .location(51002, "Role \"\(name)@\(database)\" already exists") }
        guard let privilegeValues = try fields.array("privileges") else { throw .missingField("createRole.privileges") }
        guard let roleValues = try fields.array("roles") else { throw .missingField("createRole.roles") }
        let privileges = try parsePrivileges(privilegeValues, database: database, command: "createRole")
        let inherited = try parseInheritedRoles(roleValues, for: role)
        let restrictions = try Self.restrictions(command["authenticationRestrictions"], command: "createRole", checksAddresses: false)
        let sequence = (roles.values.map(\.sequence).max() ?? 0) + 1
        roles[role.id] = StoredRole(role: name, database: database, privileges: privileges, roles: inherited,
                                    authenticationRestrictions: restrictions, sequence: sequence)
        return ["ok": .double(1)]
    }

    func updateRole(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let name = try Self.commandName(command, "updateRole")
        let role = RoleName(role: name, db: database)
        guard var stored = roles[role.id] else {
            if isBuiltinRole(role) { throw ServerError(code: 31, codeName: "RoleNotFound", message: "Role \(name)@\(database) not found") }
            throw ServerError(code: 31, codeName: "RoleNotFound", message: "Could not find role: \(name)@\(database)")
        }
        let privilegeValues = try fields.array("privileges")
        let roleValues = try fields.array("roles")
        let restrictionsValue = command["authenticationRestrictions"].flatMap { $0 == .null ? nil : $0 }
        guard privilegeValues != nil || roleValues != nil || restrictionsValue != nil else {
            throw .badValue("Must specify at least one field to update in updateRole")
        }
        if let privilegeValues { stored.privileges = try parsePrivileges(privilegeValues, database: database, command: "updateRole") }
        if let roleValues {
            let inherited = try parseInheritedRoles(roleValues, for: role)
            try checkCycle(granting: inherited, to: role)
            stored.roles = inherited
        }
        if let restrictionsValue {
            stored.authenticationRestrictions = try Self.restrictions(restrictionsValue, command: "updateRole", checksAddresses: false)
        }
        roles[role.id] = stored
        return ["ok": .double(1)]
    }

    func dropRole(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let name = try Self.commandName(command, "dropRole")
        let role = RoleName(role: name, db: database)
        if isBuiltinRole(role) { throw .badValue("\(name)@\(database) is a built-in role and cannot be modified") }
        guard roles.removeValue(forKey: role.id) != nil else {
            throw ServerError(code: 31, codeName: "RoleNotFound", message: "Could not find role: \(name)@\(database)")
        }
        revokeEverywhere { $0 == role }
        return ["ok": .double(1)]
    }

    func dropAllRoles(database: String) -> BSONDocument {
        let keys = roles.filter { $0.value.database == database }.map(\.key)
        for key in keys { roles[key] = nil }
        revokeEverywhere { $0.db == database }
        return ["n": .integer(keys.count), "ok": .double(1)]
    }

    /// `grantPrivilegesToRole` or `revokePrivilegesFromRole`.
    func changeRolePrivileges(_ command: BSONDocument, database: String, granting: Bool) throws(ServerError) -> BSONDocument {
        let commandName = granting ? "grantPrivilegesToRole" : "revokePrivilegesFromRole"
        var stored = try modifiableRole(command, commandName, database: database)
        guard let values = try CommandFields(command).array("privileges") else { throw .missingField("\(commandName).privileges") }
        guard !values.isEmpty else { throw .badValue("\(commandName) command requires a non-empty \"privileges\" array") }
        let changes = try parsePrivileges(values, database: database, command: commandName)
        if granting {
            stored.privileges = StoredRole.merged(stored.privileges + changes)
        } else {
            stored.privileges = stored.privileges.compactMap { privilege in
                let removed = changes.filter { $0["resource"] == privilege["resource"] }.flatMap { $0["actions"]?.arrayValue ?? [] }
                let kept = (privilege["actions"]?.arrayValue ?? []).filter { !removed.contains($0) }
                guard !kept.isEmpty else { return nil }
                return ["resource": privilege["resource"] ?? .document([:]), "actions": .array(kept)]
            }
        }
        roles[stored.name.id] = stored
        return ["ok": .double(1)]
    }

    /// `grantRolesToRole` or `revokeRolesFromRole`.
    func changeRoleRoles(_ command: BSONDocument, database: String, granting: Bool) throws(ServerError) -> BSONDocument {
        let commandName = granting ? "grantRolesToRole" : "revokeRolesFromRole"
        var stored = try modifiableRole(command, commandName, database: database)
        guard let values = try CommandFields(command).array("roles") else { throw .missingField("\(commandName).roles") }
        guard !values.isEmpty else { throw .badValue("\(commandName) command requires a non-empty \"roles\" array") }
        if granting {
            let granted = try parseInheritedRoles(values, for: stored.name)
            try checkCycle(granting: granted, to: stored.name)
            for role in granted where !stored.roles.contains(role) { stored.roles.append(role) }
        } else {
            // Revoking a role the role doesn't have, or one that doesn't exist, does nothing.
            let revoked = try Self.roleNames(values, database: database)
            stored.roles.removeAll { revoked.contains($0) }
        }
        roles[stored.name.id] = stored
        return ["ok": .double(1)]
    }

    // MARK: Checking

    /// The command's own value: the user's or role's name.
    private static func commandName(_ command: BSONDocument, _ name: String) throws(ServerError) -> String {
        guard case .string(let value)? = command[name] else {
            let type = command[name]?.type.queryAlias ?? "missing"
            throw .typeMismatch("BSON field '\(name).\(name)' is the wrong type '\(type)', expected type 'string'")
        }
        return value
    }

    private static func checkPassword(_ password: String) throws(ServerError) {
        // MongoDB's SASLprep fails on an empty password, with this message.
        if password.isEmpty { throw .location(50687, "Error preflighting UTF-8 conversion: U_STRING_NOT_TERMINATED_WARNING") }
    }

    private static func mechanisms(_ value: BSONValue?) throws(ServerError) -> [SampleUser.Mechanism]? {
        guard let value, value != .null else { return nil }
        guard case .array(let entries) = value else {
            throw .typeMismatch("BSON field 'mechanisms' is the wrong type '\(value.type.queryAlias)', expected type 'array'")
        }
        guard !entries.isEmpty else { throw .badValue("mechanisms field must not be empty") }
        var mechanisms: [SampleUser.Mechanism] = []
        for entry in entries {
            guard case .string(let name) = entry, let mechanism = SampleUser.Mechanism(rawValue: name) else {
                throw .badValue("Unknown auth mechanism '\(entry.stringValue ?? ServerText.value(entry))'")
            }
            if !mechanisms.contains(mechanism) { mechanisms.append(mechanism) }
        }
        return mechanisms
    }

    /// Role names as commands take them: a bare name (a role of `database`) or `{ role, db }`.
    private static func roleNames(_ values: [BSONValue], database: String) throws(ServerError) -> [RoleName] {
        var names: [RoleName] = []
        for value in values {
            switch value {
            case .string(let role):
                names.append(RoleName(role: role, db: database))
            case .document(let document):
                guard case .string(let role)? = document["role"] else { throw .badValue("RoleName must contain a field named: role") }
                guard case .string(let db)? = document["db"] else { throw .badValue("RoleName must contain a field named: db") }
                names.append(RoleName(role: role, db: db))
            default:
                throw .badValue("Role name must be either a document or string")
            }
        }
        return names
    }

    /// Roles to give, which must exist; duplicates count once.
    private func parseRoles(_ values: [BSONValue], database: String, prefix: String?) throws(ServerError) -> [RoleName] {
        var roles: [RoleName] = []
        for role in try Self.roleNames(values, database: database) {
            guard roleExists(role) else {
                throw ServerError(code: 31, codeName: "RoleNotFound", message: (prefix ?? "") + "Could not find role: \(role.role)@\(role.db)")
            }
            if !roles.contains(role) { roles.append(role) }
        }
        return roles
    }

    /// Roles for `role` to inherit: of its own database unless it's in `admin`, existing, and not itself.
    private func parseInheritedRoles(_ values: [BSONValue], for role: RoleName) throws(ServerError) -> [RoleName] {
        let names = try Self.roleNames(values, database: role.db)
        if role.db != "admin", names.contains(where: { $0.db != role.db }) {
            throw .invalidRoleModification("Roles on the '\(role.db)' database cannot be granted roles from other databases")
        }
        if names.contains(role) { throw .invalidRoleModification("Cannot grant role \(role.role)@\(role.db) to itself.") }
        return try parseRoles(values, database: role.db, prefix: "Cannot grant roles to '\(role.role)@\(role.db)': ")
    }

    /// Refuses roles that already inherit `role`, which would make it inherit itself.
    private func checkCycle(granting granted: [RoleName], to role: RoleName) throws(ServerError) {
        if granted.contains(role) || inheritedRoles(of: granted, including: true).contains(role) {
            throw .invalidRoleModification("Granting roles to \(role.role)@\(role.db) would introduce a cycle in the role graph")
        }
    }

    /// The role a grant or revoke command changes: one defined in the database, not a built-in one.
    private func modifiableRole(_ command: BSONDocument, _ commandName: String, database: String) throws(ServerError) -> StoredRole {
        let name = try Self.commandName(command, commandName)
        let role = RoleName(role: name, db: database)
        if isBuiltinRole(role) { throw .badValue("\(name)@\(database) is a built-in role and cannot be modified") }
        guard let stored = roles[role.id] else { throw ServerError(code: 31, codeName: "RoleNotFound", message: "Role \(name)@\(database) not found") }
        return stored
    }

    /// Privileges as MongoDB checks them: documents with a resource it knows and known actions; outside `admin`, only
    /// on the role's own database.
    private func parsePrivileges(_ values: [BSONValue], database: String, command: String) throws(ServerError) -> [BSONDocument] {
        var privileges: [BSONDocument] = []
        for (index, value) in values.enumerated() {
            guard case .document(let privilege) = value else {
                throw .typeMismatch("BSON field '\(command).privileges.\(index)' is the wrong type '\(value.type.queryAlias)', expected type 'object'")
            }
            guard case .document(let resource)? = privilege["resource"] else { throw .missingField("\(command).privileges.resource") }
            try Self.checkResource(resource)
            guard let actionValues = privilege["actions"]?.arrayValue else { throw .missingField("\(command).privileges.actions") }
            var actions: [String] = []
            for (position, action) in actionValues.enumerated() {
                guard case .string(let name) = action else {
                    throw .typeMismatch("BSON field '\(command).privileges.actions.\(position)' is the wrong type '\(action.type.queryAlias)', expected type 'string'")
                }
                guard PrivilegeActions.knownNames.contains(name) else { throw .badValue("Unknown action type in privilege set: '\(name)'") }
                if !actions.contains(name) { actions.append(name) }
            }
            guard !actions.isEmpty else { throw .badValue("'actions' field of privilege resource must not be empty") }
            // Outside admin, only the role's own database's collections (not even its time series buckets).
            if database != "admin", resource["db"]?.stringValue != database || resource["collection"] == nil {
                throw .invalidRoleModification("Roles on the '\(database)' database cannot be granted privileges that target other databases or the cluster")
            }
            actions.sort { BSONValue.compareUTF8($0, $1) == .orderedAscending }
            privileges.append(["resource": .document(resource), "actions": .array(actions.map(BSONValue.string))])
        }
        return StoredRole.merged(privileges)
    }

    private static func checkResource(_ resource: BSONDocument) throws(ServerError) {
        if let cluster = resource["cluster"] {
            guard cluster == .bool(true) else { throw .badValue("resource: {cluster: \(ServerText.value(cluster))} must be true") }
            return
        }
        if let any = resource["anyResource"] {
            guard any == .bool(true) else { throw .badValue("resource: {anyResource: \(ServerText.value(any))} must be true") }
            return
        }
        if resource["collection"] != nil || resource["system_buckets"] != nil {
            guard resource["db"] != nil else {
                if resource["system_buckets"] != nil { return }
                throw .badValue("resource {collection: '...'} must include 'db' field as well")
            }
            return
        }
        throw .badValue("resource pattern must contain 'collection' or 'systemBuckets' specifier")
    }

    /// `authenticationRestrictions` as given: `{ clientSource, serverAddress }` documents of address lists. A user's
    /// must name at least one address each, and every address must be an address or CIDR range; MongoDB checks
    /// neither for a role's.
    private static func restrictions(_ value: BSONValue?, command: String, checksAddresses: Bool) throws(ServerError) -> [BSONDocument] {
        guard let value, value != .null else { return [] }
        guard case .array(let entries) = value else {
            throw .typeMismatch("BSON field '\(command).authenticationRestrictions' is the wrong type '\(value.type.queryAlias)', expected type 'array'")
        }
        var restrictions: [BSONDocument] = []
        for entry in entries {
            guard case .document(let restriction) = entry else {
                throw .typeMismatch("BSON field '\(command).authenticationRestrictions' is the wrong type '\(entry.type.queryAlias)', expected type 'object'")
            }
            for field in restriction {
                guard field.key == "clientSource" || field.key == "serverAddress" else {
                    throw ServerError(code: 40415, codeName: "IDLUnknownField",
                                      message: "BSON field '\(command).authenticationRestrictions.\(field.key)' is an unknown field.")
                }
                guard case .array(let addresses) = field.value, addresses.allSatisfy({ $0.stringValue != nil }) else {
                    throw .typeMismatch("BSON field '\(command).authenticationRestrictions.\(field.key)' is the wrong type '\(field.value.type.queryAlias)', expected type 'array'")
                }
                if checksAddresses, addresses.contains(where: { !UserAdministration.isAddressOrRange($0.stringValue ?? "") }) {
                    throw .badValue("Invalid IP address in CIDR string")
                }
            }
            if checksAddresses, restriction.isEmpty {
                throw ServerError(code: 162, codeName: "CollectionIsEmpty", message: "At least one of 'clientSource' or 'serverAddress' must be set")
            }
            restrictions.append(restriction)
        }
        return restrictions
    }

    /// Takes the roles `revoked` picks away from every user and role.
    private func revokeEverywhere(_ revoked: (RoleName) -> Bool) {
        for key in users.keys { users[key]?.roles.removeAll(where: revoked) }
        for key in roles.keys { roles[key]?.roles.removeAll(where: revoked) }
    }
}

extension ServerError {
    /// A required field the command lacks, as MongoDB's command parser says so.
    static func missingField(_ path: String) -> ServerError {
        ServerError(code: 40414, codeName: "IDLFailedToParse", message: "BSON field '\(path)' is missing but a required field")
    }

    static func invalidRoleModification(_ message: String) -> ServerError {
        ServerError(code: 49, codeName: "InvalidRoleModification", message: message)
    }
}
