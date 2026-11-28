import Foundation

/// `usersInfo` and `rolesInfo`, shaped as MongoDB 8.0 shapes them: plain entries for every user or role of a database
/// (or, with `forAllDBs`, every user), and for users and roles asked for by name, with `showPrivileges` and
/// `showAuthenticationRestrictions`, the roles they inherit through the role graph, the privileges those give and
/// their restrictions. `showBuiltinRoles` adds MongoDB's built-in roles, with the privileges `BuiltinRolePrivileges`
/// gives them. Credentials are never shown, `showCredentials` or not.
extension InMemoryMongoServer {
    func usersInfo(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let filter = try fields.document("filter").map { filter throws(ServerError) in try QueryMatcher(filter) }
        let showsRestrictions = try fields.bool("showAuthenticationRestrictions") ?? false
        let showsDetails = try fields.bool("showPrivileges") ?? false || showsRestrictions
        let showsCustomData = try fields.bool("showCustomData") ?? true
        let wanted = try requestedNames(command["usersInfo"], kind: "user", database: database)
        var listed: [StoredUser] = []
        switch wanted {
        case .all(let allDatabases):
            if showsDetails { throw ServerError(code: 20, codeName: "IllegalOperation", message: "Privilege or restriction details require exact-match usersInfo queries") }
            listed = users.values.filter { allDatabases || $0.database == database }
                .sorted { ($0.username, $0.database) < ($1.username, $1.database) }
        case .named(let names):
            listed = names.compactMap { users["\($0.database).\($0.name)"] }
        }
        var entries: [BSONValue] = []
        for user in listed {
            let entry = userEntry(user, details: showsDetails, restrictions: showsRestrictions, customData: showsCustomData)
            if let filter, !filter.matches(entry) { continue }
            entries.append(.document(entry))
        }
        return ["users": .array(entries), "ok": .double(1)]
    }

    func rolesInfo(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let showsBuiltin = try fields.bool("showBuiltinRoles") ?? false
        let showsRestrictions = try fields.bool("showAuthenticationRestrictions") ?? false
        let showsPrivileges: Bool
        if case .string("asUserFragment")? = command["showPrivileges"] {
            if case .named = try requestedNames(command["rolesInfo"], kind: "role", database: database) {
                throw .unsupported("showPrivileges: \"asUserFragment\"")
            }
            throw ServerError(code: 20, codeName: "IllegalOperation", message: "Cannot get user fragment for all roles in a database")
        } else {
            showsPrivileges = try fields.bool("showPrivileges") ?? false
        }
        let show = RoleDetails(privileges: showsPrivileges, restrictions: showsRestrictions)
        var entries: [BSONValue] = []
        switch try requestedNames(command["rolesInfo"], kind: "role", database: database) {
        case .all:
            if showsBuiltin {
                entries += BuiltinRolePrivileges.names(in: database).map { .document(roleEntry(RoleName(role: $0, db: database), show: show, named: false)) }
            }
            entries += roles.values.filter { $0.database == database }.sorted { $0.sequence < $1.sequence }
                .map { .document(roleEntry($0.name, show: show, named: false)) }
        case .named(let names):
            for name in names {
                let role = RoleName(role: name.name, db: name.database)
                guard roleExists(role) else { continue }
                entries.append(.document(roleEntry(role, show: show, named: true)))
            }
        }
        return ["roles": .array(entries), "ok": .double(1)]
    }

    private enum RequestedNames {
        case all(allDatabases: Bool)
        case named([(database: String, name: String)])
    }

    /// `1`, `{ forAllDBs: true }` (users only), a name, `{ user|role: …, db: … }`, or an array of names and such
    /// documents.
    private func requestedNames(_ value: BSONValue?, kind: String, database: String) throws(ServerError) -> RequestedNames {
        let typeName = kind == "user" ? "UserName" : "RoleName"
        guard let value else { throw .badValue("\(typeName) must be either a string or an object") }
        if value.isNumber, NumericValue(value)?.doubleValue == 1 { return .all(allDatabases: false) }
        if kind == "user", case .document(let document) = value, document["forAllDBs"]?.isTruthyQueryFlag == true {
            return .all(allDatabases: true)
        }
        var names: [(database: String, name: String)] = []
        func add(_ element: BSONValue) throws(ServerError) {
            switch element {
            case .string(let name):
                names.append((database, name))
            case .document(let document):
                guard case .string(let name)? = document[kind] else { throw .badValue("\(typeName) must contain a field named: \(kind)") }
                guard case .string(let db)? = document["db"] else { throw .badValue("\(typeName) must contain a field named: db") }
                names.append((db, name))
            default:
                throw .badValue("\(typeName) must be either a string or an object")
            }
        }
        if case .array(let elements) = value {
            for element in elements { try add(element) }
        } else {
            try add(value)
        }
        return .named(names)
    }

    // MARK: Entries

