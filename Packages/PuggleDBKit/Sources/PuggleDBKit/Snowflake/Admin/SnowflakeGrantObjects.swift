import Foundation

/// A kind of object Snowflake grants privileges on, in GRANT's words, with the privileges Snowflake's documentation
/// lists for it ("Access control privileges"). OWNERSHIP isn't among them: it's transferred (`GRANT OWNERSHIP`), never
/// granted beside others; ALL stands for the rest.
public struct SnowflakeGrantObjectType: Hashable, Sendable, Identifiable {
    /// Where objects of the kind live, which decides how they're named and whether future grants reach them.
    public enum Level: Hashable, Sendable {
        /// The account itself (global privileges: `ON ACCOUNT`).
        case account
        /// An object of the account: a warehouse, a database, a user, a role, an integration.
        case accountObject
        /// An object of a database: a schema, a database role.
        case database
        /// An object of a schema: a table, a view, a stage, a function.
        case schema
    }

    /// Tells two kinds apart that GRANT names alike (an internal and an external stage are both `STAGE`).
    public let id: String
    /// What GRANT, REVOKE and SHOW GRANTS ON call it: "TABLE", "MATERIALIZED VIEW", "FILE FORMAT"; "ACCOUNT" for global
    /// privileges.
    public let keyword: String
    /// Its plural, for `ON FUTURE … IN` and `ON ALL … IN`: "TABLES", "FILE FORMATS"; nil when future grants don't reach it.
    public let plural: String?
    public let level: Level
    /// How the tools name it: "Table", "File format".
    public let title: String
    /// The privileges it takes, without OWNERSHIP and ALL, in the documentation's order.
    public let privileges: [String]

    init(_ id: String, keyword: String? = nil, plural: String? = nil, level: Level, title: String, _ privileges: [String]) {
        self.id = id
        self.keyword = keyword ?? id
        self.plural = plural
        self.level = level
        self.title = title
        self.privileges = privileges
    }

    /// Whether its ownership can be transferred (everything but the account).
    public var hasOwner: Bool { level != .account }

    /// Whether future grants reach it: schemas in a database, and a schema's objects.
    public var takesFutureGrants: Bool { plural != nil }

    // MARK: The kinds

    public static let account = Self("ACCOUNT", level: .account, title: "Account", globalPrivileges)
    public static let warehouse = Self("WAREHOUSE", level: .accountObject, title: "Warehouse",
                                       ["APPLYBUDGET", "MANAGE ATTACHED TABLES", "MODIFY", "MONITOR", "OPERATE", "USAGE"])
    public static let database = Self("DATABASE", level: .accountObject, title: "Database", [
        "APPLYBUDGET", "CREATE DATABASE ROLE", "CREATE SCHEMA", "EXECUTE AUTO CLASSIFICATION", "IMPORTED PRIVILEGES", "MANAGE GRANTS", "MODIFY",
        "MONITOR", "REFERENCE_USAGE", "USAGE",
    ])
    public static let user = Self("USER", level: .accountObject, title: "User", ["IMPERSONATE", "MODIFY PROGRAMMATIC AUTHENTICATION METHODS", "MONITOR"])
    public static let role = Self("ROLE", level: .accountObject, title: "Role", [])
    public static let integration = Self("INTEGRATION", level: .accountObject, title: "Integration", ["USAGE", "USE_ANY_ROLE", "OPERATE", "MONITOR"])
    public static let resourceMonitor = Self("RESOURCE MONITOR", level: .accountObject, title: "Resource monitor", ["MODIFY", "MONITOR"])
    public static let computePool = Self("COMPUTE POOL", level: .accountObject, title: "Compute pool", ["APPLYBUDGET", "MODIFY", "MONITOR", "OPERATE", "USAGE"])
    public static let externalVolume = Self("EXTERNAL VOLUME", level: .accountObject, title: "External volume", ["USAGE"])
    public static let networkPolicy = Self("NETWORK POLICY", level: .accountObject, title: "Network policy", ["USAGE"])
    public static let failoverGroup = Self("FAILOVER GROUP", level: .accountObject, title: "Failover group", ["FAILOVER", "MODIFY", "MONITOR", "REPLICATE"])
    public static let replicationGroup = Self("REPLICATION GROUP", level: .accountObject, title: "Replication group", ["MODIFY", "MONITOR", "REPLICATE"])

