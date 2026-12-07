import Foundation

/// A provisioned cluster's workload management (WLM): its queues (service classes), how full they are, which queries
/// they hold, the rules that route queries to them and the rules that watch them.
///
/// The configuration is the cluster's parameter group's, so SQL only reads it: STV_WLM_SERVICE_CLASS_CONFIG,
/// STV_WLM_SERVICE_CLASS_STATE, STV_WLM_CLASSIFICATION_CONFIG and STV_WLM_QMR_CONFIG, which show their rows only to
/// superusers, and STV_WLM_QUERY_STATE, which shows a regular user their own queries (dg/cm-c-wlm-system-tables-and-views
/// .html). Serverless has none of them (`serverlessExplanation`, `RedshiftOpsServerlessWorkload`).
public enum RedshiftOpsWorkload {
    /// The queues as configured, by service class.
    public static let configSQL = "SELECT service_class, name, num_query_tasks, target_num_query_tasks, query_working_mem, "
        + "target_query_working_mem, max_execution_time, user_group_wild_card, query_group_wild_card, concurrency_scaling, query_priority "
        + "FROM stv_wlm_service_class_config ORDER BY service_class"

    /// How full each queue is, and what it has run since the cluster started.
    public static let stateSQL = "SELECT service_class, num_queued_queries, num_executing_queries, num_serviced_queries, num_executed_queries, "
        + "num_evicted_queries FROM stv_wlm_service_class_state ORDER BY service_class"

    /// The rules that send queries to each queue.
    public static let classificationSQL = "SELECT id, condition, action_service_class FROM stv_wlm_classification_config "
        + "ORDER BY action_service_class, id"

    /// The query monitoring rules on each queue.
    public static let rulesSQL = "SELECT service_class, rule_name, action, metric_name, metric_operator, metric_value, action_value "
        + "FROM stv_wlm_qmr_config ORDER BY service_class, rule_name"

    /// The queries WLM is tracking, queued and running.
    public static let queryStateSQL = "SELECT xid, task, query, service_class, slot_count, DATE_PART('epoch', wlm_start_time) AS start_epoch, "
        + "state, queue_time, exec_time, query_priority FROM stv_wlm_query_state ORDER BY service_class, wlm_start_time"

    /// What a service class is, by its number (dg/cm-c-wlm-system-tables-and-views.html).
    public enum Kind: Hashable, Sendable {
        /// 1–4: Redshift's own.
        case system
        /// 5: the superuser queue.
        case superuser
        /// 6–13: manual WLM's queues.
        case manual
        /// 14: short query acceleration.
        case shortQuery
        /// 15: Redshift's maintenance.
        case maintenance
        /// 100–107: automatic WLM's queues.
        case automatic
        case other

        public init(serviceClass: Int) {
            switch serviceClass {
            case 1...4: self = .system
            case 5: self = .superuser
            case 6...13: self = .manual
            case 14: self = .shortQuery
            case 15: self = .maintenance
            case 100...107: self = .automatic
            default: self = .other
            }
        }

        public var title: String {
            switch self {
            case .system: "System"
            case .superuser: "Superuser"
            case .manual: "Manual WLM"
            case .shortQuery: "Short Query Acceleration"
            case .maintenance: "Maintenance"
            case .automatic: "Automatic WLM"
            case .other: "Other"
            }
        }

        /// Redshift's own queues, which no user query goes to.
        public var isRedshiftsOwn: Bool { self == .system || self == .maintenance }
    }

    /// A queue.
    public struct Queue: Hashable, Sendable, Identifiable {
        public var serviceClass: Int
        public var name: String
        /// How many queries it runs at once; nil when automatic WLM decides.
        public var slots: Int?
        /// The slots the latest configuration change asked for; differs from `slots` while WLM moves to it.
        public var targetSlots: Int?
        /// Working memory per slot per node, in MB; nil when automatic WLM decides.
        public var memoryPerSlot: Int?
        /// How long a query may run, in milliseconds; nil for no limit.
        public var timeout: Int64?
        public var userGroupWildcard: Bool
        public var queryGroupWildcard: Bool
        /// on or off.
        public var concurrencyScaling: String
        public var priority: String
        /// The conditions that send queries here: "(query group: [reports])", "(user group: [etl])".
        public var conditions: [String]
        public var rules: [Rule]
        public var queued: Int?
        public var running: Int?
        /// Queries it has run, and evicted, since the cluster started.
        public var executed: Int?
        public var evicted: Int?
        public var queries: [QueuedQuery]

