import CryptoKit
import Foundation

/// `usersInfo` and `rolesInfo`, which the shell's `show users` and `show roles` run. The server keeps users only to sign
/// them in, so a user lists no roles; there are no user-defined roles, and `showBuiltinRoles` lists MongoDB's built-in
/// ones. Credentials are never shown.
extension InMemoryMongoServer {
    func usersInfo(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let filter = try fields.document("filter").map { filter throws(ServerError) in try QueryMatcher(filter) }
        let wanted = try requestedNames(command["usersInfo"], kind: "user", database: database)
        var entries: [BSONValue] = []
        for user in users.values.sorted(by: { ($0.database, $0.username) < ($1.database, $1.username) }) {
            switch wanted {
            case .all(let allDatabases):
                guard allDatabases || user.database == database else { continue }
            case .named(let names):
                guard names.contains(where: { $0.database == user.database && $0.name == user.username }) else { continue }
            }
            let entry = userEntry(user)
            if let filter, !filter.matches(entry) { continue }
            entries.append(.document(entry))
        }
        return ["users": .array(entries), "ok": .double(1)]
    }

    func rolesInfo(_ command: BSONDocument, database: String) throws(ServerError) -> BSONDocument {
        let fields = CommandFields(command)
        let showBuiltin = try fields.bool("showBuiltinRoles") ?? false
        let wanted = try requestedNames(command["rolesInfo"], kind: "role", database: database)
        var entries: [BSONValue] = []
        switch wanted {
        case .all(let allDatabases):
            guard showBuiltin, !allDatabases else { break }
            entries = Self.builtinRoles(in: database).map { .document(Self.roleEntry($0, database: database)) }
        case .named(let names):
            for name in names where Self.builtinRoles(in: name.database).contains(name.name) {
                entries.append(.document(Self.roleEntry(name.name, database: name.database)))
            }
        }
        return ["roles": .array(entries), "ok": .double(1)]
    }

    private enum RequestedNames {
        case all(allDatabases: Bool)
        case named([(database: String, name: String)])
    }

    /// `1`, `{ forAllDBs: true }`, a name, `{ user|role: …, db: … }`, or an array of names and such documents.
    private func requestedNames(_ value: BSONValue?, kind: String, database: String) throws(ServerError) -> RequestedNames {
        guard let value else { throw .location(40414, "BSON field '\(kind)sInfo' is missing but a required field") }
        if value.isNumber, NumericValue(value)?.doubleValue == 1 { return .all(allDatabases: false) }
        if case .document(let document) = value, document["forAllDBs"]?.isTruthyQueryFlag == true { return .all(allDatabases: true) }
        var names: [(database: String, name: String)] = []
        func add(_ element: BSONValue) throws(ServerError) {
            switch element {
            case .string(let name):
                names.append((database, name))
            case .document(let document):
                guard case .string(let name)? = document[kind], case .string(let db)? = document["db"] else {
                    throw .badValue("\(kind.capitalized) and role names must be either strings or objects")
                }
                names.append((db, name))
            default:
                throw .badValue("\(kind.capitalized) and role names must be either strings or objects")
            }
        }
        if case .array(let elements) = value {
            for element in elements { try add(element) }
        } else {
            try add(value)
        }
        return .named(names)
    }

    private func userEntry(_ user: StoredUser) -> BSONDocument {
        let mechanisms = SampleUser.Mechanism.allCases.filter { user.credentials[$0] != nil }.map { BSONValue.string($0.rawValue) }
        return [
            "_id": .string("\(user.database).\(user.username)"),
            "userId": .binary(BSONBinary(uuid: Self.uuid(for: "user|\(user.database).\(user.username)"))),
            "user": .string(user.username),
            "db": .string(user.database),
            "roles": .array([]),
            "mechanisms": .array(mechanisms),
        ]
    }

    private static func roleEntry(_ role: String, database: String) -> BSONDocument {
        ["role": .string(role), "db": .string(database), "isBuiltin": .bool(true), "roles": .array([]), "inheritedRoles": .array([])]
    }

    /// MongoDB's built-in roles in a database: those of every database, and in `admin` the ones across all of them.
    private static func builtinRoles(in database: String) -> [String] {
        let everyDatabase = ["dbAdmin", "dbOwner", "read", "readWrite", "userAdmin"]
        guard database == "admin" else { return everyDatabase }
        return (everyDatabase + [
            "backup", "clusterAdmin", "clusterManager", "clusterMonitor", "dbAdminAnyDatabase", "hostManager", "readAnyDatabase",
            "readWriteAnyDatabase", "restore", "root", "userAdminAnyDatabase",
        ]).sorted()
    }
}