    public static let schema = Self("SCHEMA", plural: "SCHEMAS", level: .database, title: "Schema", schemaPrivileges)
    public static let databaseRole = Self("DATABASE ROLE", level: .database, title: "Database role", [])

    public static let table = Self("TABLE", plural: "TABLES", level: .schema, title: "Table", [
        "SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "EVOLVE SCHEMA", "APPLYBUDGET", "SELECT ERROR TABLE",
    ])
    public static let dynamicTable = Self("DYNAMIC TABLE", plural: "DYNAMIC TABLES", level: .schema, title: "Dynamic table", ["SELECT", "MONITOR", "OPERATE"])
    public static let externalTable = Self("EXTERNAL TABLE", plural: "EXTERNAL TABLES", level: .schema, title: "External table", ["SELECT", "REFERENCES"])
    public static let icebergTable = Self("ICEBERG TABLE", plural: "ICEBERG TABLES", level: .schema, title: "Iceberg table", [
        "SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "APPLYBUDGET",
    ])
    public static let hybridTable = Self("HYBRID TABLE", keyword: "TABLE", level: .schema, title: "Hybrid table", [
        "SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "APPLYBUDGET",
    ])
    public static let eventTable = Self("EVENT TABLE", plural: "EVENT TABLES", level: .schema, title: "Event table", [
        "SELECT", "DELETE", "TRUNCATE", "REFERENCES", "APPLYBUDGET", "INGEST TELEMETRY",
    ])
    public static let view = Self("VIEW", plural: "VIEWS", level: .schema, title: "View", ["SELECT", "REFERENCES"])
    public static let materializedView = Self("MATERIALIZED VIEW", plural: "MATERIALIZED VIEWS", level: .schema, title: "Materialized view",
                                              ["SELECT", "REFERENCES", "APPLYBUDGET"])
    public static let semanticView = Self("SEMANTIC VIEW", plural: "SEMANTIC VIEWS", level: .schema, title: "Semantic view", ["SELECT", "REFERENCES", "MONITOR"])
    /// An internal stage: Snowflake keeps its files.
    public static let stage = Self("STAGE", plural: "STAGES", level: .schema, title: "Stage", ["READ", "WRITE"])
    /// An external stage: its files are in cloud storage.
    public static let externalStage = Self("EXTERNAL STAGE", keyword: "STAGE", plural: "STAGES", level: .schema, title: "External stage", ["USAGE"])
    public static let fileFormat = Self("FILE FORMAT", plural: "FILE FORMATS", level: .schema, title: "File format", ["USAGE"])
    public static let sequence = Self("SEQUENCE", plural: "SEQUENCES", level: .schema, title: "Sequence", ["USAGE"])
    public static let function = Self("FUNCTION", plural: "FUNCTIONS", level: .schema, title: "Function", ["USAGE"])
    public static let procedure = Self("PROCEDURE", plural: "PROCEDURES", level: .schema, title: "Procedure", ["USAGE"])
    public static let stream = Self("STREAM", plural: "STREAMS", level: .schema, title: "Stream", ["SELECT"])
    public static let task = Self("TASK", plural: "TASKS", level: .schema, title: "Task", ["APPLYBUDGET", "MONITOR", "OPERATE"])
    public static let pipe = Self("PIPE", plural: "PIPES", level: .schema, title: "Pipe", ["APPLYBUDGET", "MONITOR", "OPERATE"])
    public static let alert = Self("ALERT", plural: "ALERTS", level: .schema, title: "Alert", ["MONITOR", "OPERATE"])
    public static let secret = Self("SECRET", plural: "SECRETS", level: .schema, title: "Secret", ["READ", "USAGE", "MODIFY"])
    public static let tag = Self("TAG", plural: "TAGS", level: .schema, title: "Tag", ["APPLY", "READ"])
    public static let maskingPolicy = Self("MASKING POLICY", plural: "MASKING POLICIES", level: .schema, title: "Masking policy", ["APPLY"])
    public static let rowAccessPolicy = Self("ROW ACCESS POLICY", plural: "ROW ACCESS POLICIES", level: .schema, title: "Row access policy", ["APPLY"])
    public static let notebook = Self("NOTEBOOK", plural: "NOTEBOOKS", level: .schema, title: "Notebook", ["USAGE"])
    public static let streamlit = Self("STREAMLIT", plural: "STREAMLITS", level: .schema, title: "Streamlit app", ["USAGE"])
    public static let model = Self("MODEL", plural: "MODELS", level: .schema, title: "Model", ["USAGE"])

