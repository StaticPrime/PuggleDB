import Foundation

// MARK: Grantees

/// Who holds a privilege in Amazon Redshift: a user, a group (users together, the older way), a role (which holds
/// privileges, other roles and system privileges), or PUBLIC (every user, those made later included). Users, groups and
/// roles are kinds of their own, and a role can't share a user's name (dg/r_CREATE_ROLE.html).
///
/// A database with federated permissions also shows DEBUG grants to a global identity, an IAM Identity Center group and
/// an account's administrators (dg/r_SHOW_GRANTS.html).
public struct RedshiftGrantee: Hashable, Sendable, Identifiable {
    /// The kind, as SHOW GRANTS and the SVV privilege views write it (`identity_type`).
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case user
        case group
        case role
        case `public`
        /// A federated identity (`IAM:auditor`), granted DEBUG on a database with federated permissions.
        case globalUser = "global_user"
        /// An IAM Identity Center group, granted DEBUG on a database with federated permissions.
        case globalGroup = "global_group"
        /// A consumer account's administrators, granted DEBUG on a database with federated permissions.
        case adminsOfAccount = "admins_of_account"

        /// How the tools name it: "User", "Group".
        public var title: String {
            switch self {
            case .user: "User"
            case .group: "Group"
            case .role: "Role"
            case .public: "Everyone (PUBLIC)"
            case .globalUser: "Global user"
            case .globalGroup: "Identity Center group"
            case .adminsOfAccount: "Account administrators"
            }
        }

        /// Where it comes in a list: PUBLIC, users, roles, groups, then the federated kinds.
        var order: Int {
            switch self {
            case .public: 0
            case .user: 1
            case .role: 2
            case .group: 3
            case .globalUser: 4
            case .globalGroup: 5
            case .adminsOfAccount: 6
            }
        }
    }

    public var kind: Kind
    /// Its name as Redshift keeps it: "jane", "IAM:Jane", "sys:dba"; "PUBLIC" for PUBLIC; the account's number for its
    /// administrators.
    public var name: String

    public init(kind: Kind, name: String) {
        self.kind = kind
        self.name = kind == .public ? "PUBLIC" : name
    }

    public static func user(_ name: String) -> Self { Self(kind: .user, name: name) }
    public static func group(_ name: String) -> Self { Self(kind: .group, name: name) }
    public static func role(_ name: String) -> Self { Self(kind: .role, name: name) }
    /// PUBLIC: every user, now and later.
    public static let everyone = Self(kind: .public, name: "PUBLIC")

    /// A grantee as SHOW GRANTS and the SVV privilege views name it: its kind (`identity_type`: "user", "group", "role",
    /// "public", "global_user"…) and its name (`identity_name`); nil for a kind PuggleDB doesn't know.
    public init?(shownType: String, name: String) {
        guard let kind = Kind(rawValue: shownType.trimmingCharacters(in: .whitespaces).lowercased()) else { return nil }
        let name = name.trimmingCharacters(in: .whitespaces)
        guard kind == .public || !name.isEmpty else { return nil }
        self.init(kind: kind, name: name)
    }

    /// What GRANT and REVOKE name: `jane`, `"IAM:Jane"`, `GROUP analysts`, `ROLE "sys:dba"`, `PUBLIC`,
    /// `ADMINS OF ACCOUNT '123456789012'`.
    public var sql: String {
        switch kind {
        case .user, .globalUser: RedshiftAccessNames.quoted(name)
        case .group: "GROUP " + RedshiftAccessNames.quoted(name)
        case .role, .globalGroup: "ROLE " + RedshiftAccessNames.quoted(name)
        case .public: "PUBLIC"
        case .adminsOfAccount: "ADMINS OF ACCOUNT " + RedshiftLiterals.string(name)
        }
    }

    /// Its name as the tools show it.
    public var displayName: String { name }

    public var id: String { kind.rawValue + ":" + name }

    /// WITH GRANT OPTION goes only to users: never to a group, a role or PUBLIC (dg/r_GRANT.html).
    public var takesGrantOption: Bool { kind == .user }

    /// Scoped grants (on every table in a schema, now and later) go only to users and roles (dg/r_GRANT.html).
    public var takesScopedGrants: Bool { kind == .user || kind == .role }

    /// One of Redshift's own roles: `sys:dba`, `sys:superuser`, or a datashare's `ds:` role.
    public var isSystemRole: Bool {
        guard kind == .role else { return false }
        let lower = name.lowercased()
        return lower.hasPrefix("sys:") || lower.hasPrefix("ds:")
    }

    /// Whether it goes before `other` in a list: PUBLIC first, then users, roles and groups, each by name.
    public func precedes(_ other: Self) -> Bool {
        if kind != other.kind { return kind.order < other.kind.order }
        return RedshiftAccessNames.precedes(name, other.name)
    }
}

