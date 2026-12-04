import Foundation

/// MariaDB’s logs: the slow and general query logs go to `mysql.slow_log` and `mysql.general_log` as on MySQL, but the
/// error log goes only to a file (MariaDB has no `performance_schema.error_log`), and logging is turned on and off with
/// SET GLOBAL, which lasts until the server restarts (MariaDB has no SET PERSIST).
enum MariaDBLogs {
    /// The settings as new connections get them: MariaDB’s slow_query_log and long_query_time have a session value too,
    /// which a connection keeps from when it began. MariaDB has no log_error_verbosity (its log_warnings counts
    /// differently).
    static let settingsQuery = """
        SELECT @@GLOBAL.log_output AS log_output, @@GLOBAL.slow_query_log AS slow_log, @@GLOBAL.general_log AS general_log,
        @@GLOBAL.long_query_time AS long_query_time, @@GLOBAL.log_queries_not_using_indexes AS no_index, @@GLOBAL.min_examined_row_limit AS min_rows,
        @@GLOBAL.log_slow_admin_statements AS slow_admin, @@GLOBAL.slow_query_log_file AS slow_file, @@GLOBAL.general_log_file AS general_file,
        @@GLOBAL.log_error AS error_file, NULL AS verbosity
        """

    /// The note for a slow query log turned on: connections already open keep their own setting.
    static let slowLogNote = "The slow query log catches the statements of connections made from now on; those already open keep their own setting."

    /// Why the error log can’t be read here.
    static func errorLogReason(_ server: MySQLServerInfo) -> String {
        server.isAmazonRDS
            ? "MariaDB writes its error log only to a file, so PuggleDB can’t read it here. Amazon RDS shows the file among the instance’s logs."
            : "MariaDB writes its error log only to a file (log_error names it), not to a table, so PuggleDB can’t read it here."
    }

    /// `SET GLOBAL log_output`, `slow_query_log` and `general_log` as `MySQLLogs.tableLogging` chooses them, until the
    /// server restarts.
    static func tableLogging(slowLog: Bool, generalLog: Bool, settings: MySQLLogSettings, server: MySQLServerInfo, isAmazonRDS: Bool) -> MySQLServerAdminChange {
        var change = MySQLServerAdminChange()
        var names: [String] = []
        if !settings.writesToTables {
            let keepsFile = settings.output.contains("FILE") && (settings.slowLogIsOn || settings.generalLogIsOn)
            change = change.appending(MySQLVariables.setGlobal("log_output", to: keepsFile ? "FILE,TABLE" : "TABLE", server: server, isAmazonRDS: isAmazonRDS))
            names.append("log_output")
        }
        if slowLog, !settings.slowLogIsOn {
            change = change.appending(MySQLVariables.setGlobal("slow_query_log", to: "ON", server: server, isAmazonRDS: isAmazonRDS))
            names.append("slow_query_log")
        }
        if generalLog, !settings.generalLogIsOn {
            change = change.appending(MySQLVariables.setGlobal("general_log", to: "ON", server: server, isAmazonRDS: isAmazonRDS))
            names.append("general_log")
        }
        guard !change.isEmpty else { return change }
        var notes = ["The logs go to mysql.slow_log and mysql.general_log until the server restarts; to keep it so, set "
            + MySQLServerAdmin.list(names) + " in the server’s option file too."]
        if names.contains("slow_query_log") { notes.append(slowLogNote) }
        if generalLog || (settings.generalLogIsOn && !settings.writesToTables) {
            notes.append("The general query log keeps every statement the server runs; turn it off again once you’ve read what you need.")
        }
        change.notes = notes
        return change
    }

    /// `SET GLOBAL slow_query_log = OFF` and `general_log = OFF` for the logs asked for that are on, until the server
    /// restarts.
    static func loggingOff(slowLog: Bool, generalLog: Bool, settings: MySQLLogSettings, server: MySQLServerInfo, isAmazonRDS: Bool) -> MySQLServerAdminChange {
        var change = MySQLServerAdminChange()
        var tables: [String] = []
        if slowLog, settings.slowLogIsOn {
            change = change.appending(MySQLVariables.setGlobal("slow_query_log", to: "OFF", server: server, isAmazonRDS: isAmazonRDS))
            tables.append("mysql.slow_log")
        }
        if generalLog, settings.generalLogIsOn {
            change = change.appending(MySQLVariables.setGlobal("general_log", to: "OFF", server: server, isAmazonRDS: isAmazonRDS))
            tables.append("mysql.general_log")
        }
        guard !change.isEmpty else { return change }
        let one = tables.count == 1
        var notes = [one ? "The log stops until the server restarts; to keep it off, turn it off in the server’s option file too."
            : "The logs stop until the server restarts; to keep them off, turn them off in the server’s option file too."]
        if settings.writesToTables {
            notes.append("What \(one ? "it" : "they") wrote stays in \(tables.joined(separator: " and ")) until \(one ? "the table is" : "the tables are") emptied.")
        }
        change.notes = notes
        return change
    }
}
