import Foundation

// MARK: Audits

/// Where a server audit writes its records.
public enum SQLServerAuditDestination: Hashable, Sendable {
    /// Files in a folder on the server, rolled over at `maxSizeMB` (nil: no limit). `maxRolloverFiles` keeps that many
    /// before the oldest is reused; `maxFiles` instead stops at that many. Space is set aside up front with
    /// `reservesDiskSpace`.
    case file(folder: String, maxSizeMB: Int?, maxRolloverFiles: Int?, maxFiles: Int?, reservesDiskSpace: Bool)
    /// The Windows application or security event log.
    case applicationLog
    case securityLog
    /// Azure Blob storage (Managed Instance), kept `retentionDays` (nil: forever).
    case url(String, retentionDays: Int?)
    /// Azure Monitor (Managed Instance).
    case externalMonitor

    /// What a list shows: “File”, “Application log”.
    public var displayName: String {
        switch self {
        case .file: "File"
        case .applicationLog: "Application log"
        case .securityLog: "Security log"
        case .url: "Azure Blob storage"
        case .externalMonitor: "Azure Monitor"
        }
    }
}

/// What a server does when an audit can’t write its record.
public enum SQLServerAuditFailureAction: String, Hashable, Sendable, Codable, CaseIterable {
    /// Goes on without the record.
    case `continue` = "CONTINUE"
    /// Shuts the server down.
    case shutdown = "SHUTDOWN"
    /// Fails the statement that would have been recorded.
    case failOperation = "FAIL_OPERATION"
}

/// A server audit: where SQL Server Audit writes, and whether it’s on.
public struct SQLServerAudit: Hashable, Sendable, Identifiable {
    public var name: String
    public var auditID: Int
    /// The audit’s GUID, which its files are named after.
    public var guid: String?
    public var destination: SQLServerAuditDestination
    /// Milliseconds a record may wait before it’s written; 0 writes each one before the statement goes on.
    public var queueDelay: Int
    public var onFailure: SQLServerAuditFailureAction
    /// The filter (`WHERE server_principal_name <> N'svc'`), without WHERE; nil records everything.
    public var predicate: String?
    public var isEnabled: Bool
    /// What the server says it’s doing: “STARTED”, “RUNTIME_FAIL”…; nil when it isn’t running.
    public var status: String?
    public var statusTime: Date?
    /// The file it writes now.
    public var currentFile: String?
    public var created: Date?
    public var modified: Date?

    public var id: String { name }

    public init(name: String, auditID: Int = 0, guid: String? = nil, destination: SQLServerAuditDestination, queueDelay: Int = 1000,
                onFailure: SQLServerAuditFailureAction = .continue, predicate: String? = nil, isEnabled: Bool = false, status: String? = nil,
                statusTime: Date? = nil, currentFile: String? = nil, created: Date? = nil, modified: Date? = nil) {
        self.name = name
        self.auditID = auditID
        self.guid = guid
        self.destination = destination
        self.queueDelay = queueDelay
        self.onFailure = onFailure
        self.predicate = predicate
        self.isEnabled = isEnabled
        self.status = status
        self.statusTime = statusTime
        self.currentFile = currentFile
        self.created = created
        self.modified = modified
    }
}

/// What an audit specification records: an action group (`FAILED_LOGIN_GROUP`), or, in a database, an action on a
/// securable by a principal (`SELECT ON SCHEMA::[dbo] BY [public]`).
public struct SQLServerAuditAction: Hashable, Sendable, Identifiable {
    /// The group’s or the action’s name.
    public var name: String
    public var isGroup: Bool
    /// What a database action is on (a schema, an object, the database).
    public var securable: SQLServerSecurable?
    /// Whose actions are recorded: a user or role; `public` for everyone.
    public var principal: String?

    public var id: String { [name, securable?.displayName ?? "", principal ?? ""].joined(separator: "/") }

    public init(name: String, isGroup: Bool = true, securable: SQLServerSecurable? = nil, principal: String? = nil) {
        self.name = name
        self.isGroup = isGroup
        self.securable = securable
        self.principal = principal
    }

