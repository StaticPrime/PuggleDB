import Foundation

// MARK: Replication

/// One replication channel of a replica (`SHOW REPLICA STATUS`, or `SHOW SLAVE STATUS` before MySQL 8.0.22): the
/// source it reads from, whether its threads run, how far behind it is, and its last errors.
public struct MySQLReplicaChannel: Hashable, Sendable, Identifiable {
    /// The channel’s name; empty for the default channel.
    public var channel: String
    public var sourceHost: String?
    public var sourcePort: Int?
    public var sourceUser: String?
    /// Whether the receiver (I/O) thread runs: “Yes”, “No” or “Connecting”.
    public var receiverRunning: String
    /// Whether the applier (SQL) thread runs: “Yes” or “No”.
    public var applierRunning: String
    /// Seconds behind the source; nil when the applier isn’t running.
    public var secondsBehindSource: Int?
    public var lastReceiverErrorNumber: Int?
    public var lastReceiverError: String?
    public var lastReceiverErrorTime: String?
    public var lastApplierErrorNumber: Int?
    public var lastApplierError: String?
    public var lastApplierErrorTime: String?
    /// The source’s binary log file and position the receiver has read to, and those the applier has done.
    public var sourceLogFile: String?
    public var readSourceLogPosition: UInt64?
    public var appliedSourceLogFile: String?
    public var appliedSourceLogPosition: UInt64?
    public var relayLogFile: String?
    public var relayLogPosition: UInt64?
    public var retrievedGTIDSet: String?
    public var executedGTIDSet: String?
    /// The replica finds its position by GTIDs (`SOURCE_AUTO_POSITION`).
    public var usesAutoPosition: Bool
    /// Seconds the replica deliberately stays behind, and those left of the current delay.
    public var delay: Int
    public var remainingDelay: Int?
    /// What each thread is doing, in MySQL’s words.
    public var receiverState: String?
    public var applierState: String?
    /// Every column as the server wrote it, by name.
    public var values: [String: String]

    public init(channel: String = "", sourceHost: String? = nil, sourcePort: Int? = nil, sourceUser: String? = nil, receiverRunning: String = "No",
                applierRunning: String = "No", secondsBehindSource: Int? = nil, lastReceiverErrorNumber: Int? = nil, lastReceiverError: String? = nil,
                lastReceiverErrorTime: String? = nil, lastApplierErrorNumber: Int? = nil, lastApplierError: String? = nil, lastApplierErrorTime: String? = nil,
                sourceLogFile: String? = nil, readSourceLogPosition: UInt64? = nil, appliedSourceLogFile: String? = nil, appliedSourceLogPosition: UInt64? = nil,
                relayLogFile: String? = nil, relayLogPosition: UInt64? = nil, retrievedGTIDSet: String? = nil, executedGTIDSet: String? = nil,
                usesAutoPosition: Bool = false, delay: Int = 0, remainingDelay: Int? = nil, receiverState: String? = nil, applierState: String? = nil,
                values: [String: String] = [:]) {
        self.channel = channel
        self.sourceHost = sourceHost
        self.sourcePort = sourcePort
        self.sourceUser = sourceUser
        self.receiverRunning = receiverRunning
        self.applierRunning = applierRunning
        self.secondsBehindSource = secondsBehindSource
        self.lastReceiverErrorNumber = lastReceiverErrorNumber
        self.lastReceiverError = lastReceiverError
        self.lastReceiverErrorTime = lastReceiverErrorTime
        self.lastApplierErrorNumber = lastApplierErrorNumber
        self.lastApplierError = lastApplierError
        self.lastApplierErrorTime = lastApplierErrorTime
        self.sourceLogFile = sourceLogFile
        self.readSourceLogPosition = readSourceLogPosition
        self.appliedSourceLogFile = appliedSourceLogFile
        self.appliedSourceLogPosition = appliedSourceLogPosition
        self.relayLogFile = relayLogFile
        self.relayLogPosition = relayLogPosition
        self.retrievedGTIDSet = retrievedGTIDSet
        self.executedGTIDSet = executedGTIDSet
        self.usesAutoPosition = usesAutoPosition
        self.delay = delay
        self.remainingDelay = remainingDelay
        self.receiverState = receiverState
        self.applierState = applierState
        self.values = values
    }

    public var id: String { channel }

    /// Both threads run.
    public var isRunning: Bool { receiverRunning == "Yes" && applierRunning == "Yes" }

