#if DEBUG
import AppKit
import PuggleDBKit

/// What every kind's windows share: deleting a connection that's open, links kept for the copy an update opens, and
/// quotes and separators written one Unicode scalar at a time.
extension SelfTest {
    // MARK: Deleting a connection that's open

    /// Deleting a connection that's open in a window first asks what that window's Disconnect asks (a console's open
    /// transaction, a running Pub/Sub subscription), over the Connection Manager; Cancel there keeps the connection,
    /// connected, and with nothing to ask it's disconnected and deleted at once. (A MongoDB window's Disconnect asks
    /// nothing.)
    static func checkDeletingOpenConnections(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let source = mongoWindow.window else { return }
        await checkDeletingOpenSQLServer(app: app, from: source)
        await checkDeletingOpenPostgres(app: app, from: source)
        await checkDeletingOpenRedis(app: app, from: source)
        mongoWindow.bringForward()
    }

    private static func checkDeletingOpenSQLServer(app: AppModel, from source: NSWindow) async {
        let saved = SampleSQLServer.connection("Self-Test Deleting SQL Server")
        try? await app.library.save(saved, secrets: ConnectionSecrets())
        guard let controller = app.connect([saved], from: source, inNewWindow: true) as? RelationalWindowController, let window = controller.window,
              let connection = controller.workspace.connection(saved.id), await waitFor(20, { connection.session != nil }) else {
            check("deleting: the sample SQL Server connection opens, to be deleted", false)
            await app.library.delete([saved.id])
            return
        }
        let console = controller.workspace.openConsole(in: connection, database: "pugshop")
        // Once its session is open, which would say there's no transaction.
        _ = await waitFor(10) { console.connectionState != .connecting }
        console.transactionStatus = .inTransaction
        var asked = 0
        console.transactionPrompt = {
            asked += 1
            return .cancel
        }
        await deleteInConnectionManager(saved, app: app, over: window)
        _ = await waitFor(5) { asked > 0 }
        await closeConnectionManager(over: window)
        check("deleting: a SQL Server connection that’s open asks first what Disconnect asks (a console’s open transaction), and Cancel keeps it, connected",
              asked == 1 && app.library[saved.id] != nil && controller.workspace.connection(saved.id) != nil, "asked \(asked) times")
        console.transactionStatus = .idle
        await deleteInConnectionManager(saved, app: app, over: window)
        let gone = await waitFor(5) { app.library[saved.id] == nil && controller.workspace.connection(saved.id) == nil }
        await closeConnectionManager(over: window)
        check("deleting: …and with nothing to ask, the SQL Server connection is disconnected and deleted", gone)
        window.close()
        if !gone { await app.library.delete([saved.id]) }
    }

    private static func checkDeletingOpenPostgres(app: AppModel, from source: NSWindow) async {
        let saved = SamplePostgres.connection("Self-Test Deleting PostgreSQL")
        try? await app.library.save(saved, secrets: ConnectionSecrets())
        guard let controller = app.connect([saved], from: source, inNewWindow: true) as? PostgresWindowController, let window = controller.window,
              let connection = controller.workspace.connection(saved.id), await waitFor(20, { connection.databases != nil }),
              let console = controller.workspace.openConsole(in: connection, database: "pugshop").console else {
            check("deleting: the sample PostgreSQL connection opens, to be deleted", false)
            await app.library.delete([saved.id])
            return
        }
        _ = await waitFor(10) { console.connectionState != .connecting }
        console.transactionStatus = .inTransaction
        let manager = await deleteInConnectionManager(saved, app: app, over: window)
        let question = await answerQuestion(over: manager, with: .alertThirdButtonReturn)
        await closeConnectionManager(over: window)
        check("deleting: a PostgreSQL connection that’s open asks first what Disconnect asks (a console’s open transaction), over the Connection Manager, and Cancel keeps it, connected",
              question.contains("The console on pugshop has a transaction open.") && app.library[saved.id] != nil && controller.workspace.connection(saved.id) != nil,
              question.joined(separator: " | "))
        console.transactionStatus = .idle
        await deleteInConnectionManager(saved, app: app, over: window)
        let gone = await waitFor(5) { app.library[saved.id] == nil && controller.workspace.connection(saved.id) == nil }
        await closeConnectionManager(over: window)
        check("deleting: …and with nothing to ask, the PostgreSQL connection is disconnected and deleted", gone)
        window.close()
        if !gone { await app.library.delete([saved.id]) }
    }

