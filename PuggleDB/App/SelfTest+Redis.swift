#if DEBUG
import AppKit
import PuggleDBKit

/// The Redis self-test: the Redis window's areas, checked against a real server with PuggleDB's Redis client (the main
/// self-test uses the sample Redis instead). It connects to the sample library's "Pug Cache (Redis)" connection, at
/// 127.0.0.1:`-DBRedisPort` (56379 unless given), database 0, with no password: a throwaway `redis:8` container, say:
///
///     docker run -d --rm --name puggledb-selftest-redis -p 127.0.0.1:56379:6379 redis:8
///     PuggleDB -DBSelfTestRedis YES -DBRedisPort 56379 -ApplePersistenceIgnoreState YES
///
/// Checks write only keys (and search indexes) named `puggledb:selftest:…`, and delete them; the tutorials, whose keys
/// start with `tutorial:`, run only in the main self-test, on the in-memory sample. Two areas do more, so give it a server
/// of its own: the Browser's checks empty logical databases 5 to 7 before and after, whatever else is in them, and the
/// tools' checks clear the slow log, change a few settings and put them back, and try `CONFIG REWRITE` (which a server
/// without a configuration file refuses). It prints `SELFTEST PASS/FAIL` lines and `SELFTEST DONE`, like the main
/// self-test. Each area's checks are in a file of their own (SelfTest+Redis….swift).
extension SelfTest {
    static func runRedisIfRequested(_ delegate: AppDelegate) {
        guard UserDefaults.standard.bool(forKey: "DBSelfTestRedis") else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB Redis self-test")
        Task { @MainActor in
            await runRedis(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runRedis(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let saved = app.library.connections.first(where: { $0.kind == .redis }) else {
            check("the sample Redis connection is there", false)
            return
        }
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? RedisWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("the sample Redis connection opens in a Redis window", false)
            return
        }
        let connected = await waitFor(20) { connection.session != nil }
        check("the sample Redis connection connects to the real server", connected, "\(connection.state)")
        guard connected else { return }
        await checkRedisWindow(app: app, controller: controller, connection: connection)
        await checkRedisBrowser(app: app, controller: controller, connection: connection)
        await checkRedisModuleTypes(app: app, controller: controller, connection: connection)
        await checkRedisWorkbench(app: app, controller: controller, connection: connection)
        await checkRedisSearch(app: app, controller: controller, connection: connection)
        await checkRedisTools(app: app, controller: controller, connection: connection)
        await checkRedisTransfer(app: app, controller: controller, connection: connection)
        await checkRedisConnect(app: app, controller: controller, connection: connection)
    }
}
#endif
