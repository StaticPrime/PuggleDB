#if DEBUG
import AppKit
import PuggleDBKit
import UniformTypeIdentifiers

/// SQLite's checks, on real database files in the app's own container (which the sandbox lets PuggleDB use without
/// asking): the SQLite built into PuggleDB, what the app tells Finder, pasted strings, New Connection's tile and SQLite's
/// editor, files from Finder, the sandbox's questions (the open panels answered in the person's place), the sample
/// database "Pug Shop (SQLite)", and an empty SQLite window's menu bar. Part of the main self-test (`-DBSelfTest YES`,
/// or `-DBSelfTestOnly sqlite`); check names start "sqlite: ".
extension SelfTest {
    static func checkSQLiteOffline(app: AppModel, from window: MainWindowController) async {
        do {
            try SampleSQLite.resetFolder()
        } catch {
            check("sqlite: the self-test’s folder is made in the app’s container", false, "\(error)")
            return
        }
        let answers = SQLitePanelAnswers()
        answers.install()
        checkSQLiteKind(app: app)
        checkSQLiteLibrary()
        checkSQLiteFinderDeclarations()
        checkSQLiteStrings()
        if let sample = await checkSQLiteSample(app: app) {
            await checkSQLitePresenters(sample)
            await checkSQLiteEditor(app: app, from: window, sample: sample.url, answers: answers)
            await checkSQLiteFiles(app: app, sample: sample.url)
            await checkSQLiteConnectedWindow(app: app, from: window)
            await checkSQLitePlansAndTools(app: app, from: window, sample: sample.url)
            await checkSQLiteConsoleAndStructure(app: app, from: window)
            await checkSQLiteData(app: app, from: window)
            await checkSQLiteAccessPrompts(app: app, sample: sample.url, answers: answers)
        }
        checkSQLiteAttachNames()
        await checkSQLiteWindowMenus(app: app, from: window)

        SQLiteFilePanels.testAnswer = nil
        let made = app.library.connections.filter { $0.sqlite.map { isInSelfTestFolder($0.path) } ?? false }.map(\.id)
        await app.library.delete(made)
        SampleSQLite.removeFolder()
    }

    // MARK: The kind and the library

    private static func checkSQLiteKind(app: AppModel) {
        let kind = DatabaseKind.sqlite
        check("sqlite: New Connection offers SQLite, whose connections open in SQLite windows through the app’s SQLite connector",
              DatabaseKind.offered.contains(kind) && kind.isSupported && kind.windowKind == .sqlite && kind.displayName == "SQLite"
                  && AppModel.liveRelationalConnectors()[.sqlite] is SQLiteWindowConnector && app.relationalConnector(for: .sqlite) != nil)
        check("sqlite: SQLite’s tile has its own logo", NSImage(named: kind.logoName) != nil, kind.logoName)
    }

    /// The SQLite built into PuggleDB, which every Mac gets alike.
    private static func checkSQLiteLibrary() {
        check("sqlite: PuggleDB uses the SQLite built into it, 3.54.1, whatever the Mac has",
              SQLiteLibrary.version == "3.54.1" && SQLiteLibrary.versionNumber == 3_054_001 && SQLiteLibrary.sourceID.hasPrefix("2026-10-16 "),
              "\(SQLiteLibrary.version) \(SQLiteLibrary.sourceID)")
        let options = Set(SQLiteLibrary.compileOptions)
        let wanted = ["ENABLE_FTS4", "ENABLE_FTS5", "ENABLE_RTREE", "ENABLE_GEOPOLY", "ENABLE_MATH_FUNCTIONS", "ENABLE_DBSTAT_VTAB",
                      "ENABLE_COLUMN_METADATA", "USE_URI", "OMIT_LOAD_EXTENSION", "THREADSAFE=1"]
        check("sqlite: …built with full-text search, R*Trees, math functions and threads, and without loading extensions",
              wanted.allSatisfy(options.contains), wanted.filter { !options.contains($0) }.joined(separator: ", "))
    }

    // MARK: What the app tells Finder

    private static let databaseExtensions = ["sqlite", "sqlite3", "db", "db3", "s3db", "sl3"]

    private static func checkSQLiteFinderDeclarations() {
        let info = Bundle.main.infoDictionary ?? [:]
        let documentTypes = info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        let database = documentTypes.first { ($0["LSItemContentTypes"] as? [String])?.contains("org.sqlite.sqlite3") == true }
        check("sqlite: PuggleDB tells Finder it opens SQLite databases, as an editor that isn’t their default app",
              database?["CFBundleTypeRole"] as? String == "Editor" && database?["LSHandlerRank"] as? String == "Alternate",
              "\(String(describing: database))")
        let related = documentTypes.filter { $0["NSIsRelatedItemType"] as? Bool == true }
        let relatedExtensions = Set(related.flatMap { $0["CFBundleTypeExtensions"] as? [String] ?? [] })
        let wanted = Set(databaseExtensions.flatMap { name in SQLiteFileNames.besideSuffixes.map { name + $0 } })
        check("sqlite: …and that a database’s journal, write-ahead log and shared-memory index go with it, so the sandbox lets SQLite make them",
              related.count == 3 && wanted.isSubset(of: relatedExtensions) && related.allSatisfy { $0["LSHandlerRank"] as? String == "None" },
              wanted.subtracting(relatedExtensions).sorted().joined(separator: ", "))
        let imported = (info["UTImportedTypeDeclarations"] as? [[String: Any]] ?? []).first { $0["UTTypeIdentifier"] as? String == "org.sqlite.sqlite3" }
        let declared = (imported?["UTTypeTagSpecification"] as? [String: Any])?["public.filename-extension"] as? [String] ?? []
        check("sqlite: the app declares SQLite’s database type, with its file extensions, as the type its panels offer",
              Set(declared) == Set(databaseExtensions) && (imported?["UTTypeConformsTo"] as? [String])?.contains("public.database") == true
                  && SQLiteFilePanels.databaseType.identifier == "org.sqlite.sqlite3",
              declared.joined(separator: ", "))
    }

    // MARK: Pasted strings

    private static func checkSQLiteStrings() {
        let sqliteStrings = ["file:///Users/pug/Data/shop.sqlite", "file:///Users/pug/Data/shop.sqlite?mode=ro", "sqlite:///Users/pug/Data/shop.db",
                             "jdbc:sqlite:/Users/pug/Data/shop.sqlite3", "Data Source=/Users/pug/Data/shop.db;Mode=ReadOnly", "Data Source=shop.db3",
                             "/Users/pug/Data/Pug Shop.sqlite", "~/Data/shop.s3db"]
        let others: [(String, DatabaseKind?)] = [
            ("Data Source=db.pugshop.example;Initial Catalog=pugshop;User ID=pug", .sqlServer),
            ("Server=tcp:db.pugshop.example,1433;Database=pugshop;User Id=pug;Encrypt=True", .sqlServer),
            ("sqlserver://pug@db.pugshop.example:1433/pugshop", .sqlServer), ("host=db.pugshop.example dbname=pugshop", .postgreSQL),
            ("postgresql://pug@db.pugshop.example/pugshop", .postgreSQL), ("mysql://admin@db.pugshop.example:3306/pugshop", .mySQL),
            ("redis://cache.pugshop.example:6379/0", .redis), ("mongodb://db.pugshop.example/shop", .mongoDB), ("db.pugshop.example", nil),
        ]
        let wrong = (sqliteStrings.map { ($0, DatabaseKind?.some(.sqlite)) } + others).filter { ConnectionManagerState.kind(ofConnectionString: $0.0) != $0.1 }
            .map { "\($0.0) → \(ConnectionManagerState.kind(ofConnectionString: $0.0).map(\.rawValue) ?? "nothing")" }
        check("sqlite: database paths, file: URIs, sqlite: and jdbc:sqlite: strings and Data Source= files are SQLite’s to paste, and the other kinds’ strings still theirs",
              wrong.isEmpty, wrong.joined(separator: " | "))
        let kept = LaunchHandoff.connectionString("file:///Users/pug/Data/shop.sqlite?mode=ro").forNewCopy.flatMap(LaunchHandoff.init)
        let text = if case let .connectionString(text)? = kept { text } else { "" }
        check("sqlite: a SQLite string kept for the copy an update opens still names its file, read-only",
              text.contains("/Users/pug/Data/shop.sqlite") && text.contains("mode=ro"), text)
    }