        public init(serviceClass: Int, name: String = "", slots: Int? = nil, targetSlots: Int? = nil, memoryPerSlot: Int? = nil, timeout: Int64? = nil,
                    userGroupWildcard: Bool = false, queryGroupWildcard: Bool = false, concurrencyScaling: String = "", priority: String = "",
                    conditions: [String] = [], rules: [Rule] = [], queued: Int? = nil, running: Int? = nil, executed: Int? = nil, evicted: Int? = nil,
                    queries: [QueuedQuery] = []) {
            self.serviceClass = serviceClass
            self.name = name
            self.slots = slots
            self.targetSlots = targetSlots
            self.memoryPerSlot = memoryPerSlot
            self.timeout = timeout
            self.userGroupWildcard = userGroupWildcard
            self.queryGroupWildcard = queryGroupWildcard
            self.concurrencyScaling = concurrencyScaling
            self.priority = priority
            self.conditions = conditions
            self.rules = rules
            self.queued = queued
            self.running = running
            self.executed = executed
            self.evicted = evicted
            self.queries = queries
        }

        public var id: Int { serviceClass }
        public var kind: Kind { Kind(serviceClass: serviceClass) }

        /// Its name, or its kind and number when the configuration couldn't be read.
        public var title: String {
            name.isEmpty ? "\(kind.title) queue \(serviceClass)" : name
        }

        /// Queries waiting and running now, as its state says, else as its tracked queries show.
        public var waitingCount: Int { queued ?? queries.filter(\.isWaiting).count }
        public var runningCount: Int { running ?? queries.filter(\.isRunning).count }
    }

    /// A query monitoring rule.
    public struct Rule: Hashable, Sendable {
        public var name: String
        /// log, hop, abort or change_query_priority.
        public var action: String
        public var metric: String
        /// >, = or <.
        public var comparison: String
        public var value: Double?
        /// The priority change_query_priority sets.
        public var actionValue: String

        public init(name: String, action: String, metric: String, comparison: String, value: Double?, actionValue: String = "") {
            self.name = name
            self.action = action
            self.metric = metric
            self.comparison = comparison
            self.value = value
            self.actionValue = actionValue
        }

        /// "query_execution_time > 120 → abort".
        public var summary: String {
            let number = value.map { $0 == $0.rounded() && abs($0) < 1e15 ? String(Int64($0)) : String($0) } ?? ""
            let then = actionValue.isEmpty ? action : action + " " + actionValue
            return "\(metric) \(comparison) \(number) → \(then)"
        }
    }

    /// A query WLM is tracking.
    public struct QueuedQuery: Hashable, Sendable, Identifiable {
        public var transactionID: Int64?
        /// WLM's own number for it, kept when it's restarted under a new query number.
        public var task: Int64?
        /// The cluster's query number (STL's numbering).
        public var clusterQueryID: Int64?
        public var serviceClass: Int?
        public var slotCount: Int?
        public var startTime: Date?
        /// Classified, Queued, QueuedWaiting, Running, Returning, Evicting, Evicted, Completed…
        public var state: String
        /// Microseconds.
        public var queueTime: Int64?
        public var executionTime: Int64?
        public var priority: String

        public init(transactionID: Int64? = nil, task: Int64? = nil, clusterQueryID: Int64? = nil, serviceClass: Int? = nil, slotCount: Int? = nil,
                    startTime: Date? = nil, state: String = "", queueTime: Int64? = nil, executionTime: Int64? = nil, priority: String = "") {
            self.transactionID = transactionID
            self.task = task
            self.clusterQueryID = clusterQueryID
            self.serviceClass = serviceClass
            self.slotCount = slotCount
            self.startTime = startTime
            self.state = state
            self.queueTime = queueTime
            self.executionTime = executionTime
            self.priority = priority
        }