    /// A thread stopped with an error.
    public var hasError: Bool { (lastReceiverErrorNumber ?? 0) != 0 || (lastApplierErrorNumber ?? 0) != 0 }
}

/// The binary log: whether it’s on, how it’s written and kept, and where it is now.
public struct MySQLBinaryLogStatus: Hashable, Sendable {
    /// `log_bin`: the server writes a binary log (on Amazon Aurora, only when the cluster’s `binlog_format` isn’t OFF).
    public var isOn: Bool
    /// `binlog_format`: “ROW”, “STATEMENT” or “MIXED”.
    public var format: String?
    /// `gtid_mode` and `enforce_gtid_consistency`.
    public var gtidMode: String?
    public var enforcesGTIDConsistency: String?
    /// `binlog_expire_logs_seconds`: how long the server keeps binary logs (Amazon Aurora uses its own retention
    /// instead: `AuroraConfigurationSetting`).
    public var expireSeconds: Int?
    public var serverID: UInt64?
    public var serverUUID: String?
    /// The file being written and the position in it, with the GTIDs executed so far.
    public var currentFile: String?
    public var currentPosition: UInt64?
    public var executedGTIDSet: String?

    public init(isOn: Bool = false, format: String? = nil, gtidMode: String? = nil, enforcesGTIDConsistency: String? = nil, expireSeconds: Int? = nil,
                serverID: UInt64? = nil, serverUUID: String? = nil, currentFile: String? = nil, currentPosition: UInt64? = nil, executedGTIDSet: String? = nil) {
        self.isOn = isOn
        self.format = format
        self.gtidMode = gtidMode
        self.enforcesGTIDConsistency = enforcesGTIDConsistency
        self.expireSeconds = expireSeconds
        self.serverID = serverID
        self.serverUUID = serverUUID
        self.currentFile = currentFile
        self.currentPosition = currentPosition
        self.executedGTIDSet = executedGTIDSet
    }
}

/// A binary log file the server keeps (`SHOW BINARY LOGS`).
public struct MySQLBinaryLogFile: Hashable, Sendable, Identifiable {
    public var name: String
    public var sizeBytes: Int64
    /// Whether it’s encrypted (MySQL 8.0.14 and later); nil before.
    public var isEncrypted: Bool?

    public init(name: String, sizeBytes: Int64, isEncrypted: Bool? = nil) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.isEncrypted = isEncrypted
    }

    public var id: String { name }
}

/// One of Amazon Aurora’s own settings (`CALL mysql.rds_show_configuration`), such as “binlog retention hours”.
public struct AuroraConfigurationSetting: Hashable, Sendable, Identifiable {
    public var name: String
    /// Its value; nil for NULL (for binlog retention: Aurora’s default, which cleans binary logs up lazily).
    public var value: String?
    public var summary: String?

    public init(name: String, value: String? = nil, summary: String? = nil) {
        self.name = name
        self.value = value
        self.summary = summary
    }

    public var id: String { name }

    /// The name of the binary log retention setting.
    public static let binlogRetentionHours = "binlog retention hours"
}

/// Replication: a replica’s channels, the binary log’s status and files, and on Amazon Aurora its binary log retention
/// (`mysql.rds_show_configuration`, set with `mysql.rds_set_configuration`). Statements are chosen by version: MySQL
/// 8.0.22 and later (Aurora MySQL 3 and 8.4) say REPLICA and SOURCE, and 8.4 refuses the old words. Aurora’s own
/// readers aren’t replicas in this sense; the cluster’s topology lists them. Binary logs live only on Aurora’s writer.
public enum MySQLReplication {
    typealias Admin = MySQLServerAdmin

    // MARK: Replicas

    /// The replica’s channels; empty when the server isn’t a replica. Needs REPLICATION CLIENT (Amazon Aurora’s master
    /// user has it).
    public static func replicaChannels(session: any MySQLSession) async throws -> [MySQLReplicaChannel] {
        let server = session.server
        if server.isMariaDB { return try await MariaDBReplication.replicaChannels(session: session) }
        let rows = try await Admin.rows(server.usesReplicaTerminology ? "SHOW REPLICA STATUS" : "SHOW SLAVE STATUS", session: session,
                                        refusal: Admin.refusal("Reading replication status", needs: "REPLICATION CLIENT"))
        return rows.map(channel(from:))
    }