    private static func checkDeletingOpenRedis(app: AppModel, from source: NSWindow) async {
        guard let sample = app.library.connections.first(where: { $0.kind == .redis }), let saved = try? await app.library.duplicate(sample.id) else {
            check("deleting: a copy of the sample Redis connection is made, to be deleted", false)
            return
        }
        guard let controller = app.connect([saved], from: source, inNewWindow: true) as? RedisWindowController, let window = controller.window,
              let connection = controller.workspace.connection(saved.id), await waitFor(20, { connection.session != nil }) else {
            check("deleting: the sample Redis connection opens, to be deleted", false)
            await app.library.delete([saved.id])
            return
        }
        let pubSub = controller.workspace.openPubSub(in: connection)
        pubSub.subscribeKind = .channel
        pubSub.subscribeNames = "puggledb:selftest:deleting"
        await pubSub.subscribe()
        _ = await waitFor(5) { pubSub.isSubscribed }
        RedisWorkspaceModel.asksInAutomatedRuns = true
        let manager = await deleteInConnectionManager(saved, app: app, over: window)
        let question = await answerQuestion(over: manager, with: .alertSecondButtonReturn)
        RedisWorkspaceModel.asksInAutomatedRuns = false
        await closeConnectionManager(over: window)
        check("deleting: a Redis connection that’s open asks first what Disconnect asks (a running Pub/Sub subscription), over the Connection Manager, and Cancel keeps it, connected",
              question.contains { $0.hasPrefix("Disconnect while") } && app.library[saved.id] != nil && controller.workspace.connection(saved.id) != nil
                  && pubSub.isSubscribed, question.joined(separator: " | "))
        pubSub.unsubscribeFromAll()
        _ = await waitFor(5) { !pubSub.isSubscribed }
        await deleteInConnectionManager(saved, app: app, over: window)
        let gone = await waitFor(5) { app.library[saved.id] == nil && controller.workspace.connection(saved.id) == nil }
        await closeConnectionManager(over: window)
        check("deleting: …and with nothing to ask, the Redis connection is disconnected and deleted", gone)
        window.close()
        if !gone { await app.library.delete([saved.id]) }
    }

    /// Delete… in the Connection Manager shown over `window`, for `saved`, with the Delete alert confirmed; gives back the
    /// manager, which stays open for what's asked next.
    @discardableResult
    private static func deleteInConnectionManager(_ saved: SavedConnection, app: AppModel, over window: NSWindow) async -> NSWindow? {
        ConnectionManager.show(app: app, over: window)
        guard await waitFor(5, { window.attachedSheet != nil }), let state = ConnectionManager.shownState, let manager = window.attachedSheet else { return nil }
        state.selection = [saved.id]
        state.deleteSelected(over: manager)
        guard await waitFor(5, { manager.attachedSheet != nil }), let alert = manager.attachedSheet else { return manager }
        manager.endSheet(alert, returnCode: .alertFirstButtonReturn)
        _ = await waitFor(5) { manager.attachedSheet !== alert }
        return manager
    }

    /// The words of the question shown over the manager, once it's there, answered with a button (empty when nothing was
    /// asked).
    private static func answerQuestion(over manager: NSWindow?, with response: NSApplication.ModalResponse) async -> [String] {
        guard let manager, await waitFor(5, { manager.attachedSheet != nil }), let sheet = manager.attachedSheet else { return [] }
        func texts(in view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
        }
        let words = sheet.contentView.map(texts) ?? []
        manager.endSheet(sheet, returnCode: response)
        _ = await waitFor(5) { manager.attachedSheet == nil }
        return words
    }