        public var id: String { "\(task ?? 0)-\(clusterQueryID ?? 0)-\(transactionID ?? 0)" }

        public var isWaiting: Bool { ["classified", "queued", "queuedwaiting"].contains(state.lowercased()) }
        public var isRunning: Bool { ["running", "returning"].contains(state.lowercased()) }
        /// Finished, or canceled ("For the final state, check the results of STL_QUERY", dg/r_STV_WLM_QUERY_STATE.html).
        public var isDone: Bool { state.lowercased() == "completed" }

        /// The queries in a result of `queryStateSQL`.
        static func records(from result: RelationalResult) -> [QueuedQuery] {
            RedshiftOpsRows(result).all.map { row in
                let priority = row.name("query_priority").lowercased()
                return QueuedQuery(transactionID: row.int64("xid"), task: row.int64("task"), clusterQueryID: row.int64("query"),
                                   serviceClass: row.int("service_class"), slotCount: row.int("slot_count"), startTime: row.date("start_epoch"),
                                   state: row.name("state"), queueTime: row.int64("queue_time"), executionTime: row.int64("exec_time"),
                                   priority: priority == "n/a" ? "" : priority)
            }
        }
    }

    /// Whether the queues' configuration could be shown.
    public enum ConfigurationVisibility: Hashable, Sendable {
        case shown
        /// The configuration views show their rows only to superusers.
        case superuserOnly
        case failed(String)

        /// The sentence a tool shows about it; empty when it's shown.
        public var note: String {
            switch self {
            case .shown: ""
            case .superuserOnly: "Only a superuser can see the queues’ configuration and state, so only the queues your own queries are in are listed."
            case .failed(let said): "The queues’ configuration couldn’t be read: " + said
            }
        }
    }

    /// One read of the workload.
    public struct Snapshot: Hashable, Sendable {
        /// By service class.
        public var queues: [Queue]
        public var configurationVisibility: ConfigurationVisibility
        public var viewer: RedshiftOpsViewer
        public var readAt: Date
        public var problems: [String]

        public init(queues: [Queue] = [], configurationVisibility: ConfigurationVisibility = .shown, viewer: RedshiftOpsViewer = RedshiftOpsViewer(),
                    readAt: Date = Date(), problems: [String] = []) {
            self.queues = queues
            self.configurationVisibility = configurationVisibility
            self.viewer = viewer
            self.readAt = readAt
            self.problems = problems
        }

        /// Automatic WLM manages the queues: their slots are WLM's to decide, and they're numbered from 100.
        public var isAutomatic: Bool {
            queues.contains { $0.kind == .automatic }
        }

        /// The tracked queries may be only the signed-in user's own.
        public var queriesMayBeOwnOnly: Bool { !viewer.isSuperuser }
    }

    /// Reads the workload on one pooled connection to `database` (the session's default when it's empty). Throws when the
    /// queries WLM tracks can't be read; what else fails is named in the snapshot.
    public static func read(on session: any RelationalSession, viewer known: RedshiftOpsViewer? = nil, in database: String = "") async throws -> Snapshot {
        try await session.withConnection(to: RedshiftOpsSQL.database(database, on: session)) { connection in
            let viewer: RedshiftOpsViewer
            if let known {
                viewer = known
            } else {
                viewer = RedshiftOpsViewer.viewer(from: try await connection.query(RedshiftOpsViewer.sql))
            }
            let queries = QueuedQuery.records(from: try await connection.query(queryStateSQL))
            var problems: [String] = []
            var visibility = ConfigurationVisibility.shown
            var config = RelationalResult()
            do {
                config = try await connection.query(configSQL)
                if config.rows.isEmpty && !viewer.isSuperuser { visibility = .superuserOnly }
            } catch where RedshiftOpsSQL.isPermissionDenied(error) {
                visibility = .superuserOnly
            } catch {
                visibility = .failed(RedshiftOpsSQL.sentence(error))
            }
            // The rest shows to the same users as the configuration: read only when it showed.
            func attempt(_ sql: String, _ what: String) async -> RelationalResult {
                guard visibility == .shown else { return RelationalResult() }
                do {
                    return try await connection.query(sql)
                } catch {
                    problems.append("\(what) couldn’t be read: " + RedshiftOpsSQL.sentence(error))
                    return RelationalResult()
                }
            }
            let state = await attempt(stateSQL, "The queues’ state")
            let classification = await attempt(classificationSQL, "The rules that send queries to queues")
            let rules = await attempt(rulesSQL, "The query monitoring rules")
            return Snapshot(queues: Self.queues(config: config, state: state, classification: classification, rules: rules, queries: queries),
                            configurationVisibility: visibility, viewer: viewer, readAt: Date(), problems: problems)
        }
    }