    /// The clause ADD and DROP take: `(FAILED_LOGIN_GROUP)`, `(SELECT ON SCHEMA::[dbo] BY [public])`.
    public var clause: String {
        guard !isGroup else { return "(\(name))" }
        var text = name
        if let securable { text += securable.onClause.isEmpty ? " ON DATABASE::\(SQLServerServerAdmin.quote(securable.displayName))" : securable.onClause }
        text += " BY " + SQLServerServerAdmin.quote(principal ?? "public")
        return "(\(text))"
    }
}

/// An audit specification: which actions an audit records, for the whole server or one database.
public struct SQLServerAuditSpecification: Hashable, Sendable, Identifiable {
    public var name: String
    /// The audit it writes to.
    public var audit: String?
    public var isEnabled: Bool
    /// Its database; nil for a server audit specification.
    public var database: String?
    public var actions: [SQLServerAuditAction]
    public var created: Date?
    public var modified: Date?

    public var id: String { (database ?? "") + "/" + name }

    public init(name: String, audit: String? = nil, isEnabled: Bool = false, database: String? = nil, actions: [SQLServerAuditAction] = [],
                created: Date? = nil, modified: Date? = nil) {
        self.name = name
        self.audit = audit
        self.isEnabled = isEnabled
        self.database = database
        self.actions = actions
        self.created = created
        self.modified = modified
    }
}

/// The action groups and actions audit specifications can name, from `sys.dm_audit_actions`.
public struct SQLServerAuditActionCatalog: Hashable, Sendable {
    /// Groups a server audit specification takes: `FAILED_LOGIN_GROUP`, `SERVER_ROLE_MEMBER_CHANGE_GROUP`…
    public var serverGroups: [String]
    /// Groups a database audit specification takes: `DATABASE_OBJECT_CHANGE_GROUP`, `SCHEMA_OBJECT_ACCESS_GROUP`…
    public var databaseGroups: [String]
    /// Actions on securables a database audit specification takes: `SELECT`, `INSERT`, `EXECUTE`…
    public var databaseActions: [String]

    public init(serverGroups: [String] = [], databaseGroups: [String] = [], databaseActions: [String] = []) {
        self.serverGroups = serverGroups
        self.databaseGroups = databaseGroups
        self.databaseActions = databaseActions
    }
}

/// One record an audit wrote.
public struct SQLServerAuditRecord: Hashable, Sendable, Identifiable {
    public var time: Date
    public var sequence: Int
    /// The action’s four-letter code (“LGIF”, “SL”) and name (“LOGIN FAILED”, “SELECT”).
    public var actionID: String
    public var action: String?
    public var succeeded: Bool
    public var sessionID: Int?
    public var serverPrincipal: String?
    public var databasePrincipal: String?
    public var database: String?
    public var schema: String?
    public var object: String?
    public var statement: String?
    public var clientAddress: String?
    public var application: String?
    public var file: String
    public var fileOffset: Int64

    public var id: String { "\(file)#\(fileOffset)#\(sequence)" }

    public init(time: Date, sequence: Int = 1, actionID: String, action: String? = nil, succeeded: Bool = true, sessionID: Int? = nil,
                serverPrincipal: String? = nil, databasePrincipal: String? = nil, database: String? = nil, schema: String? = nil, object: String? = nil,
                statement: String? = nil, clientAddress: String? = nil, application: String? = nil, file: String = "", fileOffset: Int64 = 0) {
        self.time = time
        self.sequence = sequence
        self.actionID = actionID
        self.action = action
        self.succeeded = succeeded
        self.sessionID = sessionID
        self.serverPrincipal = serverPrincipal
        self.databasePrincipal = databasePrincipal
        self.database = database
        self.schema = schema
        self.object = object
        self.statement = statement
        self.clientAddress = clientAddress
        self.application = application
        self.file = file
        self.fileOffset = fileOffset
    }
}

/// What to read of an audit’s records: a time range, a text to find, and how many, the newest first.
public struct SQLServerAuditLogQuery: Hashable, Sendable {
    public var since: Date?
    public var until: Date?
    /// Found in the statement, the object, or either principal (without regard to case).
    public var search: String?
    /// Only failed actions (a login that failed, a permission refused).
    public var failuresOnly: Bool
    public var limit: Int