    /// A channel from a row of SHOW REPLICA STATUS, or of SHOW SLAVE STATUS (whose columns say Master and Slave).
    static func channel(from row: Admin.Row) -> MySQLReplicaChannel {
        func text(_ name: String, _ old: String) -> String? {
            let value = row.text(name) ?? row.text(old)
            return value.flatMap { $0.isEmpty ? nil : $0 }
        }
        return MySQLReplicaChannel(channel: row.string("Channel_Name"), sourceHost: text("Source_Host", "Master_Host"),
                                   sourcePort: text("Source_Port", "Master_Port").flatMap { Int($0) }, sourceUser: text("Source_User", "Master_User"),
                                   receiverRunning: text("Replica_IO_Running", "Slave_IO_Running") ?? "No",
                                   applierRunning: text("Replica_SQL_Running", "Slave_SQL_Running") ?? "No",
                                   secondsBehindSource: text("Seconds_Behind_Source", "Seconds_Behind_Master").flatMap { Int($0) },
                                   lastReceiverErrorNumber: row.int("Last_IO_Errno"), lastReceiverError: row.trimmed("Last_IO_Error"),
                                   lastReceiverErrorTime: row.trimmed("Last_IO_Error_Timestamp"), lastApplierErrorNumber: row.int("Last_SQL_Errno"),
                                   lastApplierError: row.trimmed("Last_SQL_Error"), lastApplierErrorTime: row.trimmed("Last_SQL_Error_Timestamp"),
                                   sourceLogFile: text("Source_Log_File", "Master_Log_File"),
                                   readSourceLogPosition: text("Read_Source_Log_Pos", "Read_Master_Log_Pos").flatMap { UInt64($0) },
                                   appliedSourceLogFile: text("Relay_Source_Log_File", "Relay_Master_Log_File"),
                                   appliedSourceLogPosition: text("Exec_Source_Log_Pos", "Exec_Master_Log_Pos").flatMap { UInt64($0) },
                                   relayLogFile: row.trimmed("Relay_Log_File"), relayLogPosition: row.uint64("Relay_Log_Pos"),
                                   retrievedGTIDSet: row.trimmed("Retrieved_Gtid_Set"), executedGTIDSet: row.trimmed("Executed_Gtid_Set"),
                                   usesAutoPosition: row.flag("Auto_Position"), delay: row.int("SQL_Delay") ?? 0, remainingDelay: row.int("SQL_Remaining_Delay"),
                                   receiverState: text("Replica_IO_State", "Slave_IO_State"),
                                   applierState: text("Replica_SQL_Running_State", "Slave_SQL_Running_State"), values: row.dictionary)
    }

    // MARK: Binary logs

    /// Why binary logs can’t be read here (an Amazon Aurora reader, which has none), or nil when they can.
    public static func binaryLogsUnavailableReason(server: MySQLServerInfo) -> String? {
        server.isAurora && server.innoDBReadOnly
            ? "Binary logs live on the cluster’s writer, and this is an Amazon Aurora reader. Connect to the cluster’s writer endpoint to see them." : nil
    }

    /// Whether the binary log is on, its format, GTID settings, retention, and the file and position being written
    /// (`SHOW BINARY LOG STATUS` from MySQL 8.2, `SHOW MASTER STATUS` before).
    public static func binaryLogStatus(session: any MySQLSession) async throws -> MySQLBinaryLogStatus {
        let server = session.server
        if server.isMariaDB { return try await MariaDBReplication.binaryLogStatus(session: session) }
        let settings = try await Admin.rows("""
            SELECT @@log_bin AS log_bin, @@binlog_format AS binlog_format, @@gtid_mode AS gtid_mode, @@enforce_gtid_consistency AS enforce_gtid,
            @@binlog_expire_logs_seconds AS expire_seconds, @@server_id AS server_id, @@server_uuid AS server_uuid
            """, session: session).first
        var status = MySQLBinaryLogStatus(isOn: settings?.flag("log_bin") ?? false, format: settings?.text("binlog_format"), gtidMode: settings?.text("gtid_mode"),
                                          enforcesGTIDConsistency: settings?.text("enforce_gtid"), expireSeconds: settings?.int("expire_seconds"),
                                          serverID: settings?.uint64("server_id"), serverUUID: settings?.text("server_uuid"))
        guard status.isOn, binaryLogsUnavailableReason(server: server) == nil else { return status }
        let position = try await Admin.rows(server.isAtLeast(8, 2) ? "SHOW BINARY LOG STATUS" : "SHOW MASTER STATUS", session: session,
                                            refusal: Admin.refusal("Reading the binary log’s position", needs: "REPLICATION CLIENT")).first
        status.currentFile = position?.trimmed("File")
        status.currentPosition = position?.uint64("Position")
        status.executedGTIDSet = position?.trimmed("Executed_Gtid_Set")
        return status
    }