    /// The queues from the configuration views' results, with the queries WLM tracks in each. Without a configuration,
    /// the queues are the ones the queries are in.
    static func queues(config: RelationalResult, state: RelationalResult, classification: RelationalResult, rules: RelationalResult,
                       queries: [QueuedQuery]) -> [Queue] {
        var queues: [Int: Queue] = [:]
        for row in RedshiftOpsRows(config).all {
            guard let id = row.int("service_class") else { continue }
            let slots = row.int("num_query_tasks")
            let memory = row.int("query_working_mem")
            let timeout = row.int64("max_execution_time")
            let priority = row.name("query_priority").lowercased()
            queues[id] = Queue(serviceClass: id, name: row.name("name"), slots: slots.flatMap { $0 < 0 ? nil : $0 },
                               targetSlots: row.int("target_num_query_tasks").flatMap { $0 < 0 ? nil : $0 },
                               memoryPerSlot: memory.flatMap { $0 < 0 ? nil : $0 }, timeout: timeout.flatMap { $0 > 0 ? $0 : nil },
                               userGroupWildcard: row.flag("user_group_wild_card") ?? false, queryGroupWildcard: row.flag("query_group_wild_card") ?? false,
                               concurrencyScaling: row.name("concurrency_scaling").lowercased(), priority: priority == "n/a" ? "" : priority)
        }
        for row in RedshiftOpsRows(state).all {
            guard let id = row.int("service_class") else { continue }
            var queue = queues[id] ?? Queue(serviceClass: id)
            queue.queued = row.int("num_queued_queries")
            queue.running = row.int("num_executing_queries")
            queue.executed = row.int("num_executed_queries")
            queue.evicted = row.int("num_evicted_queries")
            queues[id] = queue
        }
        for row in RedshiftOpsRows(classification).all {
            guard let id = row.int("action_service_class") ?? row.int("id") else { continue }
            let condition = row.name("condition")
            guard !condition.isEmpty else { continue }
            queues[id, default: Queue(serviceClass: id)].conditions.append(condition)
        }
        for row in RedshiftOpsRows(rules).all {
            guard let id = row.int("service_class") else { continue }
            queues[id, default: Queue(serviceClass: id)].rules.append(Rule(
                name: row.name("rule_name"), action: row.name("action"), metric: row.name("metric_name"), comparison: row.name("metric_operator"),
                value: row.raw("metric_value").flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }, actionValue: row.name("action_value")))
        }
        for query in queries {
            guard let id = query.serviceClass else { continue }
            queues[id, default: Queue(serviceClass: id)].queries.append(query)
        }
        return queues.values.sorted { $0.serviceClass < $1.serviceClass }
    }

    /// What a Serverless window says in place of the queues, a sentence each.
    public static let serverlessExplanation = [
        "Amazon Redshift Serverless sizes its own capacity, so it has no WLM service classes for SQL to show: its queries carry service class -1 in "
            + "SYS_QUERY_HISTORY.",
        "A workgroup can have query queues and query limits. They’re the workgroup’s settings (wlm_json_configuration, or its max_query_ limits), "
            + "which the AWS API reads and changes, not SQL.",
        "Serverless queues have no priorities, and their rules can only log or abort a query.",
        "SET query_group still sends a session’s queries to the queue whose query groups match it.",
    ]
}