    public init(since: Date? = nil, until: Date? = nil, search: String? = nil, failuresOnly: Bool = false, limit: Int = 500) {
        self.since = since
        self.until = until
        self.search = search
        self.failuresOnly = failuresOnly
        self.limit = limit
    }
}

// MARK: Reading and writing

/// Server audits and audit specifications: their queries, how their rows read, the statements that change them, and
/// reading what an audit wrote (`sys.fn_get_audit_file`).
enum SQLServerAuditStatements {
    typealias Admin = SQLServerServerAdmin

    static let auditsQuery = """
        SELECT a.audit_id, a.name, CONVERT(nvarchar(36), a.audit_guid) AS audit_guid, a.type, a.on_failure, a.queue_delay,
               CONVERT(int, a.is_state_enabled) AS is_enabled, a.predicate, f.log_file_path, f.max_file_size, f.max_rollover_files, f.max_files,
               CONVERT(int, f.reserve_disk_space) AS reserve_disk_space, s.status_desc, \(Admin.utcText(utc: "s.status_time")) AS status_time,
               s.audit_file_path, \(Admin.utcText(local: "a.create_date")) AS create_date, \(Admin.utcText(local: "a.modify_date")) AS modify_date
        FROM sys.server_audits AS a
        LEFT JOIN sys.server_file_audits AS f ON f.audit_id = a.audit_id
        LEFT JOIN sys.dm_server_audit_status AS s ON s.audit_id = a.audit_id
        ORDER BY a.name
        """

    static func audit(from row: Admin.Row) throws -> SQLServerAudit {
        let destination: SQLServerAuditDestination
        func limit(_ column: String) -> Int? {
            guard let value = row.int(column), value > 0, value < Int(Int32.max) else { return nil }
            return value
        }
        switch row.trimmed("type") {
        case "SL"?: destination = .securityLog
        case "AL"?: destination = .applicationLog
        case "UR"?: destination = .url(row.string("log_file_path"), retentionDays: nil)
        case "EM"?: destination = .externalMonitor
        default:
            destination = .file(folder: row.string("log_file_path"), maxSizeMB: limit("max_file_size"), maxRolloverFiles: limit("max_rollover_files"),
                                maxFiles: limit("max_files"), reservesDiskSpace: row.flag("reserve_disk_space"))
        }
        let failure: SQLServerAuditFailureAction
        switch row.int("on_failure") {
        case 1: failure = .shutdown
        case 2: failure = .failOperation
        default: failure = .continue
        }
        return SQLServerAudit(
            name: try row.required("name"), auditID: row.int("audit_id") ?? 0, guid: row.text("audit_guid"), destination: destination,
            queueDelay: row.int("queue_delay") ?? 1000, onFailure: failure, predicate: row.text("predicate").map(stripParentheses),
            isEnabled: row.flag("is_enabled"), status: row.trimmed("status_desc"), statusTime: row.date("status_time"), currentFile: row.text("audit_file_path"),
            created: row.date("create_date"), modified: row.date("modify_date"))
    }

