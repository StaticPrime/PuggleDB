#if DEBUG
import AppKit
import PuggleDBKit

/// The Redis self-test's checks of the window itself, against the real server (see SelfTest+Redis.swift): the keyspace
/// and the explorer's databases, a database's search indexes, tabs and the database picker on a real connection, a
/// connection of its own, and a lost connection's Retry. Check names start with "redis window: ".
extension SelfTest {
    static func checkRedisWindow(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        let workspace = controller.workspace
        let explorer = controller.explorer
        guard let session = connection.session, let server = connection.server else { return }
        check("redis window: the server says what it is", server.version >= RedisVersion(5) && server.databaseCount >= 1,
              "\(server.version), \(server.databaseCount) databases")

        // MARK: The keyspace and the explorer
        let key = RedisArgument("puggledb:selftest:window")
        let scratch = server.mode == .cluster ? 0 : 1
        do {
            _ = try await session.send(RedisCommand("SET", key, "1"), database: scratch)
        } catch {
            check("redis window: a scratch key is written", false, OpenConnection.message(error))
            return
        }
        await connection.refreshKeyspace()
        check("redis window: the keyspace counts the scratch database's keys", (connection.keys(in: scratch) ?? 0) >= 1,
              connection.keyspaceError ?? "\(connection.keyspace ?? [])")
        check("redis window: the explorer lists the connection's own database and every one with keys",
              connection.listedDatabases.contains(connection.profile.database) && connection.listedDatabases.contains(scratch),
              "\(connection.listedDatabases)")
        func rows() -> [Int] {
            explorer.children(ofConnection: connection.id).compactMap { item in
                if case .database(_, let database) = item.kind { database } else { nil }
            }
        }
        // The explorer reloads once the workspace says the tree changed.
        let shown = await waitFor { rows() == connection.listedDatabases }
        check("redis window: the explorer has a row for each of them", shown, "\(rows()) for \(connection.listedDatabases)")
        if connection.capabilities.search {
            explorer.reveal(.searchIndexes(connection.id, database: 0))
            let listed = await waitFor(10) { connection.searchIndexes[0] != nil || connection.searchIndexErrors[0] != nil }
            check("redis window: a database's Search Indexes are listed", listed && connection.searchIndexErrors[0] == nil,
                  connection.searchIndexErrors[0] ?? "")
        }

        // MARK: Tabs and the database picker
        workspace.treeSelection = .database(connection.id, scratch)
        controller.openBrowser(nil)
        check("redis window: Open Browser opens the selected database's Browser", workspace.selectedTab?.browser?.database == scratch)
        if server.databaseCount > 1 {
            controller.chooseDatabase(0)
            check("redis window: the database picker moves the Browser to another database", workspace.selectedTab?.browser?.database == 0)
        }
        controller.newConsole(nil)
        check("redis window: New Workbench opens a Workbench", workspace.selectedTab?.workbench != nil)

        // MARK: A connection of its own
        do {
            let own = try await session.openConnection(database: scratch, on: nil, name: "puggledb-selftest")
            let reply = try await own.send(RedisCommand("GET", key))
            check("redis window: a connection of its own works in the database it was opened in", reply.string == "1", "\(reply)")
            await own.close()
        } catch {
            check("redis window: a connection of its own works in the database it was opened in", false, OpenConnection.message(error))
        }

        // MARK: A lost connection
        let tabs = workspace.tabs.count
        connection.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection."))
        check("redis window: a lost connection says so and keeps its tabs", connection.session == nil && connection.wasLost && workspace.tabs.count == tabs)
        connection.start()
        let reconnected = await waitFor(20) { connection.session != nil && connection.keyspace != nil }
        check("redis window: Retry connects again", reconnected, "\(connection.state)")

        // MARK: Cleaning up
        if let session = connection.session {
            _ = try? await session.send(RedisCommand("DEL", key), database: scratch)
        }
        await connection.refreshKeyspace()
        workspace.closeTabs { _ in true }
        workspace.treeSelection = .connection(connection.id)
    }
}
#endif