/// A Serverless workgroup's query queues and query limits, read from its settings (`configParameters`, as AWS's
/// GetWorkgroup gives them): `wlm_json_configuration`, a JSON list of queues, or the `max_query_*` limits that apply to
/// the whole workgroup, and the workgroup's own `query_group` (mgmt/serverless-workgroup-query-queues.html,
/// mgmt/serverless-workgroup-query-limits.html). Shown read-only: they change through the AWS API.
public struct RedshiftOpsServerlessWorkload: Hashable, Sendable {
    public struct Queue: Hashable, Sendable, Identifiable {
        public var name: String
        public var userRoles: [String]
        public var queryGroups: [String]
        public var queryGroupWildcard: Bool
        public var userGroupWildcard: Bool
        public var rules: [Rule]

        public init(name: String, userRoles: [String] = [], queryGroups: [String] = [], queryGroupWildcard: Bool = false,
                    userGroupWildcard: Bool = false, rules: [Rule] = []) {
            self.name = name
            self.userRoles = userRoles
            self.queryGroups = queryGroups
            self.queryGroupWildcard = queryGroupWildcard
            self.userGroupWildcard = userGroupWildcard
            self.rules = rules
        }

        public var id: String { name }
    }

    public struct Rule: Hashable, Sendable {
        public var name: String
        /// Up to three, all of which must hold.
        public var predicates: [Predicate]
        /// log or abort.
        public var action: String

        public init(name: String, predicates: [Predicate] = [], action: String = "") {
            self.name = name
            self.predicates = predicates
            self.action = action
        }

        /// "query_execution_time > 60 and scan_row_count > 1000000 → abort".
        public var summary: String {
            predicates.map(\.summary).joined(separator: " and ") + (action.isEmpty ? "" : " → " + action)
        }
    }

    public struct Predicate: Hashable, Sendable {
        public var metric: String
        /// >, = or <.
        public var comparison: String
        public var value: String

        public init(metric: String, comparison: String, value: String) {
            self.metric = metric
            self.comparison = comparison
            self.value = value
        }

        public var summary: String { "\(metric) \(comparison) \(value)" }
    }

    /// A limit on every query in the workgroup.
    public struct Limit: Hashable, Sendable, Identifiable {
        /// max_query_execution_time, max_scan_row_count…
        public var key: String
        public var value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }

        public var id: String { key }

        /// "Query execution time (seconds)".
        public var title: String {
            RedshiftOpsServerlessWorkload.limitTitles[key] ?? key
        }
    }

    public var queues: [Queue]
    public var limits: [Limit]
    /// The workgroup's own query_group setting; empty for none.
    public var queryGroup: String
    /// Why the queues couldn't be read, in a sentence; empty when they could.
    public var problem: String

    public init(queues: [Queue] = [], limits: [Limit] = [], queryGroup: String = "", problem: String = "") {
        self.queues = queues
        self.limits = limits
        self.queryGroup = queryGroup
        self.problem = problem
    }

    /// The queues, limits and query group in a workgroup's settings.
    public init(parameters: [RedshiftAWSWorkgroup.Parameter]) {
        self.init()
        for parameter in parameters {
            let key = parameter.key.trimmingCharacters(in: .whitespaces).lowercased()
            let value = parameter.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if key == "wlm_json_configuration" {
                guard !value.isEmpty else { continue }
                if let queues = Self.queues(json: value) {
                    self.queues = queues
                } else {
                    problem = "The workgroup’s wlm_json_configuration setting isn’t a list of queues this can read."
                }
            } else if key == "query_group" {
                queryGroup = value
            } else if key.hasPrefix("max_"), !value.isEmpty {
                limits.append(Limit(key: key, value: value))
            }
        }
        limits.sort { $0.key < $1.key }
    }

    /// There's nothing configured: no queues, no limits.
    public var isEmpty: Bool { queues.isEmpty && limits.isEmpty }

    /// The queues in a `wlm_json_configuration` value; nil when it isn't JSON, or isn't a list of queues.
    static func queues(json: String) -> [Queue]? {
        guard let parsed = AWSJSONValue.parse(Data(json.utf8)) else { return nil }
        let items: [AWSJSONValue]
        switch parsed {
        case .array(let list): items = list
        case .object(let members):
            // A list kept under one key, should a console write it so.
            guard members.count == 1, case .array(let list)? = members.values.first else { return nil }
            items = list
        default: return nil
        }
        var queues: [Queue] = []
        for (index, item) in items.enumerated() {
            guard case .object = item else { return nil }
            let rules = item.array("rules").map { rule in
                Rule(name: rule.string("rule_name") ?? "",
                     predicates: rule.array("predicate").map { predicate in
                         Predicate(metric: predicate.string("metric_name") ?? "", comparison: predicate.string("operator") ?? "",
                                   value: predicate.string("value") ?? "")
                     },
                     action: rule.string("action") ?? "")
            }
            queues.append(Queue(name: item.string("name") ?? "Queue \(index + 1)", userRoles: item.strings("user_role"),
                                queryGroups: item.strings("query_group"), queryGroupWildcard: item.bool("query_group_wild_card") ?? false,
                                userGroupWildcard: item.bool("user_group_wild_card") ?? false, rules: rules))
        }
        return queues
    }

    /// What each limit is, by key (dg/cm-c-wlm-query-monitoring-rules.html).
    static let limitTitles = [
        "max_query_blocks_read": "Blocks read (1 MB blocks)",
        "max_scan_row_count": "Rows scanned",
        "max_query_execution_time": "Query execution time (seconds)",
        "max_query_queue_time": "Time in queue (seconds)",
        "max_query_temp_blocks_to_disk": "Memory written to disk (1 MB blocks)",
        "max_join_row_count": "Rows joined",
        "max_nested_loop_join_row_count": "Rows in a nested loop join",
        "max_query_cpu_time": "CPU time (seconds)",
        "max_query_cpu_usage_percent": "CPU usage (percent)",
        "max_return_row_count": "Rows returned",
    ]
}

