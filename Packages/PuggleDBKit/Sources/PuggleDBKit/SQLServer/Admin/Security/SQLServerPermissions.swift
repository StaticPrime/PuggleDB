import Foundation

// MARK: Securables

/// Anything SQL Server grants permissions on: the server and what’s in it, a database and what’s in it.
public enum SQLServerSecurable: Hashable, Sendable, Codable {
    /// The server itself: VIEW SERVER STATE, ALTER ANY LOGIN…
    case server
    case login(String)
    case serverRole(String)
    case endpoint(String)
    case availabilityGroup(String)
    /// A database itself: CREATE TABLE, VIEW DATABASE STATE…
    case database(String)
    case schema(database: String, name: String)
    /// A table, view, procedure, function, synonym, sequence or queue.
    case object(RelationalObjectRef)
    case user(database: String, name: String)
    case role(database: String, name: String)
    case applicationRole(database: String, name: String)
    case type(RelationalObjectRef)
    case xmlSchemaCollection(RelationalObjectRef)
    case assembly(database: String, name: String)
    case certificate(database: String, name: String)
    case asymmetricKey(database: String, name: String)
    case symmetricKey(database: String, name: String)
    case fullTextCatalog(database: String, name: String)
    case fullTextStoplist(database: String, name: String)
    case searchPropertyList(database: String, name: String)
    case databaseScopedCredential(database: String, name: String)
    case messageType(database: String, name: String)
    case contract(database: String, name: String)
    case service(database: String, name: String)
    case remoteServiceBinding(database: String, name: String)
    case route(database: String, name: String)

    /// The database it’s in; nil for the server and what’s in it.
    public var database: String? {
        switch self {
        case .server, .login, .serverRole, .endpoint, .availabilityGroup: nil
        case .database(let database): database
        case .object(let object), .type(let object), .xmlSchemaCollection(let object): object.database
        case .schema(let database, _), .user(let database, _), .role(let database, _), .applicationRole(let database, _), .assembly(let database, _),
             .certificate(let database, _), .asymmetricKey(let database, _), .symmetricKey(let database, _), .fullTextCatalog(let database, _),
             .fullTextStoplist(let database, _), .searchPropertyList(let database, _), .databaseScopedCredential(let database, _),
             .messageType(let database, _), .contract(let database, _), .service(let database, _), .remoteServiceBinding(let database, _),
             .route(let database, _):
            database
        }
    }

    /// Server-level: granted in `master`, to logins and server roles.
    public var isServerLevel: Bool { database == nil }

    /// The class as GRANT and `sys.fn_builtin_permissions` name it: “OBJECT”, “SERVER ROLE”, “XML SCHEMA COLLECTION”.
    public var className: String {
        switch self {
        case .server: "SERVER"
        case .login: "LOGIN"
        case .serverRole: "SERVER ROLE"
        case .endpoint: "ENDPOINT"
        case .availabilityGroup: "AVAILABILITY GROUP"
        case .database: "DATABASE"
        case .schema: "SCHEMA"
        case .object: "OBJECT"
        case .user: "USER"
        case .role: "ROLE"
        case .applicationRole: "APPLICATION ROLE"
        case .type: "TYPE"
        case .xmlSchemaCollection: "XML SCHEMA COLLECTION"
        case .assembly: "ASSEMBLY"
        case .certificate: "CERTIFICATE"
        case .asymmetricKey: "ASYMMETRIC KEY"
        case .symmetricKey: "SYMMETRIC KEY"
        case .fullTextCatalog: "FULLTEXT CATALOG"
        case .fullTextStoplist: "FULLTEXT STOPLIST"
        case .searchPropertyList: "SEARCH PROPERTY LIST"
        case .databaseScopedCredential: "DATABASE SCOPED CREDENTIAL"
        case .messageType: "MESSAGE TYPE"
        case .contract: "CONTRACT"
        case .service: "SERVICE"
        case .remoteServiceBinding: "REMOTE SERVICE BINDING"
        case .route: "ROUTE"
        }
    }