    /// The catalog keeps a predicate in parentheses; the editor shows it without them.
    static func stripParentheses(_ predicate: String) -> String {
        var text = predicate.trimmingCharacters(in: .whitespaces)
        while text.unicodeScalars.first == "(", text.unicodeScalars.last == ")" {
            let inside = String(text.unicodeScalars.dropFirst().dropLast())
            guard balanced(inside) else { break }
            text = inside.trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    /// Parentheses outside quotes balance.
    private static func balanced(_ text: String) -> Bool {
        var depth = 0
        var quoted = false
        for scalar in text.unicodeScalars {
            if scalar == "'" { quoted.toggle() }
            guard !quoted else { continue }
            if scalar == "(" { depth += 1 }
            if scalar == ")" { depth -= 1 }
            if depth < 0 { return false }
        }
        return depth == 0
    }

    // MARK: Specifications

    static let serverSpecificationsQuery = """
        SELECT s.server_specification_id AS specification_id, s.name, a.name AS audit_name, CONVERT(int, s.is_state_enabled) AS is_enabled,
               \(Admin.utcText(local: "s.create_date")) AS create_date, \(Admin.utcText(local: "s.modify_date")) AS modify_date
        FROM sys.server_audit_specifications AS s
        LEFT JOIN sys.server_audits AS a ON a.audit_guid = s.audit_guid
        ORDER BY s.name;
        SELECT d.server_specification_id AS specification_id, d.audit_action_name
        FROM sys.server_audit_specification_details AS d
        ORDER BY d.server_specification_id, d.audit_action_name;
        """

    static let databaseSpecificationsQuery = """
        SELECT s.database_specification_id AS specification_id, s.name, a.name AS audit_name, CONVERT(int, s.is_state_enabled) AS is_enabled,
               \(Admin.utcText(local: "s.create_date")) AS create_date, \(Admin.utcText(local: "s.modify_date")) AS modify_date
        FROM sys.database_audit_specifications AS s
        LEFT JOIN sys.server_audits AS a ON a.audit_guid = s.audit_guid
        ORDER BY s.name;
        SELECT d.database_specification_id AS specification_id, d.audit_action_name, CONVERT(int, d.is_group) AS is_group, d.class_desc,
               USER_NAME(d.audited_principal_id) AS principal_name,
               CASE WHEN d.class_desc = N'OBJECT_OR_COLUMN' THEN OBJECT_SCHEMA_NAME(d.major_id) END AS schema_name,
               CASE d.class_desc WHEN N'OBJECT_OR_COLUMN' THEN OBJECT_NAME(d.major_id) WHEN N'SCHEMA' THEN SCHEMA_NAME(d.major_id)
                    WHEN N'DATABASE' THEN DB_NAME() END AS object_name, DB_NAME() AS database_name
        FROM sys.database_audit_specification_details AS d
        ORDER BY d.database_specification_id, d.audit_action_name;
        """

    static func specifications(from sets: [[Admin.Row]], database: String?) throws -> [SQLServerAuditSpecification] {
        guard sets.count >= 2 else { return [] }
        var actions: [Int: [SQLServerAuditAction]] = [:]
        for row in sets[1] {
            guard let id = row.int("specification_id"), let name = row.trimmed("audit_action_name") else { continue }
            let isGroup = database == nil || row.flag("is_group", otherwise: true)
            var securable: SQLServerSecurable?
            if !isGroup, let object = row.text("object_name") {
                let owner = row.string("database_name")
                switch row.trimmed("class_desc") {
                case "OBJECT_OR_COLUMN"?: securable = .object(RelationalObjectRef(database: owner, schema: row.string("schema_name"), name: object))
                case "SCHEMA"?: securable = .schema(database: owner, name: object)
                default: securable = .database(object)
                }
            }
            actions[id, default: []].append(SQLServerAuditAction(name: name, isGroup: isGroup, securable: securable,
                                                                 principal: isGroup ? nil : row.text("principal_name")))
        }
        return try sets[0].map { row in
            SQLServerAuditSpecification(name: try row.required("name"), audit: row.text("audit_name"), isEnabled: row.flag("is_enabled"), database: database,
                                        actions: actions[row.int("specification_id") ?? -1] ?? [], created: row.date("create_date"),
                                        modified: row.date("modify_date"))
        }
    }

    /// The actions and groups a specification can name (the view calls an action’s name `name`).
    static let actionCatalogQuery = """
        SELECT DISTINCT name AS action_name, class_desc, configuration_level FROM sys.dm_audit_actions
        WHERE configuration_level IN (N'Group', N'Action')
        ORDER BY action_name
        """

    static func actionCatalog(from rows: [Admin.Row]) -> SQLServerAuditActionCatalog {
        var catalog = SQLServerAuditActionCatalog()
        for row in rows {
            guard let name = row.trimmed("action_name") else { continue }
            let className = row.trimmed("class_desc") ?? ""
            switch row.trimmed("configuration_level") {
            case "Group"? where className == "SERVER": catalog.serverGroups.append(name)
            case "Group"? where className == "DATABASE": catalog.databaseGroups.append(name)
            case "Action"? where ["OBJECT", "SCHEMA", "DATABASE"].contains(className): catalog.databaseActions.append(name)
            default: break
            }
        }
        catalog.serverGroups = Admin.unique(catalog.serverGroups)
        catalog.databaseGroups = Admin.unique(catalog.databaseGroups)
        catalog.databaseActions = Admin.unique(catalog.databaseActions)
        return catalog
    }

    // MARK: Statements

    /// `TO FILE (…) WITH (…) WHERE …`: the part of CREATE and ALTER SERVER AUDIT after the name.
    static func definition(_ audit: SQLServerAudit) -> String {
        var text: String
        switch audit.destination {
        case .file(let folder, let maxSize, let rollover, let maxFiles, let reserves):
            var options = ["FILEPATH = " + Admin.literal(folder), "MAXSIZE = " + (maxSize.map { "\($0) MB" } ?? "UNLIMITED")]
            if let maxFiles {
                options.append("MAX_FILES = \(maxFiles)")
            } else {
                options.append("MAX_ROLLOVER_FILES = " + (rollover.map(String.init) ?? "UNLIMITED"))
            }
            options.append("RESERVE_DISK_SPACE = " + (reserves ? "ON" : "OFF"))
            text = "TO FILE (" + options.joined(separator: ", ") + ")"
        case .applicationLog: text = "TO APPLICATION_LOG"
        case .securityLog: text = "TO SECURITY_LOG"
        case .url(let path, let retention):
            text = "TO URL (PATH = " + Admin.literal(path) + (retention.map { ", RETENTION_DAYS = \($0)" } ?? "") + ")"
        case .externalMonitor: text = "TO EXTERNAL_MONITOR"
        }
        text += " WITH (QUEUE_DELAY = \(max(audit.queueDelay, 0)), ON_FAILURE = \(audit.onFailure.rawValue))"
        if let predicate = audit.predicate?.trimmingCharacters(in: .whitespaces), !predicate.isEmpty { text += " WHERE " + predicate }
        return text
    }

    static func problems(_ audit: SQLServerAudit, server: SQLServerServerInfo) -> [String] {
        var problems: [String] = []
        if server.isAzureSQLDatabase { return ["Azure SQL Database’s auditing is set up in Azure, not with T-SQL."] }
        if audit.name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Enter the audit’s name.") }
        switch audit.destination {
        case .file(let folder, let maxSize, _, _, _):
            if server.isManagedInstance { problems.append("Azure SQL Managed Instance writes audits only to Azure Blob storage or Azure Monitor.") }
            if folder.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Enter the folder on the server the audit writes its files to.") }
            if let problem = TSQLText.quotedOnlyProblem(folder, "The folder", takes: "an audit’s folder") { problems.append(problem) }
            if let maxSize, maxSize < 2 { problems.append("An audit file must be allowed at least 2 MB.") }
        case .applicationLog, .securityLog:
            if server.hostPlatform.lowercased() != "windows" || server.engineEdition.isCloud {
                problems.append("Only SQL Server on Windows writes audits to a Windows event log.")
            }
        case .url(let path, _):
            if !server.isManagedInstance { problems.append("Only Azure SQL Managed Instance writes audits to Azure.") }
            if let problem = TSQLText.quotedOnlyProblem(path, "The storage path", takes: "an audit’s storage path") { problems.append(problem) }
        case .externalMonitor:
            if !server.isManagedInstance { problems.append("Only Azure SQL Managed Instance writes audits to Azure.") }
        }
        if audit.queueDelay != 0 && audit.queueDelay < 1000 { problems.append("The queue delay is 0 (write each record at once) or at least 1,000 milliseconds.") }
        return problems
    }

    static func create(_ audit: SQLServerAudit) -> SQLServerAdminChange {
        let name = Admin.quote(audit.name)
        var batches = ["CREATE SERVER AUDIT \(name) " + definition(audit)]
        if audit.isEnabled { batches.append("ALTER SERVER AUDIT \(name) WITH (STATE = ON)") }
        var notes = ["A new audit records nothing until an audit specification names it."]
        if audit.onFailure == .shutdown { notes.append("If the audit can’t write a record, SQL Server shuts down.") }
        return SQLServerAdminChange(batches: batches, database: "master", notes: notes)
    }

    /// An audit is changed while it’s off, so the change turns it off first and back on after when it should be on.
    static func alter(_ audit: SQLServerAudit, to edited: SQLServerAudit) -> SQLServerAdminChange {
        var batches: [String] = []
        let oldName = Admin.quote(audit.name)
        let changed = definition(audit) != definition(edited)
        if audit.isEnabled && (changed || audit.name != edited.name || !edited.isEnabled) {
            batches.append("ALTER SERVER AUDIT \(oldName) WITH (STATE = OFF)")
        }
        if changed {
            batches.append("ALTER SERVER AUDIT \(oldName) " + definition(edited))
            // Leaving WHERE out keeps the old filter, so taking it away takes REMOVE WHERE.
            if (edited.predicate ?? "").trimmingCharacters(in: .whitespaces).isEmpty, !(audit.predicate ?? "").isEmpty {
                batches.append("ALTER SERVER AUDIT \(oldName) REMOVE WHERE")
            }
        }
        if audit.name != edited.name { batches.append("ALTER SERVER AUDIT \(oldName) MODIFY NAME = \(Admin.quote(edited.name))") }
        let name = Admin.quote(edited.name)
        if edited.isEnabled && (!audit.isEnabled || changed || audit.name != edited.name) {
            batches.append("ALTER SERVER AUDIT \(name) WITH (STATE = ON)")
        }
        return SQLServerAdminChange(batches: batches, database: "master")
    }

    static func drop(_ audit: SQLServerAudit) -> SQLServerAdminChange {
        let name = Admin.quote(audit.name)
        var batches: [String] = []
        if audit.isEnabled { batches.append("ALTER SERVER AUDIT \(name) WITH (STATE = OFF)") }
        batches.append("DROP SERVER AUDIT \(name)")
        return SQLServerAdminChange(batches: batches, database: "master",
                                    notes: ["The audit’s files stay on the server.", "Audit specifications that write to it stop recording."])
    }

    /// CREATE SERVER or DATABASE AUDIT SPECIFICATION with its actions, in `master` or its database.
    static func createSpecification(_ specification: SQLServerAuditSpecification) -> SQLServerAdminChange {
        let level = specification.database == nil ? "SERVER" : "DATABASE"
        var statement = "CREATE \(level) AUDIT SPECIFICATION \(Admin.quote(specification.name)) FOR SERVER AUDIT \(Admin.quote(specification.audit ?? ""))"
        let clauses = Admin.unique(specification.actions.map(\.clause))
        if !clauses.isEmpty { statement += " " + clauses.map { "ADD " + $0 }.joined(separator: ", ") }
        if specification.isEnabled { statement += " WITH (STATE = ON)" }
        return SQLServerAdminChange(batches: [statement], database: specification.database ?? "master")
    }

    /// The specification is turned off, its audit and actions changed (DROP for actions no longer there, ADD for new
    /// ones), then turned back on when it should be on. Its name can’t change.
    static func alterSpecification(_ old: SQLServerAuditSpecification, to new: SQLServerAuditSpecification) -> SQLServerAdminChange {
        let level = old.database == nil ? "SERVER" : "DATABASE"
        let name = Admin.quote(old.name)
        let before = Admin.unique(old.actions.map(\.clause))
        let after = Admin.unique(new.actions.map(\.clause))
        var parts: [String] = []
        if let audit = new.audit, audit != old.audit { parts.append("FOR SERVER AUDIT \(Admin.quote(audit))") }
        let edits = before.filter { !after.contains($0) }.map { "DROP " + $0 } + after.filter { !before.contains($0) }.map { "ADD " + $0 }
        if !edits.isEmpty { parts.append(edits.joined(separator: ", ")) }
        var batches: [String] = []
        let changes = !parts.isEmpty
        if old.isEnabled && (changes || !new.isEnabled) { batches.append("ALTER \(level) AUDIT SPECIFICATION \(name) WITH (STATE = OFF)") }
        if changes { batches.append("ALTER \(level) AUDIT SPECIFICATION \(name) " + parts.joined(separator: " ")) }
        if new.isEnabled && (!old.isEnabled || changes) { batches.append("ALTER \(level) AUDIT SPECIFICATION \(name) WITH (STATE = ON)") }
        return SQLServerAdminChange(batches: batches, database: old.database ?? "master")
    }

    static func dropSpecification(_ specification: SQLServerAuditSpecification) -> SQLServerAdminChange {
        let level = specification.database == nil ? "SERVER" : "DATABASE"
        let name = Admin.quote(specification.name)
        var batches: [String] = []
        if specification.isEnabled { batches.append("ALTER \(level) AUDIT SPECIFICATION \(name) WITH (STATE = OFF)") }
        batches.append("DROP \(level) AUDIT SPECIFICATION \(name)")
        return SQLServerAdminChange(batches: batches, database: specification.database ?? "master")
    }

    // MARK: Records

    /// The pattern of a file audit’s files: its folder, its name and `_*.sqlaudit`.
    static func filePattern(of audit: SQLServerAudit) -> String? {
        guard case .file(let folder, _, _, _, _) = audit.destination, !folder.isEmpty else { return nil }
        let separator: Unicode.Scalar = ScalarText.contains("\\", in: folder) && !ScalarText.contains("/", in: folder) ? "\\" : "/"
        let path = folder.unicodeScalars.last == separator ? folder : folder + String(separator)
        return path + audit.name + "_*.sqlaudit"
    }

    /// The newest records first, with the action’s name from `sys.dm_audit_actions`. A file audit’s pattern can match
    /// another audit whose name starts the same way, so with a GUID only that audit’s files count.
    static func recordsQuery(pattern: String, guid: String?, query: SQLServerAuditLogQuery) -> String {
        var conditions: [String] = []
        if let since = query.since { conditions.append("f.event_time >= \(Admin.utcLiteral(since))") }
        if let until = query.until { conditions.append("f.event_time <= \(Admin.utcLiteral(until))") }
        if query.failuresOnly { conditions.append("f.succeeded = 0") }
        if let search = query.search?.trimmingCharacters(in: .whitespaces), !search.isEmpty {
            let like = Admin.literal("%" + SQLServerCatalogText.likeEscaped(search) + "%")
            conditions.append("""
                (f.statement LIKE \(like) ESCAPE N'\\' OR f.object_name LIKE \(like) ESCAPE N'\\' OR f.server_principal_name LIKE \(like) ESCAPE N'\\' \
                OR f.database_principal_name LIKE \(like) ESCAPE N'\\')
                """)
        }
        if let guid, UUID(uuidString: guid) != nil { conditions.append("UPPER(f.file_name) LIKE N'%\(guid.uppercased())%'") }
        return """
            SELECT TOP (\(max(query.limit, 1))) \(Admin.utcText(utc: "f.event_time")) AS event_time, f.sequence_number, f.action_id, aa.action_name,
                   CONVERT(int, f.succeeded) AS succeeded, f.session_id, f.server_principal_name, f.database_principal_name, f.database_name,
                   f.schema_name, f.object_name, f.statement, f.client_ip, f.application_name, f.file_name, f.audit_file_offset
            FROM sys.fn_get_audit_file(\(Admin.literal(pattern)), DEFAULT, DEFAULT) AS f
            OUTER APPLY (SELECT TOP (1) a.name AS action_name FROM sys.dm_audit_actions AS a WHERE a.action_id = f.action_id) AS aa
            \(conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND "))
            ORDER BY f.event_time DESC, f.sequence_number DESC
            """
    }

    static func record(from row: Admin.Row) -> SQLServerAuditRecord? {
        guard let time = row.date("event_time") else { return nil }
        return SQLServerAuditRecord(
            time: time, sequence: row.int("sequence_number") ?? 1, actionID: row.trimmed("action_id") ?? "", action: row.trimmed("action_name"),
            succeeded: row.flag("succeeded", otherwise: true), sessionID: row.int("session_id"), serverPrincipal: row.text("server_principal_name"),
            databasePrincipal: row.text("database_principal_name"), database: row.text("database_name"), schema: row.text("schema_name"),
            object: row.text("object_name"), statement: row.text("statement"), clientAddress: row.trimmed("client_ip"),
            application: row.text("application_name"), file: row.string("file_name"), fileOffset: row.int64("audit_file_offset") ?? 0)
    }
}