    /// Every kind, in the order the tools offer them.
    public static let all: [Self] = [
        account, warehouse, database, schema, table, dynamicTable, externalTable, icebergTable, hybridTable, eventTable, view, materializedView,
        semanticView, stage, externalStage, fileFormat, sequence, function, procedure, stream, task, pipe, alert, secret, tag, maskingPolicy,
        rowAccessPolicy, notebook, streamlit, model, user, role, databaseRole, integration, resourceMonitor, computePool, externalVolume,
        networkPolicy, failoverGroup, replicationGroup,
    ]

    /// The kinds future grants reach, in a schema (or in every schema of a database), as the Future Grants sheet offers
    /// them; schemas themselves only in a database.
    public static let futureKinds: [Self] = [
        schema, table, view, materializedView, dynamicTable, externalTable, icebergTable, eventTable, stage, fileFormat, sequence, function,
        procedure, stream, task, pipe, alert,
    ]

    /// The privileges future grants on a kind may give: a stage's are an internal one's and an external one's together.
    public var futurePrivileges: [String] {
        id == Self.stage.id ? ["USAGE", "READ", "WRITE"] : privileges
    }

    /// The kind SHOW GRANTS names (its `granted_on` or `grant_on`: "TABLE", "MATERIALIZED_VIEW", "DATABASE_ROLE"); nil for
    /// one the list doesn't have.
    public static func named(_ shown: String) -> Self? {
        let keyword = shown.replacingOccurrences(of: "_", with: " ").uppercased()
        return all.first { $0.keyword == keyword }
    }

    // MARK: Privileges