    // MARK: The sample database

    /// Builds "Pug Shop (SQLite)" in the app's container and checks what's in it, through the connector SQLite windows
    /// use; nil when it can't be built.
    private static func checkSQLiteSample(app: AppModel) async -> (url: URL, profile: SQLiteProfile)? {
        let url = SampleSQLite.folder.appendingPathComponent("Pug Shop.sqlite")
        let profile: SQLiteProfile
        do {
            profile = try await SampleSQLite.build(at: url)
        } catch {
            check("sqlite: the sample database “Pug Shop (SQLite)” is built in the app’s container", false, OpenConnection.message(error))
            return nil
        }
        check("sqlite: the sample database “Pug Shop (SQLite)” is built in the app’s container",
              FileManager.default.fileExists(atPath: url.path) && profile.fileBookmark != nil && profile.name == SampleSQLite.name, profile.path)
        guard let connector = app.relationalConnector(for: .sqlite) else { return (url, profile) }
        do {
            let session = try await connector.connect(SavedConnection(sqlite: profile), secrets: ConnectionSecrets())
            func rows(_ sql: String) async -> [[String?]] { (try? await session.execute(sql, in: session.defaultDatabase))?.last?.rows ?? [] }
            let versions = await rows("SELECT sqlite_version(), sqlite_source_id()").first ?? []
            check("sqlite: a SQLite window’s connection runs on the SQLite built into PuggleDB",
                  session.kind == .sqlite && (session as? any SQLiteSession)?.sqliteVersion == SQLiteLibrary.version
                      && versions == [SQLiteLibrary.version, SQLiteLibrary.sourceID], "\(versions)")
            let databases = (try? await session.databases().map(\.name)) ?? []
            check("sqlite: its databases are main and temp", session.defaultDatabase == "main" && databases == ["main", "temp"], databases.joined(separator: ", "))
            let objects = Set(await rows("SELECT type || ' ' || name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' AND name NOT LIKE 'product_search_%'")
                .compactMap { $0.first ?? nil })
            let wantedObjects: Set<String> = ["table customers", "table products", "table orders", "table order_items", "table product_search",
                                              "view open_orders", "trigger orders_touch", "index idx_orders_customer", "index idx_orders_open",
                                              "index idx_customers_email_domain"]
            check("sqlite: the sample has tables, a view, a trigger, indexes (partial and on an expression) and a full-text table",
                  objects == wantedObjects, objects.symmetricDifference(wantedObjects).sorted().joined(separator: ", "))
            let kinds = await rows("SELECT name, \"strict\", wr FROM pragma_table_list WHERE schema = 'main' AND name IN ('customers', 'products', 'order_items') ORDER BY name")
            check("sqlite: …STRICT and WITHOUT ROWID tables among them",
                  kinds == [["customers", "1", "0"], ["order_items", "1", "1"], ["products", "0", "1"]], "\(kinds)")
            let counts = await rows("SELECT (SELECT count(*) FROM customers), (SELECT count(*) FROM product_search WHERE product_search MATCH 'hedgehog')").first ?? []
            let journal = await rows("PRAGMA journal_mode").first?.first ?? nil
            check("sqlite: …with rows, searchable words, and a write-ahead log beside the file",
                  counts == ["4", "1"] && journal == "wal" && FileManager.default.fileExists(atPath: url.path + "-wal")
                      && FileManager.default.fileExists(atPath: url.path + "-shm"), "\(counts) \(journal ?? "")")
            let foreignKeys = await rows("PRAGMA foreign_keys").first?.first ?? nil
            var refused = false
            do { _ = try await session.execute("DELETE FROM products WHERE sku = 'TOY-07'", in: "main") } catch { refused = true }
            let kept = await rows("SELECT count(*) FROM products WHERE sku = 'TOY-07'").first?.first ?? nil
            check("sqlite: connections enforce foreign keys unless their settings say not to", foreignKeys == "1" && refused && kept == "1",
                  "\(foreignKeys ?? "") \(refused) \(kept ?? "")")
            await session.disconnect()

            var readOnly = profile
            readOnly.isReadOnly = true
            let reader = try await connector.connect(SavedConnection(sqlite: readOnly), secrets: ConnectionSecrets())
            var refusedWrite = false
            do { _ = try await reader.execute("INSERT INTO customers (name, email) VALUES ('Mochi', 'mochi@example.org')", in: "main") } catch { refusedWrite = true }
            check("sqlite: a read-only connection reads the file and changes nothing", reader.isReadOnly && refusedWrite)
            await reader.disconnect()
        } catch {
            check("sqlite: the sample database opens through the connector SQLite windows use", false, OpenConnection.message(error))
        }
        return (url, profile)
    }

    // MARK: The sandbox

    /// While a database is open, the files SQLite keeps beside it are presented as related to it, which is what lets
    /// the sandbox give PuggleDB them.
    private static func checkSQLitePresenters(_ sample: (url: URL, profile: SQLiteProfile)) async {
        func presented() -> [String] {
            NSFileCoordinator.filePresenters.filter { presenter in
                (presenter.primaryPresentedItemURL ?? nil).map { sameFile($0.path, sample.url) } == true
            }.compactMap { $0.presentedItemURL?.lastPathComponent }
        }
        guard let session = try? await SQLiteConnector().open(sample.profile) else {
            check("sqlite: the sample database opens", false)
            return
        }
        let names = presented()
        let wanted = Set(SQLiteFileNames.besideSuffixes.map { sample.url.lastPathComponent + $0 })
        check("sqlite: while a database is open, its journal, write-ahead log and shared-memory index are presented as going with it",
              Set(names) == wanted, names.joined(separator: ", "))
        await session.disconnect()
        check("sqlite: …until it closes", await waitFor(5) { presented().isEmpty }, presented().joined(separator: ", "))
    }