/// A session's query group: the label `SET query_group TO '…'` puts on its statements in the query history, and on a
/// provisioned cluster the key WLM sends them to a queue by (Serverless's queues match on it too). It lasts until
/// `RESET query_group` or the session ends (dg/r_query_group.html, dg/cm-c-executing-queries.html).
public enum RedshiftOpsQueryGroup {
    public static func setSQL(_ label: String) -> String {
        "SET query_group TO " + RedshiftLiterals.string(label)
    }

    public static let resetSQL = "RESET query_group"

    public static let showSQL = "SHOW query_group"

    /// The label that sends a superuser's statements to the superuser queue on a provisioned cluster.
    public static let superuserLabel = "superuser"

    /// The statement that sets `label`, or resets the query group for an empty one.
    public static func statement(for label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? resetSQL : setSQL(trimmed)
    }

    /// The query group in a result of `showSQL`; empty when it's unset.
    public static func label(from result: RelationalResult) -> String {
        guard let value = result.rows.first?.first ?? nil else { return "" }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.lowercased() == "unset" ? "" : trimmed
    }

    /// Why a label can't be used, in a sentence; nil when it can.
    public static func problem(with label: String) -> String? {
        if label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "A query group is one line of text, without tabs."
        }
        return nil
    }

    /// What follows from setting `label`, a sentence each.
    public static func notes(for label: String, deployment: RedshiftDeployment, viewer: RedshiftOpsViewer?) -> [String] {
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return ["The session’s statements go back to having no query group."] }
        var notes = ["The session’s statements carry it as their label in the query history (query_label), until it’s reset or the session ends."]
        switch deployment {
        case .provisioned:
            notes.append("WLM sends them to the queue whose query groups match it, if one does.")
            if trimmed.lowercased() == superuserLabel {
                notes.append(viewer?.isSuperuser == true
                    ? "As a superuser, your statements run in the superuser queue: keep it for urgent work, such as canceling a query, then reset it."
                    : "Only a superuser’s statements run in the superuser queue.")
            }
        case .serverless:
            notes.append("A workgroup’s queues match on it, when the workgroup has queues.")
        }
        if trimmed.count > 30 {
            notes.append("STL_QUERY keeps its first 30 characters, and STV_INFLIGHT its first 15.")
        }
        return notes
    }
}