// MARK: Objects

/// A kind of object Redshift grants privileges on, in GRANT's words, with the privileges GRANT takes on it, in the
/// order of the documentation's syntax (dg/r_GRANT.html).
public struct RedshiftGrantObjectType: Hashable, Sendable, Identifiable {
    /// Where objects of the kind live, which decides how they're named.
    public enum Level: Hashable, Sendable {
        /// A database.
        case database
        /// A schema of a database.
        case schema
        /// An object of a schema: a table, a view, a function, a procedure, a model, a template.
        case schemaObject
        /// An object of a database outside its schemas: a language, a datashare, a COPY job.
        case databaseObject
    }

    /// Tells kinds apart that GRANT names alike (a table and a view are both `TABLE` to GRANT).
    public let id: String
    /// What GRANT, REVOKE and SHOW GRANTS call it: "TABLE" (views too), "FUNCTION", "COPY JOB".
    public let keyword: String
    public let level: Level
    /// How the tools name it: "Table", "Late-binding view".
    public let title: String
    /// The privileges GRANT takes on it, without ALL.
    public let privileges: [String]
    /// Privileges SHOW GRANTS lists for it that GRANT doesn't take on their own: a table's RULE and TRIGGER, which ALL
    /// gives and which nothing in Redshift uses.
    public let shownOnly: [String]
    /// Whether its columns take grants of their own (SELECT and UPDATE): tables and views, but not late-binding views
    /// (dg/r_GRANT-usage-notes.html).
    public let takesColumnGrants: Bool

    init(_ id: String, keyword: String? = nil, level: Level, title: String, _ privileges: [String], shownOnly: [String] = [], takesColumnGrants: Bool = false) {
        self.id = id
        self.keyword = keyword ?? id
        self.level = level
        self.title = title
        self.privileges = privileges
        self.shownOnly = shownOnly
        self.takesColumnGrants = takesColumnGrants
    }

    /// Whether the kind is one PuggleDB knows, whose privileges it can grant.
    public var isKnown: Bool { Self.all.contains(self) }

    /// A table's and a view's privileges.
    static let relationPrivileges = ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "REFERENCES", "ALTER", "TRUNCATE"]

    // MARK: The kinds

    /// `CREATE` (schemas in it), `USAGE` (a database made from a datashare), `TEMP` (temporary tables) and `ALTER`.
    public static let database = Self("DATABASE", level: .database, title: "Database", ["CREATE", "USAGE", "TEMP", "ALTER"])
    public static let schema = Self("SCHEMA", level: .schema, title: "Schema", ["USAGE", "CREATE", "ALTER", "DROP"])
    public static let table = Self("TABLE", level: .schemaObject, title: "Table", relationPrivileges, shownOnly: ["RULE", "TRIGGER"], takesColumnGrants: true)
    public static let view = Self("VIEW", keyword: "TABLE", level: .schemaObject, title: "View", relationPrivileges, shownOnly: ["RULE", "TRIGGER"],
                                  takesColumnGrants: true)
    public static let lateBindingView = Self("LATE BINDING VIEW", keyword: "TABLE", level: .schemaObject, title: "Late-binding view", relationPrivileges,
                                             shownOnly: ["RULE", "TRIGGER"])
    public static let materializedView = Self("MATERIALIZED VIEW", keyword: "TABLE", level: .schemaObject, title: "Materialized view", relationPrivileges,
                                              shownOnly: ["RULE", "TRIGGER"], takesColumnGrants: true)
    public static let function = Self("FUNCTION", level: .schemaObject, title: "Function", ["EXECUTE"])
    public static let procedure = Self("PROCEDURE", level: .schemaObject, title: "Procedure", ["EXECUTE"])
    /// `USAGE ON LANGUAGE plpythonu`: needed to make functions (`sql`, `plpythonu`, `exfunc`) and procedures (`plpgsql`) in it.
    public static let language = Self("LANGUAGE", level: .databaseObject, title: "Language", ["USAGE"])
    /// A machine learning model, which CREATE MODEL makes.
    public static let model = Self("MODEL", level: .schemaObject, title: "Model", ["EXECUTE"])
    /// A datashare, to users and roles of its own cluster: ALTER and SHARE are all GRANT takes (its consumers are granted
    /// USAGE by the datashare tools).
    public static let datashare = Self("DATASHARE", level: .databaseObject, title: "Datashare", ["ALTER", "SHARE"])
    public static let copyJob = Self("COPY JOB", level: .databaseObject, title: "COPY job", ["ALTER", "DROP"])
    public static let template = Self("TEMPLATE", level: .schemaObject, title: "Template", ["ALTER", "DROP", "USAGE"])

    /// Every kind, in the order the tools offer them.
    public static let all: [Self] = [database, schema, table, view, lateBindingView, materializedView, function, procedure, language, model, datashare,
                                     copyJob, template]

    /// The privileges a column takes.
    public static let columnPrivileges = ["SELECT", "UPDATE"]

    /// The kind SHOW GRANTS names (`object_type`: "TABLE", "VIEW", "LATE BINDING VIEW", "COPY_JOB"); a kind of its own,
    /// with no privileges, for one the list doesn't have.
    public static func named(_ shown: String) -> Self {
        let words = shown.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces).uppercased()
        if let known = all.first(where: { $0.id == words }) { return known }
        switch words {
        case "REGULAR VIEW": return view
        case "REGULAR TABLE", "RELATION": return table
        default: return Self(words, level: .schemaObject, title: words.capitalized, [])
        }
    }

    /// Where a privilege comes in a list of this kind's: GRANT's order, then the ones SHOW adds, then the rest.
    func rank(of privilege: String) -> Int {
        if let index = privileges.firstIndex(of: privilege) { return index }
        if let index = shownOnly.firstIndex(of: privilege) { return privileges.count + index }
        return privileges.count + shownOnly.count
    }
}