    /// Its name for showing: “dbo.orders”, “Server”, “shop”.
    public var displayName: String {
        switch self {
        case .server: "Server"
        case .database(let name): name
        case .object(let object), .type(let object), .xmlSchemaCollection(let object): object.displayName
        case .login(let name), .serverRole(let name), .endpoint(let name), .availabilityGroup(let name): name
        case .schema(_, let name), .user(_, let name), .role(_, let name), .applicationRole(_, let name), .assembly(_, let name), .certificate(_, let name),
             .asymmetricKey(_, let name), .symmetricKey(_, let name), .fullTextCatalog(_, let name), .fullTextStoplist(_, let name),
             .searchPropertyList(_, let name), .databaseScopedCredential(_, let name), .messageType(_, let name), .contract(_, let name),
             .service(_, let name), .remoteServiceBinding(_, let name), .route(_, let name):
            name
        }
    }

    /// The T-SQL name after `ON class::`: `[dbo].[orders]`, `[sysadmin]`; nil for the server and a database, whose
    /// permissions are granted without ON.
    var quotedName: String? {
        switch self {
        case .server, .database: nil
        case .object(let object), .type(let object), .xmlSchemaCollection(let object): SQLServerServerAdmin.quote(object)
        default: SQLServerServerAdmin.quote(displayName)
        }
    }

    /// `ON OBJECT::[dbo].[orders]`, or empty for the server and a database.
    var onClause: String {
        quotedName.map { " ON \(className)::\($0)" } ?? ""
    }
}

/// Whether a permission is granted, granted with the right to grant it on, or denied. A permission that’s neither (a
/// REVOKE) isn’t listed.
public enum SQLServerPermissionState: String, Hashable, Sendable, Codable, CaseIterable {
    case grant = "G"
    case grantWithGrantOption = "W"
    case deny = "D"

    /// What the grid’s column says: “Grant”, “With Grant”, “Deny”.
    public var displayName: String {
        switch self {
        case .grant: "Grant"
        case .grantWithGrantOption: "With Grant"
        case .deny: "Deny"
        }
    }
}

/// A permission someone was given or denied on a securable, as GRANT, DENY and REVOKE write it.
public struct SQLServerPermission: Hashable, Sendable, Identifiable {
    public var securable: SQLServerSecurable
    /// The column, for a permission on one column of a table or view.
    public var column: String?
    /// Who has it: a login or server role for server-level securables, a user or role in a database.
    public var grantee: String
    /// What the grantee is, in SQL Server’s words: “SQL_USER”, “DATABASE_ROLE”, “SQL_LOGIN”.
    public var granteeKind: String?
    /// “SELECT”, “EXECUTE”, “VIEW SERVER STATE”, “CONTROL”…
    public var permission: String
    public var state: SQLServerPermissionState
    public var grantor: String?

    /// The grantee, permission and column on the securable: one cell of the grid.
    public var id: String { "\(securable.className)::\(securable.database ?? "")/\(securable.displayName)/\(grantee)/\(permission)/\(column ?? "")" }

    public init(securable: SQLServerSecurable, column: String? = nil, grantee: String, granteeKind: String? = nil, permission: String,
                state: SQLServerPermissionState = .grant, grantor: String? = nil) {
        self.securable = securable
        self.column = column
        self.grantee = grantee
        self.granteeKind = granteeKind
        self.permission = permission
        self.state = state
        self.grantor = grantor
    }
}

/// A permission a class of securable can be granted, with what implies it: the grid’s rows, and the labels of an
/// effective-permissions view (“implied by CONTROL on the schema”).
public struct SQLServerBuiltinPermission: Hashable, Sendable, Identifiable {
    public var name: String
    /// The permission on the same securable that includes this one (`CONTROL` for most).
    public var coveringPermission: String?
    /// The class of the securable that contains this one (`SCHEMA` for an object), and the permission there that
    /// includes this one.
    public var parentClass: String?
    public var parentCoveringPermission: String?

    public var id: String { name }

    public init(name: String, coveringPermission: String? = nil, parentClass: String? = nil, parentCoveringPermission: String? = nil) {
        self.name = name
        self.coveringPermission = coveringPermission
        self.parentClass = parentClass
        self.parentCoveringPermission = parentCoveringPermission
    }
}

/// Someone whose effective permissions are asked for: a login (server-level securables) or a database user.
public enum SQLServerEffectivePrincipal: Hashable, Sendable {
    case login(String)
    case user(String)
}

/// A permission someone has in effect on a securable, however it came: granted, through a role, or implied by a
/// wider one.
public struct SQLServerEffectivePermission: Hashable, Sendable, Identifiable {
    public var permission: String
    /// The column, for a permission that applies to one column only.
    public var column: String?