    /// The account's global privileges (`GRANT … ON ACCOUNT`), as the documentation lists them.
    static let globalPrivileges = [
        "APPLY AGGREGATION POLICY", "APPLY AUTHENTICATION POLICY", "APPLY BACKUP RETENTION LOCK", "APPLY CONTACT", "APPLY DATA MOVEMENT POLICY",
        "APPLY FEATURE POLICY", "APPLY JOIN POLICY", "APPLY MAINTENANCE POLICY", "APPLY MASKING POLICY", "APPLY PACKAGES POLICY", "APPLY PASSWORD POLICY",
        "APPLY PRIVACY POLICY", "APPLY PROJECTION POLICY", "APPLY ROW ACCESS POLICY", "APPLY SESSION POLICY", "APPLY SNAPSHOT RETENTION LOCK",
        "APPLY STORAGE LIFECYCLE POLICY", "APPLY TAG", "ATTACH POLICY", "AUDIT", "BIND SERVICE ENDPOINT", "CANCEL QUERY", "CREATE ACCOUNT",
        "CREATE APPLICATION", "CREATE APPLICATION PACKAGE", "CREATE COMPUTE POOL", "CREATE DATA CONNECTIVITY PROXY", "CREATE DATABASE",
        "CREATE EXTERNAL ACCESS INTEGRATION", "CREATE EXTERNAL VOLUME", "CREATE FAILOVER GROUP", "CREATE FEATURE POLICY", "CREATE GATEWAY",
        "CREATE INTEGRATION", "CREATE LISTING", "CREATE NETWORK POLICY", "CREATE NOTIFICATION INTEGRATION", "CREATE OPENFLOW DEPLOYMENT",
        "CREATE OPENFLOW RUNTIME INTEGRATION", "CREATE ORGANIZATION LISTING", "CREATE ORGANIZATION PROFILE", "CREATE ORGANIZATION USER",
        "CREATE ORGANIZATION USER GROUP", "CREATE PREVIEW APPLICATION", "CREATE REPLICATION GROUP", "CREATE ROLE", "CREATE SECURITY INTEGRATION",
        "CREATE SHARE", "CREATE STORAGE INTEGRATION", "CREATE USER", "CREATE WAREHOUSE", "EXECUTE ALERT", "EXECUTE AUTO CLASSIFICATION",
        "EXECUTE DATA METRIC FUNCTION", "EXECUTE MANAGED ALERT", "EXECUTE MANAGED TASK", "EXECUTE TASK", "IMPORT ORGANIZATION LISTING",
        "IMPORT ORGANIZATION USER GROUPS", "IMPORT SHARE", "MANAGE ACCOUNT SUPPORT CASES", "MANAGE ACCOUNTS", "MANAGE APPLICATION SPECIFICATIONS",
        "MANAGE CALLER GRANTS", "MANAGE CORTEX EXTENSION SECURITY SCAN", "MANAGE GRANTS", "MANAGE LISTING AUTO FULFILLMENT",
        "MANAGE METADATA CONNECTORS", "MANAGE ORGANIZATION ACCESS", "MANAGE ORGANIZATION CONTACTS", "MANAGE ORGANIZATION SUPPORT CASES",
        "MANAGE ORGANIZATION TERMS", "MANAGE ORGANIZATION USER GROUPS", "MANAGE ORGANIZATION USERS", "MANAGE SERVICE CALLER ACCESS",
        "MANAGE SHARE TARGET", "MANAGE USER SUPPORT CASES", "MANAGE WAREHOUSES", "MODIFY EVENT TABLE", "MODIFY LOG EVENT LEVEL", "MODIFY LOG LEVEL",
        "MODIFY METRIC LEVEL", "MODIFY SESSION LOG EVENT LEVEL", "MODIFY SESSION LOG LEVEL", "MODIFY SESSION METRIC LEVEL",
        "MODIFY SESSION TRACE LEVEL", "MODIFY TRACE LEVEL", "MONITOR", "MONITOR CORTEX EXTENSIONS", "MONITOR EXECUTION", "MONITOR ROLE",
        "MONITOR SECURITY", "MONITOR USAGE", "MONITOR USER", "OVERRIDE SHARE RESTRICTIONS", "PURCHASE DATA EXCHANGE LISTING", "READ SESSION",
        "READ UNREDACTED AI OBSERVABILITY EVENTS TABLE", "READ UNREDACTED ERROR TABLE", "REPLICATE", "RESOLVE ALL", "USE AI FUNCTIONS",
        "USE CORTEX TRAINING", "VIEW LINEAGE",
    ]