/// An object privileges are granted on: a database, a schema, a table or view, a function or procedure (with its
/// arguments' types, which tell overloads apart), a language, a model, a datashare, a COPY job or a template. Names are
/// as Redshift keeps them.
public struct RedshiftGrantObject: Hashable, Sendable, Identifiable {
    public var type: RedshiftGrantObjectType
    /// The database it's in; a database's own name.
    public var database: String
    /// The schema it's in, or a schema's own name; empty for a database and for what isn't in a schema.
    public var schema: String
    /// Its own name: a table's, a function's (without its arguments), a language's, a database's or a schema's.
    public var name: String
    /// A function's or procedure's arguments' types as GRANT tells overloads apart: "integer, character varying"; nil
    /// for other kinds.
    public var argumentTypes: String?
    /// It's in a database made from a datashare, which a session doesn't open: statements name it in three parts from
    /// the session's own database.
    public var isInSharedDatabase: Bool

    public init(type: RedshiftGrantObjectType, database: String, schema: String = "", name: String, argumentTypes: String? = nil,
                isInSharedDatabase: Bool = false) {
        self.type = type
        self.database = database
        self.schema = schema
        self.name = name
        self.argumentTypes = argumentTypes
        self.isInSharedDatabase = isInSharedDatabase
    }

    /// A database. `isShared`: it was made from a datashare.
    public static func database(_ name: String, isShared: Bool = false) -> Self {
        Self(type: .database, database: name, name: name, isInSharedDatabase: isShared)
    }

    public static func schema(database: String, name: String, isInSharedDatabase: Bool = false) -> Self {
        Self(type: .schema, database: database, schema: name, name: name, isInSharedDatabase: isInSharedDatabase)
    }

    /// A table, or a view of a kind (`.view`, `.lateBindingView`, `.materializedView`).
    public static func relation(_ type: RedshiftGrantObjectType = .table, _ ref: RelationalObjectRef, isInSharedDatabase: Bool = false) -> Self {
        Self(type: type, database: ref.database, schema: ref.schema, name: ref.name, isInSharedDatabase: isInSharedDatabase)
    }

    /// A table.
    public static func table(_ ref: RelationalObjectRef) -> Self { relation(.table, ref) }

    /// A function or a procedure, with its arguments' types: "integer, character varying"; "" for none.
    public static func routine(_ type: RedshiftGrantObjectType, _ ref: RelationalObjectRef, argumentTypes: String, isInSharedDatabase: Bool = false) -> Self {
        Self(type: type, database: ref.database, schema: ref.schema, name: ref.name, argumentTypes: argumentTypes, isInSharedDatabase: isInSharedDatabase)
    }

    /// A language of a database: `plpythonu`, `sql`, `plpgsql`, `exfunc`.
    public static func language(_ name: String, database: String) -> Self {
        Self(type: .language, database: database, name: name)
    }

    public static func model(_ ref: RelationalObjectRef) -> Self {
        Self(type: .model, database: ref.database, schema: ref.schema, name: ref.name)
    }