    public var id: String { permission + "/" + (column ?? "") }

    public init(permission: String, column: String? = nil) {
        self.permission = permission
        self.column = column
    }
}

// MARK: Reading and writing

/// Permissions: reading them from the catalog (`sys.server_permissions`, `sys.database_permissions`), the statements
/// that change them, and effective permissions through `sys.fn_my_permissions`.
enum SQLServerPermissionStatements {
    typealias Admin = SQLServerServerAdmin

    /// Who a securable’s rows are about, and which ones.
    enum Filter {
        case securable(SQLServerSecurable)
        case grantee(String)
    }

    // MARK: Database permissions

    /// The class number `sys.database_permissions` uses for a securable, and the T-SQL that finds its `major_id` in
    /// the database the query runs in.
    static func databaseClass(of securable: SQLServerSecurable) -> (number: Int, majorID: String)? {
        func byName(_ view: String, _ idColumn: String, _ name: String) -> String {
            "(SELECT \(idColumn) FROM \(view) WHERE name = \(Admin.literal(name)))"
        }
        switch securable {
        case .database: return (0, "0")
        case .object(let object): return (1, "OBJECT_ID(\(Admin.literal(Admin.quote(object))))")
        case .schema(_, let name): return (3, "SCHEMA_ID(\(Admin.literal(name)))")
        case .user(_, let name), .role(_, let name), .applicationRole(_, let name): return (4, "DATABASE_PRINCIPAL_ID(\(Admin.literal(name)))")
        case .assembly(_, let name): return (5, byName("sys.assemblies", "assembly_id", name))
        case .type(let object): return (6, "TYPE_ID(\(Admin.literal(Admin.quote(object))))")
        case .xmlSchemaCollection(let object):
            return (10, "(SELECT xml_collection_id FROM sys.xml_schema_collections WHERE name = \(Admin.literal(object.name)) AND schema_id = SCHEMA_ID(\(Admin.literal(object.schema))))")
        case .messageType(_, let name): return (15, byName("sys.service_message_types", "message_type_id", name))
        case .contract(_, let name): return (16, byName("sys.service_contracts", "service_contract_id", name))
        case .service(_, let name): return (17, byName("sys.services", "service_id", name))
        case .remoteServiceBinding(_, let name): return (18, byName("sys.remote_service_bindings", "remote_service_binding_id", name))
        case .route(_, let name): return (19, byName("sys.routes", "route_id", name))
        case .fullTextCatalog(_, let name): return (23, byName("sys.fulltext_catalogs", "fulltext_catalog_id", name))
        case .symmetricKey(_, let name): return (24, byName("sys.symmetric_keys", "symmetric_key_id", name))
        case .certificate(_, let name): return (25, byName("sys.certificates", "certificate_id", name))
        case .asymmetricKey(_, let name): return (26, byName("sys.asymmetric_keys", "asymmetric_key_id", name))
        case .fullTextStoplist(_, let name): return (29, byName("sys.fulltext_stoplists", "stoplist_id", name))
        case .searchPropertyList(_, let name): return (31, byName("sys.registered_search_property_lists", "property_list_id", name))
        case .databaseScopedCredential(_, let name): return (32, byName("sys.database_scoped_credentials", "credential_id", name))
        case .server, .login, .serverRole, .endpoint, .availabilityGroup: return nil
        }
    }