    /// The panels a connection opens when macOS needs the person to choose its file or its folder.
    private static func checkSQLiteAccessPrompts(app: AppModel, sample: URL, answers: SQLitePanelAnswers) async {
        let saved = SavedConnection(sqlite: SQLiteProfile(name: "Self-Test Typed Path", path: sample.path))
        try? await app.library.save(saved, secrets: nil)
        answers.file = sample
        let given = await SQLiteAccessPrompt.askForFile(for: saved)
        check("sqlite: asked for a database’s file, the open panel starts at it, and the connection keeps the file’s bookmark",
              given?.fileBookmark != nil && app.library[saved.id]?.sqlite?.fileBookmark != nil && answers.lastStart.map { sameFile($0.path, sample) } == true,
              "\(String(describing: answers.asked.last))")
        let folder = sample.deletingLastPathComponent()
        let message = SQLiteAccessPrompt.folderMessage(fileName: sample.lastPathComponent, folderName: folder.lastPathComponent)
        check("sqlite: asking for a database’s folder says why, naming the file and the folder, and that it’s asked once",
              message.contains(sample.lastPathComponent) && message.contains(folder.lastPathComponent) && message.contains("once"), message)
        answers.folder = { $0 }
        // As connecting does, with the settings the file's bookmark is in now.
        let withFolder = await SQLiteAccessPrompt.askForFolder(folder, for: app.library[saved.id] ?? saved)
        check("sqlite: the folder chosen is kept with the connection beside the file’s bookmark, so it isn’t asked for again",
              withFolder?.folderBookmark != nil && app.library[saved.id]?.sqlite?.folderBookmark != nil && app.library[saved.id]?.sqlite?.fileBookmark != nil
                  && answers.asked.last == .folder(folder))
        answers.folder = { $0.appendingPathComponent("Elsewhere", isDirectory: true) }
        let elsewhere = await SQLiteAccessPrompt.askForFolder(folder, for: saved)
        check("sqlite: a folder the database isn’t in doesn’t count",
              elsewhere == nil && SQLiteAccessPrompt.contains(folder.deletingLastPathComponent(), folder) && SQLiteAccessPrompt.contains(folder, folder)
                  && !SQLiteAccessPrompt.contains(folder.appendingPathComponent("Elsewhere"), folder))
        if let withFolder, let session = try? await SQLiteConnector().open(withFolder) {
            let presented = NSFileCoordinator.filePresenters.contains { ($0.primaryPresentedItemURL ?? nil).map { sameFile($0.path, sample) } == true }
            check("sqlite: with its folder given, a database opens without presenting the files beside it", !presented)
            await session.disconnect()
        }
    }

    // MARK: New Connection and the editor

    private static func checkSQLiteEditor(app: AppModel, from window: MainWindowController, sample: URL, answers: SQLitePanelAnswers) async {
        window.bringForward()
        guard let nsWindow = window.window else { return }
        ConnectionManager.show(app: app, over: nsWindow, startingWith: .newConnection)
        guard await waitFor(5, { ConnectionManager.shownState != nil }), let state = ConnectionManager.shownState else {
            check("sqlite: the Connection Manager opens", false)
            return
        }
        await checkSQLiteEditorPages(app: app, state: state, sample: sample, answers: answers)
        ConnectionManager.closeIfOpen()
        _ = await waitFor { nsWindow.attachedSheet == nil }
    }

    private static func checkSQLiteEditorPages(app: AppModel, state: ConnectionManagerState, sample: URL, answers: SQLitePanelAnswers) async {
        state.choose(.sqlite)
        guard case .sqliteEditor(let editor) = state.page else {
            check("sqlite: SQLite’s tile opens SQLite’s editor", false, "\(state.page)")
            return
        }
        check("sqlite: SQLite’s tile opens SQLite’s editor, which asks for a file first",
              editor.isNew && editor.draft.profile.path.isEmpty && editor.validate()?.contains("Choose a database file") == true, editor.validate() ?? "")

        let made = SampleSQLite.folder.appendingPathComponent("Made in the Editor.sqlite")
        answers.newDatabase = made
        await editor.createFile()
        check("sqlite: New Database… makes an empty database where the save panel says, named after its file",
              answers.asked.last == .newDatabase && FileManager.default.fileExists(atPath: made.path) && editor.draft.profile.fileBookmark != nil
                  && sameFile(editor.draft.profile.path, made) && editor.draft.profile.name == made.lastPathComponent,
              "\(editor.draft.profile.name) \(editor.draft.profile.path) \(editor.problem ?? "")")
        answers.file = sample
        let chose = await editor.chooseFile()
        check("sqlite: Choose File… starts at the file the editor has, takes the one chosen, and keeps the name",
              chose && answers.lastStart.map { sameFile($0.path, made) } == true && sameFile(editor.draft.profile.path, sample)
                  && editor.draft.profile.name == made.lastPathComponent && !editor.needsFileChosen,
              "\(editor.draft.profile.path) \(editor.problem ?? "")")
        editor.busyTimeoutText = "a while"
        let refused = editor.validate()
        editor.busyTimeoutText = "2500"
        check("sqlite: the busy timeout is a number of milliseconds, up to an hour",
              refused?.contains("milliseconds") == true && editor.validate() == nil && editor.draft.profile.busyTimeoutMilliseconds == 2500, refused ?? "")

        editor.test()
        let tested = await waitFor(15) { !editor.isTesting && editor.testSteps.contains { $0.kind == .listingDatabases && $0.outcome != .running } }
        let titles = editor.testSteps.compactMap { SQLiteConnectionEditorState.stepTitle($0.kind) }
        let version = editor.testSteps.first { $0.kind == .serverVersion }?.detail ?? ""
        check("sqlite: Test Connection opens the file, says which SQLite, and lists the databases, in SQLite’s words",
              tested && editor.testFailure == nil && editor.testResult?.databases == ["main", "temp"] && version.contains(SQLiteLibrary.version)
                  && titles.contains("Opening the database file") && titles.contains("Listing the databases: main, temp and those attached"),
              "\(editor.testFailure ?? "") \(titles) \(version)")
        editor.showsTest = false

        editor.draft.profile.name = SampleSQLite.name
        let saved = await editor.save()
        check("sqlite: saving keeps the file’s bookmark and the settings",
              saved.flatMap { app.library[$0.id]?.sqlite }.map { profile in
                  profile.name == SampleSQLite.name && profile.fileBookmark != nil && sameFile(profile.path, sample) && profile.busyTimeoutMilliseconds == 2500
              } == true, editor.problem ?? "")

        // A pasted path gives no access: the editor asks for its file, starting there.
        state.pasteProblem = nil
        state.usesPastedString = true
        state.pastedString = sample.absoluteString + "?mode=ro"
        state.continueFromPaste(.sqlite)
        guard case .sqliteEditor(let pasted) = state.page, pasted !== editor else {
            check("sqlite: a pasted file: URI opens SQLite’s editor", false, "\(state.page) \(state.pasteProblem ?? "")")
            return
        }
        check("sqlite: a pasted file: URI fills in SQLite’s editor, read-only as it says, and needs its file chosen",
              pasted.needsFileChosen && pasted.draft.profile.isReadOnly && sameFile(pasted.draft.profile.path, sample), pasted.draft.profile.path)
        answers.file = sample
        let chosePasted = await pasted.chooseFile()
        check("sqlite: …in an open panel that starts at the pasted file",
              chosePasted && !pasted.needsFileChosen && answers.lastStart.map { sameFile($0.path, sample) } == true, pasted.problem ?? "")
    }

    // MARK: Files from Finder