    private static func closeConnectionManager(over window: NSWindow) async {
        ConnectionManager.closeIfOpen()
        _ = await waitFor(5) { window.attachedSheet == nil }
    }

    // MARK: Links kept for the new copy

    /// A link that comes while PuggleDB is still opening is kept for the new copy, should PuggleDB restart to finish
    /// updating first, in the defaults: with its settings, never its password.
    static func checkLinksForNewCopy() {
        let password = "Biscuit-s3cret"
        let links = [
            ("MongoDB", "mongodb://pug:\(password)@db.pugshop.example:27017/pugshop?authSource=admin"),
            ("PostgreSQL", "postgresql://pug:\(password)@db.pugshop.example/pugshop"),
            ("Redis", "redis://pug:\(password)@db.pugshop.example:6379/0"),
            ("SQL Server", "sqlserver://pug:\(password)@db.pugshop.example:1433?database=pugshop"),
            ("MySQL", "mysql://pug:\(password)@db.pugshop.example:3306/pugshop"),
        ]
        for (kind, link) in links {
            let kept = LaunchHandoff.connectionString(link).forNewCopy.flatMap(LaunchHandoff.init)
            let text = if case let .connectionString(text)? = kept { text } else { "" }
            check("links: a \(kind) link kept for the copy an update opens has its server and user, never its password",
                  text.contains("db.pugshop.example") && text.contains("pug") && !text.contains(password), text)
        }
    }

    // MARK: Quotes and separators, a scalar at a time

    /// The text a SQL window writes without its kind's own rules (CSV text output, INSERT statements, a dragged cell's
    /// condition, a console's stand-in syntax) doubles a quote and quotes a separator with a mark joined to it, as a
    /// server or a CSV reader sees them: apart.
    static func checkScalarQuoting() {
        let accent = "\u{301}"
        func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }
        let column = RelationalColumn(name: "note", type: RelationalColumnType(name: "text", category: .text))
        let result = RelationalConsoleResult(batch: 1, number: 1, batchText: "SELECT note FROM pets", columns: [column], dialect: nil, unit: "statement")
        result.add(RelationalRowBatch(rows: [["Biscuit \"" + accent + "woof"], ["tail," + accent + "wag"]]), keeping: true)
        let csv = RelationalConsoleText.table(result, width: 80, separator: ",", values: RelationalPlainValues()).components(separatedBy: "\n")
        check("text: CSV output quotes a value holding a quote or a comma with a mark joined to it, and doubles the quote",
              csv.count >= 3 && scalars(csv[1]) == scalars("\"Biscuit \"\"" + accent + "woof\"") && scalars(csv[2]) == scalars("\"tail," + accent + "wag\""),
              csv.joined(separator: " | "))

        let named = RelationalColumn(name: "a\"" + accent + "b", type: RelationalColumnType(name: "text", category: .text))
        let inserts = RelationalPlainValues.insertStatements(into: RelationalObjectRef(database: "", schema: "", name: "pets"), columns: [named],
                                                             rows: [["x'" + accent + "y"]])
        check("text: INSERT statements in standard SQL double a quote with a mark joined to it, in names and values",
              inserts.count == 1 && scalars(inserts[0]) == scalars("INSERT INTO pets (\"a\"\"" + accent + "b\") VALUES ('x''" + accent + "y');"),
              inserts.joined())

        let dragged = RelationalColumnDrag(column: "note", value: "x'" + accent + "y").text(using: nil)
        let plain = RelationalConsolePlainSyntax.shared
        check("text: a dragged cell’s condition, and a console’s stand-in syntax, double a quote with a mark joined to it",
              scalars(dragged) == scalars("note = 'x''" + accent + "y'") && scalars(plain.quoteIdentifier("a\"" + accent)) == scalars("\"a\"\"" + accent + "\"")
                  && scalars(plain.stringLiteral("x'" + accent)) == scalars("'x''" + accent + "'"),
              dragged + " · " + plain.quoteIdentifier("a\"" + accent) + " · " + plain.stringLiteral("x'" + accent))
    }
}
#endif