    /// Database permissions, each with its securable’s class, schema, name and (for a principal) type, and its
    /// column. The names come from catalog views with different collations (Service Broker’s are binary), so the
    /// name is put in the database’s collation before it’s sorted.
    static func databasePermissionsQuery(_ filter: Filter) -> String {
        let condition: String
        switch filter {
        case .securable(let securable):
            guard let place = databaseClass(of: securable) else { return "" }
            condition = "p.class = \(place.number) AND p.major_id = \(place.majorID)"
        case .grantee(let name):
            condition = "p.grantee_principal_id = DATABASE_PRINCIPAL_ID(\(Admin.literal(name)))"
        }
        return """
            SELECT p.class, p.major_id, p.minor_id, p.permission_name, p.state, USER_NAME(p.grantee_principal_id) AS grantee, gp.type_desc AS grantee_type,
                   USER_NAME(p.grantor_principal_id) AS grantor, DB_NAME() AS database_name,
                   CASE p.class WHEN 1 THEN OBJECT_SCHEMA_NAME(p.major_id) WHEN 6 THEN SCHEMA_NAME(t.schema_id) WHEN 10 THEN SCHEMA_NAME(x.schema_id) END AS securable_schema,
                   (CASE p.class
                        WHEN 0 THEN DB_NAME()
                        WHEN 1 THEN OBJECT_NAME(p.major_id)
                        WHEN 3 THEN SCHEMA_NAME(p.major_id)
                        WHEN 4 THEN USER_NAME(p.major_id)
                        WHEN 5 THEN (SELECT name FROM sys.assemblies WHERE assembly_id = p.major_id)
                        WHEN 6 THEN t.name
                        WHEN 10 THEN x.name
                        WHEN 15 THEN (SELECT name FROM sys.service_message_types WHERE message_type_id = p.major_id)
                        WHEN 16 THEN (SELECT name FROM sys.service_contracts WHERE service_contract_id = p.major_id)
                        WHEN 17 THEN (SELECT name FROM sys.services WHERE service_id = p.major_id)
                        WHEN 18 THEN (SELECT name FROM sys.remote_service_bindings WHERE remote_service_binding_id = p.major_id)
                        WHEN 19 THEN (SELECT name FROM sys.routes WHERE route_id = p.major_id)
                        WHEN 23 THEN (SELECT name FROM sys.fulltext_catalogs WHERE fulltext_catalog_id = p.major_id)
                        WHEN 24 THEN (SELECT name FROM sys.symmetric_keys WHERE symmetric_key_id = p.major_id)
                        WHEN 25 THEN (SELECT name FROM sys.certificates WHERE certificate_id = p.major_id)
                        WHEN 26 THEN (SELECT name FROM sys.asymmetric_keys WHERE asymmetric_key_id = p.major_id)
                        WHEN 29 THEN (SELECT name FROM sys.fulltext_stoplists WHERE stoplist_id = p.major_id)
                        WHEN 31 THEN (SELECT name FROM sys.registered_search_property_lists WHERE property_list_id = p.major_id)
                        WHEN 32 THEN (SELECT name FROM sys.database_scoped_credentials WHERE credential_id = p.major_id)
                   END) COLLATE DATABASE_DEFAULT AS securable_name,
                   CASE WHEN p.class = 4 THEN (SELECT dp.type FROM sys.database_principals AS dp WHERE dp.principal_id = p.major_id) END AS principal_type,
                   CASE WHEN p.class = 1 AND p.minor_id > 0 THEN COL_NAME(p.major_id, p.minor_id) END AS column_name
            FROM sys.database_permissions AS p
            LEFT JOIN sys.database_principals AS gp ON gp.principal_id = p.grantee_principal_id
            LEFT JOIN sys.types AS t ON p.class = 6 AND t.user_type_id = p.major_id
            LEFT JOIN sys.xml_schema_collections AS x ON p.class = 10 AND x.xml_collection_id = p.major_id
            WHERE \(condition)
            ORDER BY p.class, securable_schema, securable_name, grantee, p.permission_name, column_name
            """
    }

    /// The securable a `databasePermissionsQuery` row is about; nil for a class PuggleDB doesn’t name.
    static func databaseSecurable(from row: Admin.Row) -> SQLServerSecurable? {
        let database = row.string("database_name")
        let schema = row.string("securable_schema")
        guard let name = row.text("securable_name") else { return nil }
        switch row.int("class") ?? -1 {
        case 0: return .database(database)
        case 1: return .object(RelationalObjectRef(database: database, schema: schema, name: name))
        case 3: return .schema(database: database, name: name)
        case 4:
            switch row.trimmed("principal_type") {
            case "R"?: return .role(database: database, name: name)
            case "A"?: return .applicationRole(database: database, name: name)
            default: return .user(database: database, name: name)
            }
        case 5: return .assembly(database: database, name: name)
        case 6: return .type(RelationalObjectRef(database: database, schema: schema, name: name))
        case 10: return .xmlSchemaCollection(RelationalObjectRef(database: database, schema: schema, name: name))
        case 15: return .messageType(database: database, name: name)
        case 16: return .contract(database: database, name: name)
        case 17: return .service(database: database, name: name)
        case 18: return .remoteServiceBinding(database: database, name: name)
        case 19: return .route(database: database, name: name)
        case 23: return .fullTextCatalog(database: database, name: name)
        case 24: return .symmetricKey(database: database, name: name)
        case 25: return .certificate(database: database, name: name)
        case 26: return .asymmetricKey(database: database, name: name)
        case 29: return .fullTextStoplist(database: database, name: name)
        case 31: return .searchPropertyList(database: database, name: name)
        case 32: return .databaseScopedCredential(database: database, name: name)
        default: return nil
        }
    }