    /// The binary log files the server keeps, oldest first; empty when binary logging is off.
    public static func binaryLogs(session: any MySQLSession) async throws -> [MySQLBinaryLogFile] {
        try Admin.require(binaryLogsUnavailableReason(server: session.server))
        do {
            let rows = try await Admin.rows("SHOW BINARY LOGS", session: session, refusal: Admin.refusal("Listing binary logs", needs: session.server.isMariaDB ? "BINLOG MONITOR" : "REPLICATION CLIENT"))
            return rows.map { row in
                MySQLBinaryLogFile(name: row.string("Log_name"), sizeBytes: row.int64("File_size") ?? 0, isEncrypted: row.optionalFlag("Encrypted"))
            }
        } catch let error as any RelationalServerError where error.serverMessage.number == 1381 {
            return []
        }
    }

    // MARK: Amazon Aurora

    /// Amazon Aurora’s own settings (`CALL mysql.rds_show_configuration`): binary log retention among them. Throws a
    /// sentence on servers that aren’t Aurora.
    public static func auroraConfiguration(session: any MySQLSession) async throws -> [AuroraConfigurationSetting] {
        try Admin.require(session.server.isMariaDB ? MariaDBReplication.retentionRefusal : nil)
        try Admin.require(session.server.isAurora ? nil : "mysql.rds_show_configuration is Amazon Aurora’s; this MySQL server doesn’t have it.")
        do {
            let rows = try await Admin.rows("CALL mysql.rds_show_configuration", session: session,
                                            refusal: Admin.refusal("Reading Amazon Aurora’s settings", needs: "EXECUTE on mysql.rds_show_configuration"))
            return rows.map { row in
                AuroraConfigurationSetting(name: row.string("name"), value: row.text("value"), summary: row.trimmed("description"))
            }
        } catch let error as any RelationalServerError where error.serverMessage.number == Admin.missingProcedureError {
            throw DatabaseError.configuration(message: "This server doesn’t have mysql.rds_show_configuration, so Amazon Aurora’s binary log retention can’t be read.")
        }
    }

    /// The binary log retention in hours from Aurora’s settings; nil when it’s Aurora’s default (NULL).
    public static func binlogRetentionHours(in settings: [AuroraConfigurationSetting]) -> Int? {
        settings.first { $0.name == AuroraConfigurationSetting.binlogRetentionHours }?.value.flatMap { Int($0) }
    }

    /// `CALL mysql.rds_set_configuration('binlog retention hours', n)`: how long Amazon Aurora keeps binary logs, from 1
    /// to 2,160 hours (90 days); nil goes back to Aurora’s default (NULL), which cleans them up lazily. Refused on
    /// other servers.
    public static func setBinlogRetention(hours: Int?, server: MySQLServerInfo) -> MySQLServerAdminChange {
        var change = MySQLServerAdminChange(statements: ["CALL mysql.rds_set_configuration('\(AuroraConfigurationSetting.binlogRetentionHours)', \(hours.map(String.init) ?? "NULL"))"],
                                      notes: [hours.map { "Amazon Aurora keeps binary logs for \($0) hours; they use the cluster’s storage meanwhile." }
                                          ?? "Amazon Aurora goes back to cleaning binary logs up when it can, usually within a day."],
                                      privilegeAdvice: "Setting the retention needs EXECUTE on Amazon Aurora’s mysql.rds_set_configuration, which this account doesn’t have.")
        if server.isMariaDB {
            change.refusal = MariaDBReplication.retentionRefusal
        } else if !server.isAurora {
            change.refusal = "Binary log retention through mysql.rds_set_configuration is Amazon Aurora’s; on MySQL, binlog_expire_logs_seconds sets it."
        } else if let hours, !(1...2_160).contains(hours) {
            change.refusal = "Amazon Aurora keeps binary logs for 1 to 2,160 hours (90 days)."
        } else if server.innoDBReadOnly {
            change.refusal = binaryLogsUnavailableReason(server: server)
        }
        return change
    }
}