    private func userEntry(_ user: StoredUser, details: Bool, restrictions: Bool, customData: Bool) -> BSONDocument {
        let mechanisms: [BSONValue] = user.database == "$external" ? [.string("external")] : user.mechanisms.map { .string($0.rawValue) }
        var entry: BSONDocument = [
            "_id": .string("\(user.database).\(user.username)"),
            "userId": .binary(BSONBinary(uuid: user.userID)),
            "user": .string(user.username),
            "db": .string(user.database),
        ]
        let roleValues = BSONValue.array(user.roles.map { .document($0.document) })
        guard details else {
            if customData, let data = user.customData { entry.append("customData", .document(data)) }
            entry.append("roles", roleValues)
            entry.append("mechanisms", .array(mechanisms))
            return entry
        }
        entry.append("mechanisms", .array(mechanisms))
        if restrictions { entry.append("authenticationRestrictions", .array(user.authenticationRestrictions.map(BSONValue.document))) }
        if customData, let data = user.customData { entry.append("customData", .document(data)) }
        entry.append("roles", roleValues)
        let inherited = inheritedRoles(of: user.roles, including: true)
        entry.append("inheritedRoles", .array(inherited.map { .document($0.document) }))
        entry.append("inheritedPrivileges", .array(mergedPrivileges(of: inherited).map(BSONValue.document)))
        entry.append("inheritedAuthenticationRestrictions", .array(restrictionSets(of: inherited)))
        return entry
    }

    private struct RoleDetails {
        var privileges: Bool
        var restrictions: Bool
    }

    /// A role's entry, its fields in MongoDB's order, which differs between built-in and defined roles and between
    /// `rolesInfo: 1` and roles asked for by name.
    private func roleEntry(_ name: RoleName, show: RoleDetails, named: Bool) -> BSONDocument {
        let stored = roles[name.id]
        let own = BSONValue.array(privileges(of: name).map(BSONValue.document))
        let inheritedRoles = inheritedRoles(of: stored?.roles ?? [], including: true)
        let inherited = BSONValue.array(inheritedRoles.map { .document($0.document) })
        let inheritedPrivileges = BSONValue.array(mergedPrivileges(of: [name] + inheritedRoles).map(BSONValue.document))
        let inheritedRestrictions = BSONValue.array(restrictionSets(of: [name] + inheritedRoles))
        var entry = BSONDocument()
        guard let stored else {
            if named {
                entry = ["db": .string(name.db), "role": .string(name.role), "roles": .array([])]
                if show.privileges { entry.append("privileges", own) }
                if show.restrictions { entry.append("authenticationRestrictions", .array([])) }
                entry.append("inheritedRoles", inherited)
                if show.privileges { entry.append("inheritedPrivileges", inheritedPrivileges) }
                if show.restrictions { entry.append("inheritedAuthenticationRestrictions", inheritedRestrictions) }
                entry.append("isBuiltin", .bool(true))
            } else {
                entry = ["role": .string(name.role), "db": .string(name.db), "isBuiltin": .bool(true), "roles": .array([]), "inheritedRoles": inherited]
                if show.privileges {
                    entry.append("privileges", own)
                    entry.append("inheritedPrivileges", inheritedPrivileges)
                }
                if show.restrictions {
                    entry.append("authenticationRestrictions", .array([]))
                    entry.append("inheritedAuthenticationRestrictions", inheritedRestrictions)
                }
            }
            return entry
        }
        entry = ["_id": .string(name.id), "role": .string(name.role), "db": .string(name.db)]
        if show.privileges { entry.append("privileges", own) }
        entry.append("roles", .array(stored.roles.map { .document($0.document) }))
        if show.restrictions {
            let restrictions = stored.authenticationRestrictions
            entry.append("authenticationRestrictions", .array(restrictions.isEmpty ? [] : [.array(restrictions.map(BSONValue.document))]))
        }
        if !named { entry.append("isBuiltin", .bool(false)) }
        entry.append("inheritedRoles", inherited)
        if show.privileges { entry.append("inheritedPrivileges", inheritedPrivileges) }
        if show.restrictions { entry.append("inheritedAuthenticationRestrictions", inheritedRestrictions) }
        if named { entry.append("isBuiltin", .bool(false)) }
        return entry
    }

    // MARK: The role graph

    func isBuiltinRole(_ role: RoleName) -> Bool {
        BuiltinRolePrivileges.names(in: role.db).contains(role.role)
    }

    /// A built-in role of its database, or a role defined there.
    func roleExists(_ role: RoleName) -> Bool {
        roles[role.id] != nil || isBuiltinRole(role)
    }

    /// The roles reached from `roots` through the roles they inherit, the roots with them when `including` holds, by
    /// database and name. Built-in roles inherit none.
    func inheritedRoles(of roots: [RoleName], including: Bool) -> [RoleName] {
        var reached: Set<RoleName> = including ? Set(roots) : []
        var pending = roots
        while let next = pending.popLast() {
            for inherited in roles[next.id]?.roles ?? [] where reached.insert(inherited).inserted {
                pending.append(inherited)
            }
        }
        return reached.sorted()
    }

    /// A role's own privileges: a built-in role's from `BuiltinRolePrivileges`, a defined role's as stored.
    func privileges(of role: RoleName) -> [BSONDocument] {
        if let stored = roles[role.id] { return stored.privileges }
        return isBuiltinRole(role) ? BuiltinRolePrivileges.privileges(of: role.role, in: role.db) : []
    }

    /// The roles' privileges, one per resource, with every action any of them allows there. Actions a single role
    /// gives keep its order; merged ones are sorted.
    func mergedPrivileges(of roles: [RoleName]) -> [BSONDocument] {
        StoredRole.merged(roles.flatMap(privileges(of:)))
    }

    /// The restrictions of each role that has some, one array per role, as `inheritedAuthenticationRestrictions` lists
    /// them.
    private func restrictionSets(of roles: [RoleName]) -> [BSONValue] {
        roles.compactMap { role in
            guard let restrictions = self.roles[role.id]?.authenticationRestrictions, !restrictions.isEmpty else { return nil }
            return .array(restrictions.map(BSONValue.document))
        }
    }
}