    // MARK: Server permissions

    /// Server permissions: class 100 the server, 101 a login or server role, 105 an endpoint, 108 an availability
    /// group. The name is put in one collation before it’s sorted, as the views it comes from may differ.
    static func serverPermissionsQuery(_ filter: Filter) -> String {
        let condition: String
        switch filter {
        case .securable(let securable):
            switch securable {
            case .server: condition = "p.class = 100"
            case .login(let name), .serverRole(let name): condition = "p.class = 101 AND p.major_id = SUSER_ID(\(Admin.literal(name)))"
            case .endpoint(let name): condition = "p.class = 105 AND p.major_id = (SELECT endpoint_id FROM sys.endpoints WHERE name = \(Admin.literal(name)))"
            case .availabilityGroup(let name):
                condition = """
                    p.class = 108 AND p.major_id IN (SELECT ar.replica_metadata_id FROM sys.availability_replicas AS ar \
                    JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id WHERE ag.name = \(Admin.literal(name)))
                    """
            default: return ""
            }
        case .grantee(let name):
            condition = "p.grantee_principal_id = SUSER_ID(\(Admin.literal(name)))"
        }
        return """
            SELECT p.class, p.major_id, p.permission_name, p.state, SUSER_NAME(p.grantee_principal_id) AS grantee, gp.type_desc AS grantee_type,
                   SUSER_NAME(p.grantor_principal_id) AS grantor,
                   (CASE p.class
                        WHEN 101 THEN SUSER_NAME(p.major_id)
                        WHEN 105 THEN (SELECT name FROM sys.endpoints WHERE endpoint_id = p.major_id)
                        WHEN 108 THEN (SELECT TOP (1) ag.name FROM sys.availability_replicas AS ar
                                       JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id WHERE ar.replica_metadata_id = p.major_id)
                   END) COLLATE DATABASE_DEFAULT AS securable_name,
                   CASE WHEN p.class = 101 THEN (SELECT sp.type FROM sys.server_principals AS sp WHERE sp.principal_id = p.major_id) END AS principal_type
            FROM sys.server_permissions AS p
            LEFT JOIN sys.server_principals AS gp ON gp.principal_id = p.grantee_principal_id
            WHERE \(condition)
            ORDER BY p.class, securable_name, grantee, p.permission_name
            """
    }

    static func serverSecurable(from row: Admin.Row) -> SQLServerSecurable? {
        switch row.int("class") ?? -1 {
        case 100: return .server
        case 101:
            guard let name = row.text("securable_name") else { return nil }
            return row.trimmed("principal_type") == "R" ? .serverRole(name) : .login(name)
        case 105: return row.text("securable_name").map(SQLServerSecurable.endpoint)
        case 108: return row.text("securable_name").map(SQLServerSecurable.availabilityGroup)
        default: return nil
        }
    }

    static func permission(from row: Admin.Row, securable: SQLServerSecurable) -> SQLServerPermission? {
        guard let state = row.trimmed("state").flatMap(SQLServerPermissionState.init(rawValue:)), let grantee = row.text("grantee"),
              let name = row.trimmed("permission_name") else { return nil }
        return SQLServerPermission(securable: securable, column: row.text("column_name"), grantee: grantee, granteeKind: row.trimmed("grantee_type"),
                                   permission: name, state: state, grantor: row.text("grantor"))
    }

    // MARK: Built-in permissions

    static func builtinPermissionsQuery(className: String) -> String {
        """
        SELECT DISTINCT permission_name, covering_permission_name, parent_class_desc, parent_covering_permission_name
        FROM sys.fn_builtin_permissions(\(Admin.literal(className)))
        ORDER BY permission_name
        """
    }

    // MARK: Statements

