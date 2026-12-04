import Foundation

/// MariaDB’s replication: a replica’s connections to its sources (`SHOW ALL REPLICAS STATUS`, a row for each, as MariaDB
/// names its channels), their GTID positions (`Gtid_IO_Pos`, `Gtid_Slave_Pos`), and the binary log’s position
/// (`SHOW BINLOG STATUS`) with the GTIDs done so far (`gtid_current_pos`). MariaDB has no gtid_mode or server_uuid: every
/// transaction has a GTID, made of its domain, server ID and number.
enum MariaDBReplication {
    typealias Admin = MySQLServerAdmin

    static func replicaChannels(session: any MySQLSession) async throws -> [MySQLReplicaChannel] {
        let rows = try await Admin.rows("SHOW ALL REPLICAS STATUS", session: session, refusal: Admin.refusal("Reading replication status", needs: "SLAVE MONITOR"))
        return rows.map(channel(from:))
    }

    /// A connection from a row of SHOW ALL REPLICAS STATUS, whose columns say Master and Slave: its name is the
    /// channel’s, and it finds its position by GTIDs when Using_Gtid isn’t No.
    static func channel(from row: Admin.Row) -> MySQLReplicaChannel {
        var channel = MySQLReplication.channel(from: row)
        channel.channel = row.string("Connection_name")
        channel.retrievedGTIDSet = row.trimmed("Gtid_IO_Pos")
        channel.executedGTIDSet = row.trimmed("Gtid_Slave_Pos")
        channel.usesAutoPosition = row.trimmed("Using_Gtid").map { $0.uppercased() != "NO" } ?? false
        return channel
    }

    static let binaryLogSettingsQuery = """
        SELECT @@log_bin AS log_bin, @@binlog_format AS binlog_format, @@binlog_expire_logs_seconds AS expire_seconds, @@server_id AS server_id,
        @@gtid_current_pos AS gtid_current_pos
        """

    static func binaryLogStatus(session: any MySQLSession) async throws -> MySQLBinaryLogStatus {
        let settings = try await Admin.rows(binaryLogSettingsQuery, session: session).first
        var status = MySQLBinaryLogStatus(isOn: settings?.flag("log_bin") ?? false, format: settings?.text("binlog_format"),
                                          expireSeconds: settings?.int("expire_seconds"), serverID: settings?.uint64("server_id"))
        guard status.isOn else { return status }
        let position = try await Admin.rows("SHOW BINLOG STATUS", session: session,
                                            refusal: Admin.refusal("Reading the binary log’s position", needs: "BINLOG MONITOR")).first
        status.currentFile = position?.trimmed("File")
        status.currentPosition = position?.uint64("Position")
        status.executedGTIDSet = settings?.trimmed("gtid_current_pos")
        return status
    }

    /// Why Amazon Aurora’s retention setting doesn’t apply.
    static let retentionRefusal = "Binary log retention through mysql.rds_set_configuration is read and set here only on Amazon Aurora; on MariaDB, "
        + "binlog_expire_logs_seconds sets it."
}