    private static func checkSQLiteFiles(app: AppModel, sample: URL) async {
        let before = app.library.connections.count
        let sampleConnection = app.library.connections.first { $0.kind == .sqlite && $0.displayName == SampleSQLite.name }
        let reused = try? await SQLiteFileOpening.savedConnection(opening: sample, in: app.library)
        check("sqlite: a database file from Finder that a saved connection opens uses that connection",
              sampleConnection != nil && reused?.id == sampleConnection?.id && app.library.connections.count == before)
        let fresh = SampleSQLite.folder.appendingPathComponent("Finder Pick.db")
        _ = try? await SQLiteConnector().createDatabase(at: fresh)
        let added = try? await SQLiteFileOpening.savedConnection(opening: fresh, in: app.library)
        let again = try? await SQLiteFileOpening.savedConnection(opening: fresh, in: app.library)
        check("sqlite: another file gets a connection named after it, which opening the file again uses",
              added?.displayName == "Finder Pick.db" && added?.sqlite?.fileBookmark != nil && again?.id == added?.id
                  && app.library.connections.count == before + 1, "\(String(describing: added?.displayName))")
        check("sqlite: a saved connection is found by its file’s path", SQLiteFileOpening.savedConnection(for: fresh, in: app.library.library)?.id == added?.id)
        let moved = SampleSQLite.folder.appendingPathComponent("Finder Pick Moved.db")
        if (try? FileManager.default.moveItem(at: fresh, to: moved)) != nil {
            check("sqlite: …or, once the file has moved, by where its bookmark finds it",
                  SQLiteFileOpening.savedConnection(for: moved, in: app.library.library)?.id == added?.id)
        }
        let kept = LaunchHandoff.databaseFiles([SQLiteFileOpening.GivenFile(sample)]).forNewCopy.flatMap(LaunchHandoff.init)
        let keptPath = if case let .databaseFiles(files)? = kept { files.first?.url.path } else { String?.none }
        check("sqlite: files from Finder that wait for an update’s restart reach the new copy, by their bookmarks", sameFile(keptPath, sample),
              keptPath ?? "")
    }

    // MARK: The sample in a SQLite window