    /// A schema's privileges, as the documentation lists them.
    static let schemaPrivileges = [
        "USAGE", "MONITOR", "MODIFY", "APPLYBUDGET", "MANAGE GRANTS", "ADD SEARCH OPTIMIZATION", "EXECUTE AUTO CLASSIFICATION",
        "CREATE TABLE", "CREATE VIEW", "CREATE MATERIALIZED VIEW", "CREATE DYNAMIC TABLE", "CREATE EXTERNAL TABLE", "CREATE ICEBERG TABLE",
        "CREATE HYBRID TABLE", "CREATE EVENT TABLE", "CREATE INTERACTIVE TABLE", "CREATE SEMANTIC VIEW", "CREATE STAGE", "CREATE FILE FORMAT",
        "CREATE SEQUENCE", "CREATE FUNCTION", "CREATE PROCEDURE", "CREATE STREAM", "CREATE TASK", "CREATE PIPE", "CREATE ALERT", "CREATE SECRET",
        "CREATE TAG", "CREATE TYPE", "CREATE VARIABLE", "CREATE NETWORK RULE", "CREATE HTTP RULE", "CREATE MASKING POLICY",
        "CREATE ROW ACCESS POLICY", "CREATE SESSION POLICY", "CREATE PASSWORD POLICY", "CREATE AUTHENTICATION POLICY", "CREATE PACKAGES POLICY",
        "CREATE MAINTENANCE POLICY", "CREATE BACKUP POLICY", "CREATE BACKUP SET", "CREATE SNAPSHOT", "CREATE SNAPSHOT POLICY", "CREATE SNAPSHOT SET",
        "CREATE STORAGE LIFECYCLE POLICY", "CREATE DATA MOVEMENT POLICY", "CREATE DATA MOVEMENT RULE", "CREATE DATA METRIC FUNCTION",
        "CREATE RESTRICTED SESSION SCOPE", "CREATE CONTACT", "CREATE NOTEBOOK", "CREATE STREAMLIT", "CREATE WORKSPACE", "CREATE GIT REPOSITORY",
        "CREATE IMAGE REPOSITORY", "CREATE ARTIFACT REPOSITORY", "CREATE SERVICE", "CREATE SERVICE CLASS", "CREATE APPLICATION SERVICE",
        "CREATE MODEL", "CREATE MODEL MONITOR", "CREATE DATASET", "CREATE EXPERIMENT", "CREATE AGENT", "CREATE MCP SERVER",
        "CREATE CORTEX SEARCH SERVICE", "CREATE ONLINE FEATURE TABLE", "CREATE CODE BUNDLE", "CREATE DBT PROJECT", "CREATE DCM PROJECT",
        "CREATE METADATA CONNECTOR", "CREATE OPENFLOW CONNECTOR", "CREATE OPENFLOW RUNTIME", "CREATE ZEROCOPY CONNECTOR",
        "CREATE SNOWFLAKE.CORE.BUDGET", "CREATE SNOWFLAKE.DATA_PRIVACY.CLASSIFICATION_PROFILE", "CREATE SNOWFLAKE.DATA_PRIVACY.CUSTOM_CLASSIFIER",
        "CREATE SNOWFLAKE.ML.ANOMALY_DETECTION", "CREATE SNOWFLAKE.ML.CLASSIFICATION", "CREATE SNOWFLAKE.ML.FORECAST", "CREATE SNOWFLAKE.ML.TOP_INSIGHTS",
    ]
}

/// An object privileges are granted on, named as SQL writes it after its kind's keyword.
public struct SnowflakeGrantObject: Hashable, Sendable, Identifiable {
    public var type: SnowflakeGrantObjectType
    /// Its name as SQL writes it: `SHOP.PUBLIC.ORDERS`, `SHOP.PUBLIC.ADD_ONE(NUMBER)`, `"My Warehouse"`; empty for the
    /// account.
    public var sqlName: String
    /// Its name as the tools show it: "SHOP.PUBLIC.ORDERS", "ADD_ONE(NUMBER)"; "Account" for the account.
    public var displayName: String
    /// The database it's in (a database's own name), when it's in one.
    public var database: String?
    /// The schema it's in (a schema's own name), when it's in one.
    public var schema: String?

    public init(type: SnowflakeGrantObjectType, sqlName: String, displayName: String, database: String? = nil, schema: String? = nil) {
        self.type = type
        self.sqlName = sqlName
        self.displayName = displayName
        self.database = database
        self.schema = schema
    }

    public var id: String { type.id + ":" + sqlName }

