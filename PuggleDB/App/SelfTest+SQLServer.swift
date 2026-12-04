#if DEBUG
import AppKit
import PuggleDBKit

/// The SQL Server self-test: the SQL Server window's areas, checked against a real server with PuggleDB's SQL Server
/// client (the main self-test uses the made-up `SampleSQLServer` instead). It needs a SQL Server of its own, reachable at
/// 127.0.0.1:`-DBSQLServerPort` (51433 unless given) with SQL Server Agent running; the password of its `sa` login (or of
/// `-DBSQLServerUser`'s) in `-DBSQLServerPassword`; and the pug shop, `Tools/sqlserver-sample.sql`, loaded into it (its
/// `pugshop` and `analytics` databases). It connects with the sample library's "Pug Shop (SQL Server)" connection,
/// trusting the server's own certificate. The README shows how to run such a server in Docker:
///
///     PuggleDB -DBSelfTestSQLServer YES -DBSQLServerPassword '…' -ApplePersistenceIgnoreState YES
///
/// Checks make only objects named `puggledb_t_…` (in databases of that name, or in `tempdb`), and remove them. It prints
/// `SELFTEST PASS/FAIL` lines and `SELFTEST DONE`, like the main self-test. Each area's checks are in a file of their own
/// (SelfTest+SQLServer<Area>.swift, `checkSQLServer<Area>`).
extension SelfTest {
    static func runSQLServerIfRequested(_ delegate: AppDelegate) {
        guard UserDefaults.standard.bool(forKey: "DBSelfTestSQLServer") else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB SQL Server self-test")
        Task { @MainActor in
            await runSQLServer(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runSQLServer(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let saved = app.library.connections.first(where: { $0.kind.windowKind == .sqlServer }) else {
            check("the sample SQL Server connection is there", false)
            return
        }
        guard let password = DebugLaunchOptions.rawArgument("DBSQLServerPassword") else {
            check("the SQL Server self-test is given the server's password (-DBSQLServerPassword)", false)
            return
        }
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: password))
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? SQLServerWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("the sample SQL Server connection opens in a SQL Server window", false)
            return
        }
        let connected = await waitFor(60) { connection.session != nil && connection.databases != nil }
        check("the sample SQL Server connection connects to the real server and lists its databases", connected,
              connection.databasesError ?? "\(connection.state)")
        guard connected else { return }
        await checkSQLServerWindow(app: app, controller: controller, connection: connection)
        await checkSQLServerExplorer(app: app, controller: controller, connection: connection)
        await checkSQLServerConsole(app: app, controller: controller, connection: connection)
        await checkSQLServerTable(app: app, controller: controller, connection: connection)
        await checkSQLServerStructure(app: app, controller: controller, connection: connection)
        await checkSQLServerPlans(app: app, controller: controller, connection: connection)
        await checkSQLServerTransfer(app: app, controller: controller, connection: connection)
        await checkSQLServerAdminServer(app: app, controller: controller, connection: connection)
        await checkSQLServerAdminData(app: app, controller: controller, connection: connection)
        await checkSQLServerConnect(app: app, controller: controller, connection: connection)
    }

    /// A pasteboard of a SQL Server check’s own, standing in for the clipboard: another app (another self-test among
    /// them) changing the clipboard meanwhile can’t fail the check, and the clipboard is left as it was. The check
    /// releases it (`releaseGlobally()`) when it’s done.
    static func sqlServerCheckPasteboard() -> NSPasteboard {
        NSPasteboard(name: NSPasteboard.Name("PuggleDB SQL Server self-test clipboard \(UUID().uuidString)"))
    }
}
#endif