    /// "Pug Shop (SQLite)" opened in a SQLite window: its explorer, the Details pane's statements, and attaching and
    /// detaching another file.
    private static func checkSQLiteConnectedWindow(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window,
              let saved = app.library.connections.first(where: { $0.kind == .sqlite && $0.displayName == SampleSQLite.name }) else {
            check("sqlite window: the sample connection is saved", false)
            return
        }
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        guard let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? SQLiteWindowController, let nsWindow = controller.window,
              let open = controller.workspace.connection(saved.id) else {
            check("sqlite window: a SQLite connection opens in a SQLite window", false, "\(app.windows.map(\.kind))")
            return
        }
        let connected = await waitFor(15) { open.sqliteSession != nil && open.explorerRoots != nil }
        let titled = await waitFor { nsWindow.title == SampleSQLite.name }
        check("sqlite window: a SQLite connection chosen in a MongoDB window opens its database in a SQLite window, titled with the connection’s name",
              connected && titled && controller.kind == .sqlite, "\(open.state) \(nsWindow.title)")
        let roots = open.explorerRoots ?? []
        check("sqlite window: the explorer lists main and temp, temp marked as temporary",
              roots.map(\.title) == ["main", "temp"] && roots.last?.badges.map(\.text) == ["Temporary"], roots.map(\.title).joined(separator: ", "))
        guard let main = roots.first else { return }
        func children(_ node: RelationalExplorerNode) async -> [RelationalExplorerNode] {
            if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
            return open.explorerChildren[node.id] ?? []
        }
        let folders = await children(main)
        check("sqlite window: a database holds its tables, views, virtual tables, indexes, triggers and SQLite’s own tables",
              folders.map(\.kind) == ["tables", "views", "virtualTables", "indexes", "triggers", "systemTables"], folders.map(\.kind).joined(separator: ", "))
        func folder(_ kind: SQLiteExplorerKind) async -> [RelationalExplorerNode] {
            guard let node = folders.first(where: { $0.kind == kind.rawValue }) else { return [] }
            return await children(node)
        }
        let tables = await folder(.tables)
        let badges = Dictionary(tables.map { ($0.title, $0.badges.map(\.text).sorted()) }, uniquingKeysWith: { first, _ in first })
        check("sqlite window: …its tables, STRICT and WITHOUT ROWID ones marked",
              tables.map(\.title) == ["customers", "order_items", "orders", "products"] && badges["customers"] == ["STRICT"]
                  && badges["order_items"] == ["STRICT", "WITHOUT ROWID"] && badges["products"] == ["WITHOUT ROWID"] && badges["orders"] == [],
              "\(badges)")
        let virtual = await folder(.virtualTables)
        var hasShadowTables = false
        if let table = virtual.first { hasShadowTables = await children(table).contains { $0.kind == SQLiteExplorerKind.shadowTables.rawValue } }
        check("sqlite window: …a full-text table among the virtual tables, with its module and its shadow tables",
              virtual.map(\.title) == ["product_search"] && virtual.first.map { SQLiteExplorerTree.traits(of: $0).contains(.virtual) } == true
                  && virtual.first?.values["module"] == "fts5" && hasShadowTables,
              virtual.map(\.title).joined(separator: ", "))
        let views = await folder(.views)
        let indexes = await folder(.indexes)
        let triggers = await folder(.triggers)
        check("sqlite window: …its views, indexes and triggers",
              views.map(\.title) == ["open_orders"] && Set(indexes.map(\.title)).isSuperset(of: ["idx_customers_email_domain", "idx_orders_customer", "idx_orders_open"])
                  && triggers.map(\.title) == ["orders_touch"],
              (views + indexes + triggers).map(\.title).joined(separator: ", "))

        // The Details pane's Definition: the statement as SQLite keeps it.
        if let orders = tables.first(where: { $0.title == "orders" }), let trigger = triggers.first {
            let selection = RelationalTreeSelection.node(saved.id, orders)
            let details = try? await controller.readExplorerDetails(for: selection, connection: open)
            let model = SQLiteExplorerDetailsModel.of(controller.workspace)
            let tableDefinition = model.definition(for: selection) ?? ""
            check("sqlite window: Details show a table’s CREATE TABLE as SQLite keeps it, and find its rows by its INTEGER PRIMARY KEY",
                  tableDefinition.hasPrefix("CREATE TABLE orders") && details?.rowIdentity == ["id"] && details?.rowIDName == nil, tableDefinition)
            let triggerSelection = RelationalTreeSelection.node(saved.id, trigger)
            _ = try? await controller.readExplorerDetails(for: triggerSelection, connection: open)
            let triggerDefinition = model.definition(for: triggerSelection) ?? ""
            check("sqlite window: …and a trigger’s CREATE TRIGGER", triggerDefinition.hasPrefix("CREATE TRIGGER orders_touch"), triggerDefinition)
            check("sqlite window: …and no Description section, since SQLite keeps no descriptions", controller.explorerEditsDescriptions)
        }

        // Attach Database…'s sheet, then Detach Database….
        check("sqlite window: Attach Database… can be chosen once a database is open, Detach Database… only with an attached one in front",
              isEnabled(#selector(SQLiteWindowController.attachSQLiteDatabase(_:)), in: nsWindow)
                  && !isEnabled(#selector(SQLiteWindowController.detachSQLiteDatabase(_:)), in: nsWindow))
        let archive = SampleSQLite.folder.appendingPathComponent("Pug Shop Archive.sqlite")
        if let made = try? await SQLiteConnector().createDatabase(at: archive), let session = try? await SQLiteConnector().open(made) {
            _ = try? await session.execute("CREATE TABLE old_orders (id INTEGER PRIMARY KEY, total REAL NOT NULL)", in: "main")
            await session.disconnect()
        }
        let taken = (open.databases ?? []).map(\.name)
        let sheet = SQLiteAttachSheetModel(connection: open, file: archive, name: SQLiteAttaching.unusedSchemaName(for: archive, besides: taken), taken: taken)
        let attached = await sheet.attach()
        let kept = app.library[saved.id]?.sqlite?.attachments.map(\.schemaName) ?? []
        check("sqlite window: Attach Database… attaches a file under a name made from its own, lists it in the explorer, and keeps it for next time",
              attached && sheet.name == "pug_shop_archive" && (open.databases ?? []).map(\.name).contains("pug_shop_archive")
                  && (open.explorerRoots ?? []).map(\.title).contains("pug_shop_archive") && kept == ["pug_shop_archive"],
              "\(sheet.problem ?? "") \(kept)")
        await SQLiteAttaching.detach("pug_shop_archive", from: open, over: nsWindow)
        check("sqlite window: Detach Database… lets it go, and forgets it in the connection’s settings",
              !(open.databases ?? []).map(\.name).contains("pug_shop_archive") && app.library[saved.id]?.sqlite?.attachments.isEmpty == true)

        controller.workspace.disconnect(saved.id)
        nsWindow.close()
    }

    // MARK: Plans and tools

    /// Plans through the shared plan support, and the Database Properties, Database Settings and Maintenance tabs on the
    /// sample, through their models. The review sheets aren't shown (their SQL is colored by SQLite's syntax, which comes
    /// with the catalog's last part): their changes run through the review's own runner.
    private static func checkSQLitePlansAndTools(app: AppModel, from mongoWindow: MainWindowController, sample: URL) async {
        guard let mongoNSWindow = mongoWindow.window,
              let saved = app.library.connections.first(where: { $0.kind == .sqlite && $0.displayName == SampleSQLite.name }) else { return }
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        guard let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? SQLiteWindowController, let nsWindow = controller.window,
              let open = controller.workspace.connection(saved.id) else {
            check("sqlite tools: the sample opens in a SQLite window", false)
            return
        }
        defer {
            controller.workspace.disconnect(saved.id)
            nsWindow.close()
        }
        guard await waitFor(15, { open.sqliteSession != nil }), let session = open.sqliteSession else {
            check("sqlite tools: the sample opens in a SQLite window", false, "\(open.state)")
            return
        }
        func value(_ sql: String) async -> String? { (try? await session.query(sql, in: "main"))?.rows.first?.first ?? nil }

        // Plans: estimated, actual behind a savepoint, files, comparison.
        let support = open.planSupport
        check("sqlite plans: a SQLite connection shows plans, saved as JSON files of PuggleDB’s own",
              support != nil && support?.planFileTypes == [.json] && support?.planFileKind == "SQLite plan")
        if let support {
            func nodes(_ node: RelationalPlanNode?) -> [RelationalPlanNode] { node.map { [$0] + $0.children.flatMap(nodes) } ?? [] }
            let estimated = try? await session.withConnection(to: "main") { connection in
                try await support.explain("SELECT * FROM orders WHERE customer_id = 1", analyze: false, on: connection)
            }
            let steps = estimated?.plan.statements.flatMap { nodes($0.root) } ?? []
            let search = steps.first { $0.symbol == "indexSearch" || $0.symbol == "coveringIndexSearch" }
            check("sqlite plans: Show Estimated Plan reads SQLite’s plan: a search of orders’ index for a customer, with what the step does and its icon",
                  estimated?.plan.isActual == false && search.map { support.operatorDescription(of: $0) != nil && support.iconName(of: $0) != nil } == true,
                  steps.map(\.symbol).joined(separator: ", "))
            let before = await value("SELECT count(*) FROM order_items")
            let actual = try? await session.withConnection(to: "main") { connection in
                try await support.explain("DELETE FROM order_items", analyze: true, on: connection)
            }
            let after = await value("SELECT count(*) FROM order_items")
            check("sqlite plans: Show Actual Plan runs the statement behind a savepoint that’s rolled back to: it counts what ran, and changes nothing",
                  actual?.plan.isActual == true && actual?.wasRolledBack == true && before != nil && before == after, "\(before ?? "nil") → \(after ?? "nil")")
            if let plan = estimated?.plan, let first = plan.statements.first {
                let reread = try? support.plan(fromFile: support.fileData(of: plan))
                check("sqlite plans: a plan saves as a file and opens again, reads as SQLite prints it, and matches itself step for step",
                      reread?.statements.count == plan.statements.count && support.readableSource(of: plan).contains("QUERY PLAN")
                          && !support.compare(first, first, ignoringDatabase: true).isEmpty)
            }
        }

        // Database Properties.
        controller.workspace.treeSelections = []
        controller.workspace.treeSelection = nil
        let toolCommands = [#selector(SQLiteWindowController.showDatabaseProperties(_:)), #selector(SQLiteWindowController.showServerSettings(_:)),
                            #selector(SQLiteWindowController.showSQLiteMaintenance(_:)), #selector(SQLiteWindowController.backUpDatabase(_:))]
        check("sqlite tools: Database Properties, Database Settings, Maintenance and Back Up Database… can be chosen once a database is open",
              toolCommands.allSatisfy { isEnabled($0, in: nsWindow) })
        controller.showDatabaseProperties(nil)
        if let properties = controller.workspace.selectedTab?.model as? SQLiteDatabasePropertiesModel, await properties.load(), let facts = properties.properties {
            check("sqlite tools: Database Properties shows main’s file, its journal mode, and how many objects of each kind it holds",
                  properties.database == "main" && sameFile(facts.path, sample) && facts.journalMode.uppercased() == "WAL" && facts.objects.tables >= 4
                      && facts.objects.virtualTables == 1 && facts.objects.views == 1 && facts.objects.triggers == 1, "\(facts.objects)")
            let measured = await properties.measureSizes()
            check("sqlite tools: …and measures each table’s and index’s size", measured && properties.sizes?.contains { $0.name == "orders" } == true,
                  properties.sizeProblem ?? "")
        } else {
            check("sqlite tools: Database Properties opens on main and reads it", false)
        }

        // Database Settings.
        controller.showServerSettings(nil)
        if let settings = controller.workspace.selectedTab?.model as? SQLiteDatabaseSettingsModel, await settings.load(), let values = settings.values {
            check("sqlite tools: Database Settings reads main’s settings: WAL, UTF-8, and foreign keys on as PuggleDB opens its connections",
                  values[.journalMode] == "WAL" && values[.encoding] == "UTF-8" && values[.foreignKeys] == "ON", "\(values)")
            check("sqlite tools: …it changes those kept in the file, and only shows the encoding and each connection’s own",
                  settings.isEditable(.userVersion) && settings.isEditable(.journalMode) && !settings.isEditable(.encoding) && !settings.isEditable(.foreignKeys))
            settings.drafts[.pageSize] = "1000"
            let refused = settings.changeProblem != nil
            settings.revert()
            settings.drafts[.userVersion] = "7"
            let changes = (try? settings.changes()) ?? []
            let review = settings.review(of: changes)
            var changed = false
            if let review { changed = (try? await review.connection.runChange(review.change)) != nil }
            await settings.load()
            check("sqlite tools: …a page size SQLite doesn’t take is refused before anything runs, and a new user version is shown as SQL, then made",
                  refused && changes.count == 1 && review?.change.statements == changes.first?.statements && changed && settings.values?[.userVersion] == "7",
                  "\(changes.map(\.statements)) \(settings.values?[.userVersion] ?? "")")
        } else {
            check("sqlite tools: Database Settings opens on main and reads it", false)
        }

        // Maintenance: the checks, a checkpoint, VACUUM and ANALYZE, and copies.
        controller.showSQLiteMaintenance(nil)
        guard let maintenance = controller.workspace.selectedTab?.model as? SQLiteMaintenanceModel, await maintenance.load() else {
            check("sqlite tools: Maintenance opens on main and reads it", false)
            return
        }
        maintenance.check(.integrity)
        await maintenance.waitUntilDone()
        let integrity = maintenance.finding
        maintenance.check(.quick, table: "orders")
        await maintenance.waitUntilDone()
        let quick = maintenance.finding
        maintenance.checkForeignKeys()
        await maintenance.waitUntilDone()
        let keys = maintenance.finding
        check("sqlite tools: Maintenance’s integrity check, a table’s quick check and the foreign key check find nothing wrong with the sample",
              integrity == .check(.integrity, table: nil, SQLiteMaintenance.CheckResult(problems: []))
                  && quick == .check(.quick, table: "orders", SQLiteMaintenance.CheckResult(problems: []))
                  && keys == .foreignKeys(table: nil, SQLiteMaintenance.ForeignKeyCheckResult(problems: [])),
              "\(String(describing: integrity)) \(maintenance.notice?.text ?? "")")
        maintenance.checkpointMode = .truncate
        maintenance.checkpoint()
        await maintenance.waitUntilDone()
        check("sqlite tools: …a WAL checkpoint copies the log into the file", maintenance.isWAL && maintenance.notice?.isError == false
              && maintenance.notice?.text.hasPrefix("Copied") == true, maintenance.notice?.text ?? "")
        let vacuum = maintenance.review(of: .vacuum)
        var vacuumed = false
        if let vacuum { vacuumed = (try? await vacuum.connection.runChange(vacuum.change)) != nil }
        let analyze = maintenance.review(of: .analyze(.table("orders")))
        var analyzed = false
        if let analyze { analyzed = (try? await analyze.connection.runChange(analyze.change)) != nil }
        let statistics = await value("SELECT count(*) FROM main.sqlite_stat1 WHERE tbl = 'orders'")
        await maintenance.load()
        check("sqlite tools: …VACUUM and a table’s ANALYZE are shown as SQL first, then made: no free pages are left, and the planner has statistics",
              vacuum?.change.statements == [SQLiteMaintenance.statement(.vacuum, schema: "main")] && vacuumed && analyzed
                  && maintenance.properties?.freePages == 0 && (Int(statistics ?? "") ?? 0) > 0, "\(vacuumed) \(analyzed) \(statistics ?? "nil")")
        let copies = [(SQLiteBackup.Method.backup, SampleSQLite.folder.appendingPathComponent("Pug Shop copy.sqlite")),
                      (SQLiteBackup.Method.vacuumInto, SampleSQLite.folder.appendingPathComponent("Pug Shop compact.sqlite"))]
        var notices: [String] = []
        var counts: [String] = []
        for (method, file) in copies {
            maintenance.backupMethod = method
            maintenance.backUp(to: file)
            await maintenance.waitUntilDone()
            notices.append(maintenance.notice.map { ($0.isError ? "error: " : "") + $0.text } ?? "")
            if let profile = try? SQLiteConnector().profile(forFileAt: file, readOnly: true), let copy = try? await SQLiteConnector().open(profile) {
                counts.append(((try? await copy.query("SELECT count(*) FROM orders", in: "main"))?.rows.first?.first ?? nil) ?? "")
                await copy.disconnect()
            }
        }
        let orders = await value("SELECT count(*) FROM orders") ?? "-"
        check("sqlite tools: Back Up Database… copies the database with SQLite’s backup API or VACUUM INTO, into files that open with every order",
              notices.allSatisfy { $0.hasPrefix("Saved a copy") } && counts == [orders, orders], "\(notices) \(counts)")
    }

    // MARK: Consoles and structure

    /// A console on the sample (statements one at a time, its own EXPLAIN QUERY PLAN as its plan), and a table's
    /// structure: a column added in place, then changed by a rebuild that keeps the rows, keys, indexes, triggers and
    /// views; New Table and Duplicate Table's statements. Changes run through the review's runner, as Run runs them.
    private static func checkSQLiteConsoleAndStructure(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window,
              let saved = app.library.connections.first(where: { $0.kind == .sqlite && $0.displayName == SampleSQLite.name }) else { return }
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        guard let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? SQLiteWindowController, let nsWindow = controller.window,
              let open = controller.workspace.connection(saved.id) else { return }
        defer {
            controller.workspace.disconnect(saved.id)
            nsWindow.close()
        }
        guard await waitFor(15, { open.sqliteSession != nil }), let session = open.sqliteSession, let dialect = open.dialect as? SQLiteDialect else {
            check("sqlite console: the sample opens in a SQLite window", false, "\(open.state)")
            return
        }
        func value(_ sql: String) async -> String? { (try? await session.query(sql, in: "main"))?.rows.first?.first ?? nil }
        let workspace = controller.workspace

        // A console.
        let console = workspace.openConsole(in: open, database: "main")
        func run(_ script: String) async -> Bool {
            console.script = script
            console.runAll()
            try? await Task.sleep(for: .milliseconds(30))
            return await waitFor(30) { !console.isBusy && console.lastRun != nil }
        }
        let ran = await run("SELECT count(*) FROM orders;\nEXPLAIN QUERY PLAN SELECT * FROM orders WHERE customer_id = 1;")
        let count = console.results.first?.rows.first?.first ?? nil
        let orderCount = await value("SELECT count(*) FROM orders")
        check("sqlite console: Run All runs each statement, and the console’s own EXPLAIN QUERY PLAN becomes its estimated plan",
              ran && console.lastRun?.outcome == .succeeded && console.results.count == 1 && count == orderCount
                  && console.plan?.plan?.isActual == false && console.plan?.title == "Estimated Plan",
              "\(console.results.count) \(count ?? "nil") \(console.plan?.title ?? "no plan")")
        let failed = await run("SELECT * FROM no_such_table;")
        check("sqlite console: a statement SQLite refuses fails the run", failed && console.lastRun?.outcome == .failed)
        workspace.closeTabs { $0.console === console }

        // A table's structure: a column added in place, then a rebuild.
        let orders = RelationalObjectRef(database: "main", schema: "", name: "orders")
        let structure = workspace.openStructure(orders, in: open)
        _ = await waitFor(15) { structure.details != nil }
        guard let details = structure.details, let kind = structure.structureKind, let runner = RelationalConnectionChangeRunner(open) else {
            check("sqlite structure: a table’s structure opens", false)
            return
        }
        check("sqlite structure: a table’s structure has columns, keys, indexes, constraints, triggers and storage, and can be changed",
              structure.sections == [.columns, .keys, .indexes, .constraints, .triggers, .storage] && structure.canChange && !structure.togglesTriggers
                  && structure.formWords.numberedColumn == "AUTOINCREMENT")
        let before = await value("SELECT count(*) FROM orders")
        let add = try? await kind.plan([.addColumn(RelationalColumnDraft(name: "gift_note", type: "TEXT"))], for: details, session: session)
        var added = false
        if let add, !add.requiresRebuild { added = (try? await runner.runChange(kind.change(for: add, database: "main"))) != nil }
        guard let changed = try? await dialect.catalog.details(of: orders, session: session) else { return }
        let rebuild = try? await kind.plan([.alterColumn(name: "gift_note", draft: RelationalColumnDraft(name: "gift_note", type: "VARCHAR(40)"))],
                                           for: changed, session: session)
        let rebuildChange = rebuild.map { kind.change(for: $0, database: "main") }
        var rebuilt = false
        if let rebuildChange, rebuild?.requiresRebuild == true { rebuilt = (try? await runner.runChange(rebuildChange)) != nil }
        let kept = await value("SELECT count(*) FROM orders") == before && before != nil
        let objects = await value("SELECT count(*) FROM sqlite_schema WHERE name IN ('orders_touch', 'idx_orders_customer', 'idx_orders_open', 'open_orders')")
        let keys = await value("SELECT count(*) FROM pragma_foreign_key_check")
        let column = await value("SELECT type FROM pragma_table_info('orders') WHERE name = 'gift_note'")
        check("sqlite structure: a column is added in place, and a change ALTER TABLE can’t make rebuilds the table on a connection of its own, keeping its rows, trigger, indexes and view",
              added && rebuilt && rebuildChange?.usesOwnConnection == true && rebuildChange?.mode == .eachOnItsOwn && kept && objects == "4" && keys == "0"
                  && column == "VARCHAR(40)",
              "\(added) \(rebuilt) \(objects ?? "nil") \(keys ?? "nil") \(column ?? "nil") \(rebuild?.notes ?? [])")
        let settings = try? await kind.settings(of: details, session: session)
        check("sqlite structure: Storage says how a table keeps its rows and whether it’s STRICT",
              settings?.storage.contains { $0.title == "Rows kept by" && $0.value.hasPrefix("rowid") } == true
                  && settings?.storage.contains { $0.title == "Types" && $0.value.hasPrefix("Flexible") } == true,
              (settings?.storage ?? []).map(\.value).joined(separator: " | "))
        workspace.closeTabs { $0.structure === structure }

        // New Table and Duplicate Table write a key and checks into CREATE TABLE, as SQLite needs.
        let form = RelationalNewTableForm(schema: "main", types: dialect.ddlOptions.columnTypes, capabilities: dialect.capabilities)
        form.name = "pug_toys"
        let made = form.statements(dialect: dialect, database: "main")
        var madeRan = true
        for statement in made where (try? await session.execute(statement, in: "main")) == nil { madeRan = false }
        let madeKey = await value("SELECT count(*) FROM pragma_table_info('pug_toys') WHERE pk > 0")
        let items = RelationalObjectRef(database: "main", schema: "", name: "order_items")
        var copied = false
        if let source = try? await dialect.catalog.details(of: items, session: session) {
            let copy = RelationalTableDuplicate.statements(copying: source, to: RelationalObjectRef(database: "main", schema: "", name: "order_items_copy"),
                                                           rows: true, identity: nil, dialect: dialect)
            copied = true
            for statement in copy where (try? await session.execute(statement, in: "main")) == nil { copied = false }
        }
        let copyOptions = await value("SELECT wr || strict FROM pragma_table_list WHERE schema = 'main' AND name = 'order_items_copy'")
        let copyRows = await value("SELECT count(*) FROM order_items_copy")
        let itemRows = await value("SELECT count(*) FROM order_items")
        check("sqlite structure: New Table makes its key inside CREATE TABLE, and Duplicate Table copies a STRICT WITHOUT ROWID table with its key and rows",
              made.count == 1 && madeRan && madeKey == "1" && copied && copyOptions == "11" && copyRows == itemRows,
              "\(made) \(copyOptions ?? "nil") \(copyRows ?? "nil")")
    }

    // MARK: Attached databases

    private static func checkSQLiteAttachNames() {
        func name(_ file: String, besides taken: [String] = ["main", "temp"]) -> String {
            SQLiteAttaching.unusedSchemaName(for: URL(fileURLWithPath: "/Users/pug/Data/\(file)"), besides: taken)
        }
        check("sqlite: an attached file is named after it, as a plain name no other database has",
              name("Shop Archive.sqlite") == "shop_archive" && name("Shop Archive.sqlite", besides: ["main", "temp", "shop_archive"]) == "shop_archive_2"
                  && name("2025.db") == "attached_2025" && name("main.db") == "main_2",
              [name("Shop Archive.sqlite"), name("2025.db"), name("main.db")].joined(separator: ", "))
        check("sqlite: SQLite’s own databases’ names, names taken and no name are turned away",
              SQLiteAttaching.problem(with: "temp", besides: []) != nil && SQLiteAttaching.problem(with: "Archive", besides: ["archive"]) != nil
                  && SQLiteAttaching.problem(with: " ", besides: []) != nil && SQLiteAttaching.problem(with: "archive", besides: ["main", "temp"]) == nil)
    }

    // MARK: An empty SQLite window and the menu bar

    private static func checkSQLiteWindowMenus(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        let opened = app.openWindow(.sqlite, from: mongoNSWindow)
        guard let window = opened as? SQLiteWindowController, let nsWindow = window.window else {
            check("sqlite: an empty SQLite window opens", false, "\(opened.kind)")
            opened.window?.close()
            return
        }
        check("sqlite: an empty SQLite window opens, keeping its frame under its own autosave name",
              window.kind == .sqlite && app.sqliteWindows.contains { $0 === window } && nsWindow.frameAutosaveName == "PuggleDBSQLiteWindow",
              nsWindow.frameAutosaveName)
        typealias Q = RelationalWindowController
        typealias L = SQLiteWindowController
        typealias M = MySQLWindowController
        typealias S = SQLServerWindowController
        typealias W = MainWindowController
        typealias R = RedisWindowController
        typealias P = PostgresWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        func title(_ action: Selector) -> String? { menuItem(action)?.title }
        func hidden(_ action: Selector) -> Bool { menuItem(action)?.isHidden == true }
        func shown(_ action: Selector) -> Bool { menuItem(action)?.isHidden == false }
        func menuTitle(holding action: Selector) -> String? {
            NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == action } == true }?.title
        }

        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.sqlite)
        check("sqlite: a SQLite window’s menu bar has Table and Row menus, and Attach and Detach Database… in the Connection menu",
              menuTitle(holding: #selector(Q.showStructure(_:))) == "Table" && menuTitle(holding: #selector(Q.submitChanges(_:))) == "Row"
                  && menuTitle(holding: #selector(L.attachSQLiteDatabase(_:))) == "Connection" && menuTitle(holding: #selector(L.detachSQLiteDatabase(_:))) == "Connection",
              menuTitle(holding: #selector(Q.showStructure(_:))) ?? "")
        let names: [(Selector, String)] = [
            (#selector(Q.runQuery(_:)), "Run Statement"), (#selector(Q.runScript(_:)), "Run All"), (#selector(Q.explainQuery(_:)), "Show Estimated Plan"),
            (#selector(Q.explainAnalyze(_:)), "Show Actual Plan"), (#selector(Q.restoreSQLFile(_:)), "Run SQL File…"), (#selector(Q.insertDocument(_:)), "Add Row"), (#selector(Q.countDocuments(_:)), "Count Rows"),
            (#selector(Q.clearQuery(_:)), "Clear Filter"), (#selector(Q.openSelectedCollection(_:)), "Open Table in New Tab"),
            (#selector(Q.newConsole(_:)), "New Console"), (#selector(Q.addView(_:)), "New View…"),
            (#selector(L.attachSQLiteDatabase(_:)), "Attach Database…"), (#selector(L.detachSQLiteDatabase(_:)), "Detach Database…"),
            (#selector(L.showServerSettings(_:)), "Database Settings"), (#selector(L.showDatabaseProperties(_:)), "Database Properties"),
            (#selector(L.backUpDatabase(_:)), "Back Up Database…"), (#selector(L.showSQLiteMaintenance(_:)), "Maintenance"),
            (#selector(L.checkSQLiteIntegrity(_:)), "Check Integrity"), (#selector(L.vacuumSQLiteDatabase(_:)), "Vacuum…"),
            (#selector(L.checkTables(_:)), "Check Table…"), (#selector(L.analyzeTables(_:)), "Analyze Table…"),
            (#selector(L.rebuildIndexes(_:)), "Rebuild Indexes…"),
        ]
        let misnamed = names.filter { title($0.0) != $0.1 || !shown($0.0) }.map { title($0.0) ?? "\($0.0)" }
        check("sqlite: …names the commands it shares as SQLite does, and shows them", misnamed.isEmpty, misnamed.joined(separator: ", "))
        let unused: [Selector] = [
            #selector(Q.runBatch(_:)), #selector(Q.toggleScriptCommands(_:)), #selector(Q.toggleClientStatistics(_:)), #selector(Q.resetClientStatistics(_:)),
            #selector(Q.checkSyntax(_:)), #selector(Q.showSessionOptions(_:)), #selector(Q.toggleActualPlan(_:)),
            #selector(Q.toggleLiveQueryStatistics(_:)), #selector(Q.newSchema(_:)), #selector(Q.dropSchema(_:)), #selector(Q.addDatabase(_:)),
            #selector(Q.dropDatabase(_:)), #selector(Q.executeProcedure(_:)),
        ]
        check("sqlite: …hides the SQL windows’ commands SQLite has no use for (batches, schemas, new databases, procedures…)", unused.allSatisfy(hidden),
              unused.filter { !hidden($0) }.map { title($0) ?? "" }.joined(separator: ", "))
        let foreign: [Selector] = [
            #selector(W.openShell(_:)), #selector(W.addCollection(_:)), #selector(R.newKey(_:)), #selector(R.flushDatabase(_:)), #selector(P.openReferencingRows(_:)),
            #selector(S.restoreDatabase(_:)), #selector(S.showAgent(_:)), #selector(S.showQueryStore(_:)), #selector(M.showInnoDBStatus(_:)),
            #selector(M.showTopQueries(_:)), #selector(M.useDatabase(_:)), #selector(M.optimizeTables(_:)), #selector(S.updateStatistics(_:)),
        ]
        check("sqlite: …and the other kinds’ own commands", foreign.allSatisfy(hidden), foreign.filter { !hidden($0) }.map { title($0) ?? "" }.joined(separator: ", "))
        let objects = all.filter { $0.action == #selector(Q.newObject(_:)) }
        let shownObjects = Set(objects.filter { !$0.isHidden }.compactMap { $0.representedObject as? String })
        check("sqlite: New Object offers SQLite’s kinds: indexes and triggers", shownObjects == ["index", "trigger"], shownObjects.sorted().joined(separator: ", "))
        check("sqlite: with no database open, Attach and Detach Database… can’t be chosen",
              !isEnabled(#selector(L.attachSQLiteDatabase(_:)), in: nsWindow) && !isEnabled(#selector(L.detachSQLiteDatabase(_:)), in: nsWindow))

        // File ▸ Open… and New SQLite Database… are in every window's menu bar; Attach and Detach only in SQLite's.
        var missing: [String] = []
        for kind in [DatabaseKind.mongoDB, .postgreSQL, .redis, .sqlServer, .mySQL, .sqlite] {
            MenuBuilder.follow(kind)
            if !shown(#selector(AppDelegate.openDatabaseFile(_:))) || !shown(#selector(AppDelegate.newSQLiteDatabase(_:))) { missing.append(kind.displayName) }
            if kind != .sqlite, !hidden(#selector(L.attachSQLiteDatabase(_:))) { missing.append("Attach in \(kind.displayName)") }
        }
        check("sqlite: File ▸ Open… and New SQLite Database… are in every window’s menu bar, and SQLite’s own commands only in SQLite windows’",
              missing.isEmpty && menuTitle(holding: #selector(AppDelegate.openDatabaseFile(_:))) == "File", missing.joined(separator: ", "))

        let shifted: [String: String] = ["{": "[", "}": "]", "<": ",", ">": ".", "?": "/", ":": ";", "\"": "'", "|": "\\", "+": "=", "_": "-", "~": "`"]
        func shortcut(_ item: NSMenuItem) -> String {
            var modifiers = item.keyEquivalentModifierMask
            var key = item.keyEquivalent
            if key.lowercased() != key {
                modifiers.insert(.shift)
                key = key.lowercased()
            }
            if let unshifted = shifted[key] {
                modifiers.insert(.shift)
                key = unshifted
            }
            var text = ""
            if modifiers.contains(.control) { text += "⌃" }
            if modifiers.contains(.option) { text += "⌥" }
            if modifiers.contains(.shift) { text += "⇧" }
            if modifiers.contains(.command) { text += "⌘" }
            return text + (key == "\r" ? "↩" : key.uppercased())
        }
        let listed = KeyboardShortcutsSheet.groups.flatMap { $0.1 }.map { $0.1 }.joined(separator: " | ")
        let sqliteItems = all.filter { item in
            guard let action = item.action, !item.keyEquivalent.isEmpty else { return false }
            return MenuBuilder.owners(of: action).contains(.sqlite)
        }
        let unlisted = sqliteItems.filter { !listed.contains(shortcut($0)) }.map { "\($0.title) \(shortcut($0))" }
        check("sqlite: Keyboard Shortcuts lists every shortcut a SQLite window’s menus have, in groups of SQLite’s own",
              !sqliteItems.isEmpty && unlisted.isEmpty
                  && ["SQLite windows", "SQLite consoles", "SQLite tables"].allSatisfy { name in KeyboardShortcutsSheet.groups.contains { $0.0 == name } },
              unlisted.joined(separator: ", "))
        nsWindow.close()
    }

    // MARK: Helpers

    /// Whether a path is a file's, however either is written (`/private/var` and `/var`, `~`).
    private static func sameFile(_ path: String?, _ url: URL) -> Bool {
        guard let path, !path.isEmpty else { return false }
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
    }

    /// Whether a connection's file is one the self-test made.
    private static func isInSelfTestFolder(_ path: String) -> Bool {
        let folder = SampleSQLite.folder.resolvingSymlinksInPath().path + "/"
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().path.hasPrefix(folder)
    }
}

/// The names of the files SQLite keeps beside a database: its rollback journal, write-ahead log and the log's
/// shared-memory index.
private enum SQLiteFileNames {
    static let besideSuffixes = ["-journal", "-wal", "-shm"]
}

/// The open and save panels, answered in the person's place: what each panel asked for, and what's chosen.
private final class SQLitePanelAnswers {
    var asked: [SQLiteFilePanels.Request] = []
    /// The file an open panel chooses, nil for Cancel.
    var file: URL?
    /// Where a save panel makes a new database, nil for Cancel.
    var newDatabase: URL?
    /// The folder chosen when a database's folder is asked for.
    var folder: (URL) -> URL? = { $0 }

    func install() {
        SQLiteFilePanels.testAnswer = { [self] request in
            asked.append(request)
            switch request {
            case .file: return file
            case .newDatabase: return newDatabase
            case .folder(let wanted): return folder(wanted)
            }
        }
    }

    /// Where the last open panel for a file started.
    var lastStart: URL? {
        if case .file(let start)? = asked.last { start } else { nil }
    }
}
#endif