    /// GRANT, DENY and REVOKE statements that take a securable’s permissions from `old` to `new`, one per changed cell:
    /// a cell is a grantee’s permission (on a column, when it names one). Taking back a permission that was granted
    /// with the grant option needs CASCADE (SQL Server refuses otherwise), which also takes it from whoever the grantee
    /// passed it to; going from With Grant to Grant takes back only the grant option.
    static func change(on securable: SQLServerSecurable, from old: [SQLServerPermission], to new: [SQLServerPermission]) -> SQLServerAdminChange {
        struct Cell: Hashable {
            var grantee: String
            var permission: String
            var column: String?
        }
        func cells(_ permissions: [SQLServerPermission]) -> [Cell: SQLServerPermissionState] {
            var map: [Cell: SQLServerPermissionState] = [:]
            for permission in permissions where permission.securable == securable {
                map[Cell(grantee: permission.grantee, permission: permission.permission.uppercased(), column: permission.column)] = permission.state
            }
            return map
        }
        let before = cells(old)
        let after = cells(new)
        let on = securable.onClause
        var revokes: [String] = []
        var grants: [String] = []
        let keys = Set(before.keys).union(after.keys).sorted { ($0.grantee, $0.permission, $0.column ?? "") < ($1.grantee, $1.permission, $1.column ?? "") }
        for cell in keys {
            let was = before[cell]
            let now = after[cell]
            guard was != now else { continue }
            let permission = cell.permission + (cell.column.map { " (\(Admin.quote($0)))" } ?? "")
            let grantee = Admin.quote(cell.grantee)
            let cascade = was == .grantWithGrantOption ? " CASCADE" : ""
            switch now {
            case nil:
                revokes.append("REVOKE \(permission)\(on) FROM \(grantee)\(cascade)")
            case .deny?:
                revokes.append("DENY \(permission)\(on) TO \(grantee)\(cascade)")
            case .grant?:
                if was == .grantWithGrantOption {
                    revokes.append("REVOKE GRANT OPTION FOR \(permission)\(on) FROM \(grantee) CASCADE")
                } else {
                    grants.append("GRANT \(permission)\(on) TO \(grantee)")
                }
            case .grantWithGrantOption?:
                grants.append("GRANT \(permission)\(on) TO \(grantee) WITH GRANT OPTION")
            }
        }
        var notes: [String] = []
        if before.values.contains(.grantWithGrantOption), revokes.contains(where: { $0.hasSuffix(" CASCADE") }) {
            notes.append("Taking back a permission that was granted with the grant option also takes it from anyone the grantee granted it to.")
        }
        return SQLServerAdminChange(batches: revokes + grants, database: securable.database ?? "master", notes: notes)
    }

    // MARK: Effective permissions

    /// The class `sys.fn_my_permissions` takes for a securable, and how it names it; nil for classes it doesn’t take.
    static func myPermissionsArguments(of securable: SQLServerSecurable) -> (name: String, className: String)? {
        switch securable {
        case .server: return ("NULL", "N'SERVER'")
        case .database: return ("NULL", "N'DATABASE'")
        case .object(let object), .type(let object), .xmlSchemaCollection(let object):
            return (Admin.literal(Admin.quote(object)), Admin.literal(securable.className))
        case .serverRole, .availabilityGroup, .fullTextStoplist, .searchPropertyList, .databaseScopedCredential:
            return nil
        default:
            return (Admin.literal(securable.displayName), Admin.literal(securable.className))
        }
    }

    /// The batch that reads effective permissions, as `principal` (EXECUTE AS … REVERT) or as the caller. EXECUTE AS
    /// takes the name as a constant or a variable, so a name one literal can’t hold goes in a variable declared first.
    static func effectivePermissionsBatch(on securable: SQLServerSecurable, for principal: SQLServerEffectivePrincipal?) -> String? {
        guard let arguments = myPermissionsArguments(of: securable) else { return nil }
        let select = """
            SELECT permission_name, subentity_name FROM sys.fn_my_permissions(\(arguments.name), \(arguments.className))
            ORDER BY CASE WHEN subentity_name = N'' THEN 0 ELSE 1 END, subentity_name, permission_name;
            """
        switch principal {
        case nil: return select
        case .login(let name)?: return TSQLVariables.declaring { "EXECUTE AS LOGIN = \($0.text(name));\n\(select)\nREVERT;" }
        case .user(let name)?: return TSQLVariables.declaring { "EXECUTE AS USER = \($0.text(name));\n\(select)\nREVERT;" }
        }
    }
}