    public static func datashare(_ name: String, database: String) -> Self {
        Self(type: .datashare, database: database, name: name)
    }

    public var id: String {
        [type.id, database, schema, name, argumentTypes ?? ""].joined(separator: "\u{1F}")
    }

    /// The table, view or other object of a schema, as the shared tools name it.
    public var ref: RelationalObjectRef { RelationalObjectRef(database: database, schema: schema, name: name) }

    /// Its name as the tools show it: "shop", "shop.public", "shop.public.orders", "shop.public.add_one(integer)",
    /// "plpythonu".
    public var displayName: String {
        switch type.level {
        case .database: name
        case .schema: database + "." + name
        case .schemaObject: [database, schema, name].joined(separator: ".") + (argumentTypes.map { "(" + $0 + ")" } ?? "")
        case .databaseObject: name
        }
    }

    /// Its name as GRANT and REVOKE write it after the kind's keyword, in a statement run in its own database:
    /// `public.orders`, `public.add_one(integer)`, `shop`; three parts (`shared_sales.public.orders`) in a database made
    /// from a datashare.
    public var sqlName: String {
        switch type.level {
        case .database, .databaseObject:
            return RedshiftAccessNames.quoted(name)
        case .schema:
            return isInSharedDatabase ? RedshiftAccessNames.qualified([database, name]) : RedshiftAccessNames.quoted(name)
        case .schemaObject:
            let parts = isInSharedDatabase ? [database, schema, name] : [schema, name]
            return RedshiftAccessNames.qualified(parts) + (argumentTypes.map { "(" + $0 + ")" } ?? "")
        }
    }

    /// Its name in three parts (two for a schema), as SHOW GRANTS takes it from any database: `shop.public.orders`.
    public var fullSQLName: String {
        switch type.level {
        case .database, .databaseObject: RedshiftAccessNames.quoted(name)
        case .schema: RedshiftAccessNames.qualified([database, name])
        case .schemaObject: RedshiftAccessNames.qualified([database, schema, name]) + (argumentTypes.map { "(" + $0 + ")" } ?? "")
        }
    }

    /// What GRANT and REVOKE name after ON: `TABLE public.orders`, `DATABASE shop`, `FUNCTION public.add_one(integer)`.
    public var onClause: String { type.keyword + " " + sqlName }

    /// The database its GRANT, REVOKE and SHOW GRANTS statements run in: its own; for a database itself, or anything in a
    /// database made from a datashare, `defaultDatabase` (the one the session opens).
    public func statementDatabase(default defaultDatabase: String) -> String {
        type.level == .database || isInSharedDatabase ? defaultDatabase : database
    }
}

// MARK: Scoped grants

/// Scoped permissions: privileges on every object of a kind in a database or a schema, those made later included
/// (`GRANT SELECT FOR TABLES IN SCHEMA sales TO jane`). They go only to users and roles, and SHOW GRANTS lists them on
/// the database or schema with the kind as their `privilege_scope` (dg/t_scoped-permissions.html).
public enum RedshiftGrantScope: String, Hashable, Sendable, CaseIterable, Identifiable {
    case schemas = "SCHEMAS"
    case tables = "TABLES"
    case functions = "FUNCTIONS"
    case procedures = "PROCEDURES"
    case languages = "LANGUAGES"
    case copyJobs = "COPY JOBS"
    case templates = "TEMPLATES"

    public var id: Self { self }

    /// The scope SHOW GRANTS names (`privilege_scope`: "TABLES", "COPY_JOBS"); nil for a grant on the object itself
    /// ("DATABASE", "SCHEMA", "TABLE", "COLUMN") or a scope PuggleDB doesn't know.
    public init?(shown: String) {
        self.init(rawValue: shown.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces).uppercased())
    }

    /// "Tables", "COPY jobs".
    public var title: String {
        switch self {
        case .schemas: "Schemas"
        case .tables: "Tables and views"
        case .functions: "Functions"
        case .procedures: "Procedures"
        case .languages: "Languages"
        case .copyJobs: "COPY jobs"
        case .templates: "Templates"
        }
    }

    /// The privileges GRANT takes for the scope, in its syntax's order.
    public var privileges: [String] {
        switch self {
        case .schemas: ["CREATE", "USAGE", "ALTER", "DROP"]
        case .tables: ["SELECT", "INSERT", "UPDATE", "DELETE", "DROP", "ALTER", "TRUNCATE", "REFERENCES"]
        case .functions, .procedures: ["EXECUTE"]
        case .languages: ["USAGE"]
        case .copyJobs: ["CREATE", "ALTER", "DROP"]
        case .templates: ["ALTER", "DROP", "USAGE"]
        }
    }

    /// Whether it can be scoped to a schema as well as a database: tables, functions, procedures and templates.
    public var appliesInSchema: Bool {
        switch self {
        case .tables, .functions, .procedures, .templates: true
        case .schemas, .languages, .copyJobs: false
        }
    }

    /// The scopes a database or a schema takes.
    public static func scopes(in container: RedshiftGrantObjectType) -> [Self] {
        switch container.level {
        case .database: allCases
        case .schema: allCases.filter(\.appliesInSchema)
        case .schemaObject, .databaseObject: []
        }
    }
}

