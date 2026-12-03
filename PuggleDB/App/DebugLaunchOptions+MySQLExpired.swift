#if DEBUG
import AppKit
import PuggleDBKit

/// Launch options for screenshots of what PuggleDB asks when a MySQL account's password has expired, with made-up values
/// that reach no server. They run as `-DBConnect` connects a MySQL window's sample connection (`connectSampleMySQL`;
/// `-DBMySQLSample unreachable` keeps it from a server):
/// - `-DBMySQLExpired ask|remark|mismatch|refused|changing|plain|aurora`: the question over the window, empty; with the
///   expired password typed again; with two different passwords; after the server's password policy refused one; while the
///   server is given one; for a connection without TLS; for an Amazon Aurora MySQL connection.
/// - Test Connection's offer is the MySQL editor's, with `-DBManager mysql-edit -DBTest YES -DBMySQLSample expired`.
extension DebugLaunchOptions {
    /// `-DBMySQLExpired`: the question for a new password, over the window.
    static func applyMySQLExpiredOptions(in controller: MySQLWindowController, app: AppModel) {
        guard let screen = defaults.string(forKey: "DBMySQLExpired")?.lowercased() else { return }
        let aurora = screen == "aurora"
        let profile = MySQLProfile(name: "Pug Shop Reports", kind: aurora ? .auroraMySQL : .mySQL, host: aurora ? "puggledb-test.cluster-" + SampleAurora.suffix : "db.pugshop.example",
                                   authentication: .password(user: "jane"))
        let expired = MySQLPasswordExpired(user: "jane", server: profile.host + ":3306", usedTLS: screen != "plain")
        let model = MySQLExpiredPasswordModel(expired: expired, profile: profile, connectionName: "Pug Shop Reports", isSaved: true, expiredPassword: "pug-old") { _ in
            if screen == "changing" { try await Task.sleep(for: .seconds(60)) }
            throw DatabaseError.configuration(message: MadeUpMySQLConnector.policyRefusal)
        }
        Task { _ = await MySQLExpiredPassword.ask(model, app: app, over: { controller.presentingWindow }) }
        switch screen {
        case "remark": (model.newPassword, model.confirmation) = ("pug-old", "pug-old")
        case "mismatch": (model.newPassword, model.confirmation) = ("Pug-New-Pass-2", "Pug-New-Pass-3")
        case "refused", "changing":
            (model.newPassword, model.confirmation) = ("pug-new", "pug-new")
            model.apply()
        default: break
        }
    }
}
#endif