    /// What GRANT names: `TABLE SHOP.PUBLIC.ORDERS`, or `ACCOUNT`.
    public var onClause: String {
        type.level == .account ? "ACCOUNT" : type.keyword + " " + sqlName
    }

    /// The account, for its global privileges.
    public static let account = Self(type: .account, sqlName: "", displayName: "Account")

    /// An object of the account (a warehouse, a database, a user, a role, an integration), by its name as Snowflake keeps it.
    public static func accountObject(_ type: SnowflakeGrantObjectType, _ name: String) -> Self {
        Self(type: type, sqlName: SnowflakeNames.quoted(name), displayName: name, database: type == .database ? name : nil)
    }

    public static func database(_ name: String) -> Self { accountObject(.database, name) }

    public static func schema(database: String, name: String) -> Self {
        Self(type: .schema, sqlName: SnowflakeNames.qualified([database, name]), displayName: database + "." + name, database: database, schema: name)
    }

    public static func databaseRole(database: String, name: String) -> Self {
        Self(type: .databaseRole, sqlName: SnowflakeNames.qualified([database, name]), displayName: database + "." + name, database: database)
    }

    /// An object of a schema (a table, a view, a stage…), by its names as Snowflake keeps them.
    public static func schemaObject(_ type: SnowflakeGrantObjectType, _ ref: RelationalObjectRef) -> Self {
        Self(type: type, sqlName: SnowflakeNames.qualified(ref), displayName: [ref.database, ref.schema, ref.name].joined(separator: "."), database: ref.database,
             schema: ref.schema)
    }

    /// A function or procedure: its name with its arguments' types, as GRANT tells overloads apart (`ADD_ONE(NUMBER)`).
    public static func routine(_ type: SnowflakeGrantObjectType, _ ref: RelationalObjectRef, argumentTypes: String) -> Self {
        Self(type: type, sqlName: SnowflakeNames.qualified(ref) + "(" + argumentTypes + ")",
             displayName: [ref.database, ref.schema, ref.name].joined(separator: ".") + "(" + argumentTypes + ")", database: ref.database, schema: ref.schema)
    }

    /// The object a grant SHOW GRANTS lists is on, from its kind and its name as SHOW writes them; nil when PuggleDB
    /// can't name it in SQL (a kind it doesn't know).
    public static func shown(kind: String, name: String) -> Self? {
        let upper = kind.uppercased()
        if upper == "ACCOUNT" { return .account }
        guard let type = SnowflakeGrantObjectType.named(upper) else { return nil }
        let parts = SnowflakeShownName.parts(name)
        if type == .function || type == .procedure, let routine = SnowflakeShownName.routine(name) {
            return Self(type: type, sqlName: routine.sql, displayName: routine.display, database: parts.first, schema: parts.count > 2 ? parts[1] : nil)
        }
        let sql = name.contains("\"") ? name : SnowflakeNames.qualified(parts)
        switch type.level {
        case .account, .accountObject:
            return Self(type: type, sqlName: sql, displayName: name, database: type == .database ? parts.first : nil)
        case .database:
            return Self(type: type, sqlName: sql, displayName: name, database: parts.first, schema: type == .schema ? parts.last : nil)
        case .schema:
            return Self(type: type, sqlName: sql, displayName: name, database: parts.first, schema: parts.count > 2 ? parts[1] : nil)
        }
    }
}