// MARK: Grants

/// One privilege held on an object, as SHOW GRANTS or an SVV privilege view lists it: on the object itself, on one of a
/// table's columns, or on every object of a kind in a database or schema (a scoped grant).
public struct RedshiftGrant: Hashable, Sendable, Identifiable {
    /// "SELECT", "USAGE", "TEMP"; as Redshift writes it, TEMPORARY read as TEMP.
    public var privilege: String
    /// The object it's on; for a scoped grant, the database or schema it covers.
    public var object: RedshiftGrantObject
    /// A column grant's column; nil for the rest.
    public var column: String?
    /// A scoped grant's kind of object; nil for a grant on the object itself.
    public var scope: RedshiftGrantScope?
    public var grantee: RedshiftGrantee
    /// Granted WITH GRANT OPTION: the grantee may grant it on (`admin_option`).
    public var grantOption: Bool
    /// Who granted it, when SHOW GRANTS says.
    public var grantor: String

    public init(privilege: String, object: RedshiftGrantObject, column: String? = nil, scope: RedshiftGrantScope? = nil, grantee: RedshiftGrantee,
                grantOption: Bool = false, grantor: String = "") {
        self.privilege = Self.normalized(privilege)
        self.object = object
        self.column = column
        self.scope = scope
        self.grantee = grantee
        self.grantOption = grantOption
        self.grantor = grantor
    }

    public var id: String {
        [privilege, object.id, column ?? "", scope?.rawValue ?? "", grantee.id].joined(separator: "\u{1E}")
    }

    /// Whether it's on the object itself: neither a column's nor a scoped grant.
    public var isOnObject: Bool { column == nil && scope == nil }

    /// Whether GRANT takes the privilege on its own (a table's RULE and TRIGGER, which SHOW lists after ALL, it doesn't).
    public var isGrantable: Bool {
        if let scope { return scope.privileges.contains(privilege) }
        if column != nil { return RedshiftGrantObjectType.columnPrivileges.contains(privilege) }
        return object.type.privileges.contains(privilege)
    }

    /// A privilege's name as the tools compare it: upper case, TEMPORARY as TEMP.
    static func normalized(_ privilege: String) -> String {
        let upper = privilege.trimmingCharacters(in: .whitespaces).uppercased()
        return upper == "TEMPORARY" ? "TEMP" : upper
    }

    /// Grants in the order the tools list them: by grantee (PUBLIC first), the object's own before its columns' and
    /// the scoped ones, then by privilege in GRANT's order.
    static func sorted(_ grants: [RedshiftGrant]) -> [RedshiftGrant] {
        grants.sorted { lhs, rhs in
            if lhs.grantee != rhs.grantee { return lhs.grantee.precedes(rhs.grantee) }
            if lhs.object.id != rhs.object.id { return RedshiftAccessNames.precedes(lhs.object.displayName, rhs.object.displayName) }
            let leftPlace = lhs.scope.map { 2 + (RedshiftGrantScope.allCases.firstIndex(of: $0) ?? 0) } ?? (lhs.column == nil ? 0 : 1)
            let rightPlace = rhs.scope.map { 2 + (RedshiftGrantScope.allCases.firstIndex(of: $0) ?? 0) } ?? (rhs.column == nil ? 0 : 1)
            if leftPlace != rightPlace { return leftPlace < rightPlace }
            if lhs.column != rhs.column { return RedshiftAccessNames.precedes(lhs.column ?? "", rhs.column ?? "") }
            let leftRank = lhs.scope.map { $0.privileges.firstIndex(of: lhs.privilege) ?? $0.privileges.count } ?? lhs.object.type.rank(of: lhs.privilege)
            let rightRank = rhs.scope.map { $0.privileges.firstIndex(of: rhs.privilege) ?? $0.privileges.count } ?? rhs.object.type.rank(of: rhs.privilege)
            if leftRank != rightRank { return leftRank < rightRank }
            return lhs.privilege < rhs.privilege
        }
    }
}
