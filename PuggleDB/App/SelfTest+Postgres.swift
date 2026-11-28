#if DEBUG
import AppKit
import PuggleDBKit

/// The PostgreSQL self-test: the PostgreSQL window's tools, checked against a real server (the main self-test uses
/// the made-up server instead). Run it against a server whose `pugshop` database was loaded from
/// Tools/postgres-sample.sql, that lets `postgres` sign in without a password, and that loads `pg_stat_statements` as
/// it starts (`-c shared_preload_libraries=pg_stat_statements`); the profiler's checks install the extension in
/// `pugshop` when it isn't there, and take it out again:
///
///     PuggleDB -DBSelfTestPostgres YES -DBSampleData YES -DBPostgresPort 55432 -ApplePersistenceIgnoreState YES
///
/// It prints `SELFTEST PASS/FAIL` lines and `SELFTEST DONE`, like the main self-test. Each tool's checks are in a file
/// of their own (SelfTest+Postgres….swift).
extension SelfTest {
    static func runPostgresIfRequested(_ delegate: AppDelegate) {
        guard UserDefaults.standard.bool(forKey: "DBSelfTestPostgres") else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB PostgreSQL self-test")
        Task { @MainActor in
            await runPostgres(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runPostgres(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let saved = app.library.connections.first(where: { $0.kind == .postgreSQL }) else {
            check("the sample PostgreSQL connection is there", false)
            return
        }
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? PostgresWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("the sample PostgreSQL connection opens in a PostgreSQL window", false)
            return
        }
        let connected = await waitFor(20) { connection.session != nil }
        check("the sample PostgreSQL connection connects to the real server", connected, "\(connection.state)")
        guard connected else { return }
        await checkPostgresExplorer(app: app, controller: controller, connection: connection)
        await checkPostgresConsole(app: app, controller: controller, connection: connection)
        await checkPostgresTable(app: app, controller: controller, connection: connection)
        await checkPostgresAdmin(app: app, controller: controller, connection: connection)
    }
}
#endif