extension SnowflakeGrantObject {
    /// The object an explorer node stands for, as GRANT names it: a database, schema, table (of its kind), view, stage
    /// (internal or external), file format, sequence, stream, task, pipe, alert, function or procedure (with its argument
    /// types), warehouse, role or user. Nil for folders, columns, keys and indexes: their privileges are their table's.
    public init?(explorerNode node: RelationalExplorerNode) {
        guard let kind = SnowflakeExplorerKind(rawValue: node.kind) else { return nil }
        let name = node.values["name"] ?? node.title
        switch kind {
        case .database:
            guard let database = node.database else { return nil }
            self = .database(database)
        case .schema:
            guard let database = node.database, let schema = node.values["schema"] else { return nil }
            self = .schema(database: database, name: schema)
        case .warehouse: self = .accountObject(.warehouse, name)
        case .role: self = .accountObject(.role, name)
        case .user: self = .accountObject(.user, name)
        case .table:
            guard let ref = node.object else { return nil }
            let type: SnowflakeGrantObjectType = switch SnowflakeTableKind(rawValue: node.values["tableKind"] ?? "") {
            case .dynamic?: .dynamicTable
            case .external?: .externalTable
            case .iceberg?: .icebergTable
            case .hybrid?: .hybridTable
            case .event?: .eventTable
            default: .table
            }
            self = .schemaObject(type, ref)
        case .view:
            guard let ref = node.object else { return nil }
            if case .object(_, .materializedView)? = node.target { self = .schemaObject(.materializedView, ref) } else { self = .schemaObject(.view, ref) }
        case .function, .procedure:
            guard case .routine(let routine)? = node.target else { return nil }
            let ref = RelationalObjectRef(database: routine.database, schema: routine.schema, name: routine.name)
            self = .routine(kind == .procedure ? .procedure : .function, ref, argumentTypes: SnowflakeDDL.argumentTypes(routine.arguments))
        case .stage, .fileFormat, .sequence, .stream, .task, .pipe, .alert:
            let ref: RelationalObjectRef
            if let object = node.object {
                ref = object
            } else if case .other(_, let database?, let schema?, let name, _)? = node.target {
                ref = RelationalObjectRef(database: database, schema: schema, name: name)
            } else {
                return nil
            }
            let type: SnowflakeGrantObjectType = switch kind {
            case .stage: (node.values["type"] ?? "").uppercased().contains("EXTERNAL") ? .externalStage : .stage
            case .fileFormat: .fileFormat
            case .sequence: .sequence
            case .stream: .stream
            case .task: .task
            case .pipe: .pipe
            default: .alert
            }
            self = .schemaObject(type, ref)
        default:
            return nil
        }
    }
}

/// Names as SHOW GRANTS writes them: parts joined with dots, a part in double quotes when it needs them (`SHOP."My
/// Table"`), a function or procedure with its signature (`SHOP.PUBLIC."ADD_ONE(NUMBER):NUMBER(38,0)"`).
enum SnowflakeShownName {
    /// The parts of a dotted name, each as Snowflake keeps it (quotes taken off).
    static func parts(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quoted = false
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "\"" {
                let next = text.index(after: index)
                if quoted, next < text.endIndex, text[next] == "\"" {
                    current.append("\"")
                    index = text.index(after: next)
                    continue
                }
                quoted.toggle()
            } else if character == ".", !quoted {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
            index = text.index(after: index)
        }
        parts.append(current)
        return parts
    }

    /// A function's or procedure's name as GRANT takes it (`SHOP.PUBLIC.ADD_ONE(NUMBER)`) and as the tools show it, from
    /// SHOW GRANTS' `DB.SCHEMA."NAME(ARGUMENTS):RETURNS"`; nil when it isn't written so.
    static func routine(_ text: String) -> (sql: String, display: String)? {
        var parts = parts(text)
        guard parts.count >= 3, let last = parts.popLast(), let open = last.firstIndex(of: "(") else { return nil }
        let name = String(last[..<open])
        var depth = 0
        var close: String.Index?
        for index in last.indices[open...] {
            if last[index] == "(" { depth += 1 }
            if last[index] == ")" {
                depth -= 1
                if depth == 0 {
                    close = index
                    break
                }
            }
        }
        guard let close, !name.isEmpty else { return nil }
        let arguments = SnowflakeDDL.argumentTypes(String(last[last.index(after: open)..<close]))
        let sql = SnowflakeNames.qualified(parts + [name]) + "(" + arguments + ")"
        return (sql, (parts + [name]).joined(separator: ".") + "(" + arguments + ")")
    }
}
