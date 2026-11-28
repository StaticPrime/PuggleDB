#if DEBUG
import AppKit
import PuggleDBKit

/// Launch arguments for checking the app without clicking through it, all starting with `DB`:
/// `-DBSampleData YES` uses made-up sample connections to PuggleDB's in-memory sample server instead of the saved
/// connections, the keychain and real servers; `-DBSnapshot <file name>` writes a PNG of the window to the app's
/// temporary folder (and with `-DBSnapshotPrint YES` prints it as base64) and quits. The rest set up what the snapshot
/// shows (see `setUp`).
enum DebugLaunchOptions {
    static var defaults: UserDefaults { .standard }

    /// A launch argument's text exactly as given. (Through UserDefaults, `-DBQuery '{ a: 1 }'` would be read as a
    /// property list, not text.)
    static func rawArgument(_ name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-" + name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// Snapshots and the self-test always use the sample data, so automated runs never touch real connections, the
    /// keychain or any server.
    static var usesSampleData: Bool {
        defaults.bool(forKey: "DBSampleData") || isAutomated
    }

    /// A self-test or a snapshot: no Connection Manager at launch, no splash.
    static var isAutomated: Bool {
        defaults.bool(forKey: "DBSelfTest") || defaults.string(forKey: "DBSnapshot") != nil
    }

    /// A fresh folder for what sample runs keep (downloaded updates), so the real ones are never touched.
    static let sampleStorage = FileManager.default.temporaryDirectory
        .appendingPathComponent("PuggleDB Sample \(UUID().uuidString)", isDirectory: true)

    /// Settings for sample runs, emptied at launch so every run starts the same way.
    static let sampleDefaults: UserDefaults = {
        let name = "com.pugglesoft.PuggleDB.sample"
        let defaults = UserDefaults(suiteName: name) ?? .standard
        defaults.removePersistentDomain(forName: name)
        return defaults
    }()

    /// The sample connections, all to the in-memory sample server: one as it is, one read-only (as production should
    /// be), and one in a folder.
    static func makeSampleAppModel() -> AppModel {
        // `-DBLiveURI mongodb://…`: one connection to a real server instead (a throwaway one in Docker, say), with the
        // sample settings and nothing saved.
        if let uri = rawArgument("DBLiveURI"), let components = try? ConnectionString.parse(uri) {
            var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Live Test", color: .blue)
            profile.apply(components)
            let library = ConnectionLibrary(connections: [SavedConnection(mongoDB: profile)])
            let secrets = MemorySecretStore()
            if let password = components.password {
                Task { try? await secrets.setSecrets(ConnectionSecrets(password: password), for: profile.id) }
            }
            return AppModel(store: nil, secrets: secrets, connector: AppModel.liveConnector(), defaults: sampleDefaults, initialLibrary: library)
        }
        let server = SampleData.makeServer()
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: SystemDNSResolver(),
                                             appVersion: AboutView.shortVersion)
        let folder = ConnectionFolder(name: "Staging")
        func profile(_ name: String, _ host: String, _ color: ConnectionColor, readOnly: Bool = false, port: Int? = nil) -> ConnectionProfile {
            var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: name, color: color, isReadOnly: readOnly,
                                            endpoint: .hosts([HostAddress(host: host, port: port)]))
            profile.lastConnectedAt = Date().addingTimeInterval(-3600 * 26)
            return profile
        }
        let library = ConnectionLibrary(folders: [folder], connections: [
            SavedConnection(mongoDB: profile("Pug Shop (local)", "localhost", .green)),
            SavedConnection(mongoDB: profile("Pug Shop (production)", "db.pugshop.example", .red, readOnly: true)),
            SavedConnection(mongoDB: profile("Analytics", "analytics.example", .purple, port: 27018), folderID: folder.id),
        ])
        return AppModel(store: nil, secrets: MemorySecretStore(), connector: connector, defaults: sampleDefaults, initialLibrary: library,
                        queries: sampleQueries(connection: library.connections[0]))
    }

    /// A few saved queries and some history on the sample connection, kept in memory only.
    private static func sampleQueries(connection: SavedConnection) -> QueryLibraryModel {
        let model = QueryLibraryModel(libraryStore: nil, historyStore: nil)
        func target(_ database: String, _ collection: String? = nil) -> QueryTarget {
            QueryTarget(connectionID: connection.id, connectionName: connection.name, database: database, collection: collection)
        }
        model.edit { library in
            let reports = library.addFolder(named: "Reports")
            let clinic = library.addFolder(named: "Pet Clinic")
            library.save(SavedQuery(name: "Gold and Platinum customers", body: .find(QueryText(filter: #"{ "loyalty.tier": { $in: ["Gold", "Platinum"] } }"#,
                                                                                                sort: #"{ "loyalty.points": -1 }"#)),
                                    target: target("shop", "customers")))
            library.save(SavedQuery(name: "Revenue by month", folderID: reports.id, body: .aggregation(AggregationQuery(stages: [
                PipelineStage(operatorName: "$match", body: "{\n  status: \"delivered\"\n}"),
                PipelineStage(operatorName: "$group", body: "{\n  _id: { $dateToString: { format: \"%Y-%m\", date: \"$orderedAt\" } },\n  revenue: { $sum: \"$total\" },\n  orders: { $sum: 1 }\n}"),
                PipelineStage(operatorName: "$sort", body: "{\n  _id: 1\n}"),
            ])), target: target("shop", "orders")))
            library.save(SavedQuery(name: "Pugs due a checkup", folderID: clinic.id, body: .find(QueryText(filter: #"{ breed: "Pug" }"#, sort: "{ name: 1 }")),
                                    target: target("petclinic", "pets")))
            library.save(SavedQuery(name: "Collection sizes", body: .script("db.getCollectionNames().forEach(name => {\n  print(name, db.getCollection(name).countDocuments())\n})"),
                                    target: target("shop")))
        }
        model.record(.find(QueryText(filter: #"{ vip: true }"#)), target: target("shop", "customers"))
        model.record(.find(QueryText(filter: #"{ "address.city": "Portland" }"#, sort: "{ createdAt: -1 }")), target: target("shop", "customers"))
        return model
    }

    static func runIfRequested(_ delegate: AppDelegate) {
        guard let name = defaults.string(forKey: "DBSnapshot") else {
            if usesSampleData, !defaults.bool(forKey: "DBSelfTest") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { setUp(delegate) } }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { setUp(delegate) }
        let delay = defaults.double(forKey: "DBSnapshotDelay") > 0 ? defaults.double(forKey: "DBSnapshotDelay") : 2.6
        // A timer in the common modes fires while a menu is open, too.
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { snapshot(name, delegate: delegate) } }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// `-DBConnect 1` connects to a sample connection (1-based; `all` for every one); `-DBOpen shop.orders` opens a
    /// collection; `-DBView tree|table|json` picks its view; `-DBQuery '{ … }'`, `-DBProjection`, `-DBSort` set the query
    /// bar before it runs; `-DBBuilder YES` shows the visual query builder (with conditions, if a query was given);
    /// `-DBStepInto items` steps the table into a field; `-DBExpand YES` opens the tree's first document;
    /// `-DBSelectRow 2` selects a document; `-DBExplain YES` runs Explain; `-DBManager YES` (or `new`, `paste`,
    /// `editor`, `edit`) shows the Connection Manager on a page; `-DBEditorTab authentication|tls|ssh|proxy|advanced` picks
    /// the editor's tab (`-DBEditorFill YES` fills in sample SSH and proxy settings, with `-DBEditorKey path` and `-DBEditorPassphrase` for a key); `-DBTest YES` runs its Test Connection; `-DBInsert YES`, `-DBEdit YES`, `-DBFieldSheet edit|add|rename`,
    /// `-DBUpdateDialog YES` and `-DBIndexes YES` open those sheets; `-DBSettings YES` (or a pane), `-DBShowAbout YES`,
    /// `-DBShortcuts YES`; `-DBWindowWidth`/`-DBWindowHeight` size the window. `-DBTool` opens a tool on the opened
    /// collection, its database or its connection: `indexes`, `index-editor`, `validation`, `users`, `user-editor`,
    /// `roles`, `role-editor`, `status`, `operations`, `info`, `gridfs`, `export`, `export-csv`, `import`, `paste`,
    /// `stats`, `dbstats`, `jobs` (runs an export and shows Operations), `sql`, `sql-group`, `sql-join`, `schema` (with
    /// `-DBField path`), `compare`, `profiler` or `tasks`.
    static func setUp(_ delegate: AppDelegate) {
        guard let controller = delegate.windowController, let window = controller.window else { return }
        let app = delegate.app!
        if let width = Double(defaults.string(forKey: "DBWindowWidth") ?? ""),
           let height = Double(defaults.string(forKey: "DBWindowHeight") ?? "") ?? Optional(window.frame.height) {
            window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY, width: width, height: height), display: true)
        }
        if defaults.bool(forKey: "DBShowAbout") { AboutWindowController.show() }
        if defaults.bool(forKey: "DBShortcuts") { controller.showKeyboardShortcuts(nil) }
        if let pane = defaults.string(forKey: "DBSettings") {
            SettingsWindowController.show(app, pane: SettingsWindowController.Pane.allCases.first { $0.title.lowercased() == pane.lowercased() })
        }
        if let page = defaults.string(forKey: "DBManager") {
            switch page {
            case "new": ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
            case "paste": ConnectionManager.show(app: app, over: window, startingWith: .connectionString(
                "mongodb+srv://pug@cluster0.pugshop.example/shop?retryWrites=true&w=majority&appName=PugShop"))
            case "editor", "edit":
                if let first = app.library.connections.first {
                    ConnectionManager.show(app: app, over: window, startingWith: .edit(first.id))
                }
            default: ConnectionManager.show(app: app, over: window)
            }
            if case .editor(let editor)? = ConnectionManager.shownState?.page {
                if let name = defaults.string(forKey: "DBEditorTab"),
                   let tab = ConnectionEditorState.Tab.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) {
                    editor.tab = tab
                }
                if defaults.bool(forKey: "DBEditorFill") {
                    // Sample SSH and proxy settings, to see those tabs filled in.
                    editor.draft.profile.transport = .ssh
                    editor.draft.profile.ssh = SSHSettings(host: "bastion.example.com", username: "deploy", authMethod: .privateKey)
                    editor.draft.profile.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1080, username: "puggle")
                    // `-DBEditorKey path` (a file in the app's container) as the private key, with `-DBEditorPassphrase`; after
                    // the editor has read the saved secrets, which would replace them.
                    if let path = defaults.string(forKey: "DBEditorKey"), let key = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                        Task {
                            try? await Task.sleep(for: .milliseconds(500))
                            editor.draft.sshPrivateKey = key
                            editor.draft.profile.ssh?.privateKeyFileName = URL(fileURLWithPath: path).lastPathComponent
                            editor.draft.sshPrivateKeyPassphrase = defaults.string(forKey: "DBEditorPassphrase") ?? ""
                        }
                    }
                }
                if defaults.bool(forKey: "DBTest") { editor.test() }
            }
        }
        guard let connect = defaults.string(forKey: "DBConnect") else { return }
        let targets = connect == "all" ? app.library.connections : Int(connect).flatMap { index in
            app.library.connections.indices.contains(index - 1) ? [app.library.connections[index - 1]] : nil
        } ?? []
        for saved in targets { app.workspace.connect(saved) }
        guard let first = targets.first else { return }
        Task { @MainActor in
            // Wait for the connection and its databases.
            for _ in 0..<50 where app.workspace.connection(first.id)?.databases == nil {
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard let open = app.workspace.connection(first.id) else { return }
            for database in open.databases ?? [] where database.name == "shop" || database.name == "petclinic" {
                await database.loadCollections()
            }
            guard let target = defaults.string(forKey: "DBOpen"), let dot = target.firstIndex(of: ".") else { return }
            let namespace = CollectionNamespace(database: String(target[..<dot]), collection: String(target[target.index(after: dot)...]))
            app.workspace.treeSelection = .collection(open.id, namespace)
            guard let model = app.workspace.openCollection(namespace, in: open) else { return }
            if let view = defaults.string(forKey: "DBView").flatMap(ResultView.init(rawValue:)) { model.view = view }
            if let query = rawArgument("DBQuery") { model.query.filter = query }
            if let projection = rawArgument("DBProjection") { model.query.projection = projection }
            if let sort = rawArgument("DBSort") { model.query.sort = sort }
            model.expandsFirstDocument = defaults.bool(forKey: "DBExpand")
            model.run()
            if defaults.bool(forKey: "DBBuilder") {
                model.readQueryBarIntoBuilder()
                model.showsBuilder = true
            }
            for _ in 0..<50 where model.page == nil { try? await Task.sleep(for: .milliseconds(40)) }
            if let field = defaults.string(forKey: "DBStepInto") { model.tableScope = TableScope(path: FieldPath(dotted: field)) }
            if let row = Int(defaults.string(forKey: "DBSelectRow") ?? ""), model.documents.indices.contains(row - 1) {
                model.selectedDocuments = [model.documents[row - 1]]
                model.selectedField = .init(documentIndex: row - 1, path: FieldPath(["name"]))
            }
            if defaults.bool(forKey: "DBExplain") { model.explain() }
            if defaults.bool(forKey: "DBInsert") { model.requestInsert() }
            if defaults.bool(forKey: "DBEdit"), let document = model.documents.first {
                DocumentEditorWindow.edit(document, of: model, over: window)
            }
            if let operation = defaults.string(forKey: "DBFieldSheet"), let document = model.documents.first {
                let cell = ResultCell(documentIndex: 0, path: FieldPath(["name"]), value: document["name"] ?? .null)
                let kind: FieldOperationSheet.Operation = switch operation {
                case "add": .addField
                case "rename": .renameField
                case "remove": .removeField
                default: .editValue
                }
                FieldOperationSheet.show(kind, cell: kind == .addField ? ResultCell(documentIndex: 0, path: FieldPath([]), value: .document(document)) : cell,
                                         model: model, over: window)
            }
            if defaults.bool(forKey: "DBUpdateDialog") { UpdateDialog.show(.update, model: model, over: window) }
            if defaults.bool(forKey: "DBIndexes") { controller.showIndexes(nil) }
            if let tool = defaults.string(forKey: "DBTool") { await openTool(tool, model: model, connection: open, app: app, controller: controller) }
            if let pipeline = rawArgument("DBAggregate") {
                let query = (try? AggregationQuery.parse(pipeline).query) ?? AggregationQuery()
                if let aggregation = app.workspace.openAggregation(namespace, in: open, query: query) {
                    if let stage = Int(defaults.string(forKey: "DBStage") ?? ""), aggregation.query.stages.indices.contains(stage - 1) {
                        aggregation.selectedStageID = aggregation.query.stages[stage - 1].id
                        aggregation.runSelectedStage()
                    } else {
                        aggregation.run()
                    }
                    switch defaults.string(forKey: "DBPane") {
                    case "code": aggregation.lowerPane = .queryCode
                    case "explain": aggregation.explain()
                    default: break
                    }
                }
            }
            if let script = rawArgument("DBShell") {
                let shell = app.workspace.openShell(in: open, database: namespace.database, script: script.replacingOccurrences(of: "\\n", with: "\n"))
                if defaults.bool(forKey: "DBRunScript") { shell?.runScript() }
            }
            if defaults.string(forKey: "DBPane") == "code", app.workspace.selectedTab?.collection === model { model.lowerTab = .queryCode }
            if defaults.bool(forKey: "DBQueries") { QueryManagerWindowController.show(app) }
            if defaults.bool(forKey: "DBSaveQuery") { controller.saveQuery(nil) }
        }
    }

    /// `-DBTool`: a tool open on the collection tab's collection, database or connection, for screenshots.
    private static func openTool(_ tool: String, model: CollectionTabModel, connection: OpenConnection, app: AppModel, controller: MainWindowController) async {
        let namespace = model.namespace
        let window = controller.window
        switch tool {
        case "indexes", "index-editor":
            let manager = app.workspace.openIndexes(namespace, in: connection)
            if tool == "index-editor" {
                for _ in 0..<50 where manager?.indexes.isEmpty != false { try? await Task.sleep(for: .milliseconds(40)) }
                if let index = manager?.indexes.first(where: { $0.name != "_id_" }) { manager?.edit(index) } else { manager?.add() }
            }
        case "validation":
            ValidationRulesSheet.show(namespace, connection: connection, app: app, over: window)
        case "users", "user-editor":
            let users = app.workspace.openUsers(namespace.database, in: connection)
            if tool == "user-editor" { users?.add() }
        case "roles", "role-editor":
            let roles = app.workspace.openRoles(namespace.database, in: connection)
            if tool == "role-editor" { roles?.add() }
        case "status":
            app.workspace.openServerStatus(in: connection)?.interval = 1
        case "operations":
            let status = app.workspace.openServerStatus(in: connection, pane: .operations)
            status?.filter.includesIdle = true
            status?.refreshOperations()
        case "info":
            app.workspace.openServerStatus(in: connection, pane: .info)
        case "gridfs":
            app.workspace.openGridFS("fs", database: namespace.database, in: connection)
        case "export", "export-csv":
            controller.exportTab(model)
        case "import":
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("adoptions.csv")
            try? Data("""
            name,breed,age,adopted,adoptedOn,owner.name,owner.city,tags.0,tags.1
            Biscuit,Pug,3,true,2024-03-01,Ann Lee,Portland,snores,friendly
            Waffles,Puggle,2,false,,,,energetic,
            Noodle,Pug,7,true,2023-11-18,Sam Ortiz,Austin,calm,senior
            """.utf8).write(to: url)
            ImportSheet.show(connection: connection, database: namespace.database, collection: nil, url: url, app: app, over: window)
        case "paste":
            PasteCollectionsSheet.show(CollectionClipboard(connection: connection, namespaces: [namespace]), into: connection, database: "analytics",
                                       app: app, over: window)
        case "tree":
            await connection.database(namespace.database)?.loadIndexes(namespace.collection)
            controller.revealIndexes(of: namespace, in: connection)
            try? await Task.sleep(for: .milliseconds(300))
            controller.revealIndexes(of: namespace, in: connection)
        case "sql", "sql-group", "sql-join":
            let script = switch tool {
            case "sql-group": "SELECT address.city AS city, COUNT(*) AS customers, AVG(loyalty.points) AS points\nFROM customers\nGROUP BY address.city\nHAVING COUNT(*) > 1\nORDER BY customers DESC"
            case "sql-join": "SELECT o.orderNumber, o.total, c.name, c.email\nFROM orders o\nLEFT JOIN customers c ON o.customerId = c._id\nWHERE o.status = 'delivered'\nORDER BY o.total DESC\nLIMIT 20"
            default: "SELECT name, email, address.city, loyalty.tier\nFROM customers\nWHERE vip = true AND name LIKE 'A%' OR loyalty.points BETWEEN 500 AND 2000\nORDER BY name\nLIMIT 50"
            }
            let sql = app.workspace.openSQL(in: connection, database: namespace.database, script: script)
            sql?.runStatement(selection: NSRange(location: 0, length: 0))
            if defaults.string(forKey: "DBPane") == "code" {
                for _ in 0..<50 where sql?.results?.page == nil { try? await Task.sleep(for: .milliseconds(40)) }
                sql?.results?.lowerTab = .queryCode
            }
        case "schema":
            let schema = app.workspace.openSchema(namespace, in: connection)
            schema?.run()
            for _ in 0..<100 where schema?.analysis == nil { try? await Task.sleep(for: .milliseconds(40)) }
            if let field = defaults.string(forKey: "DBField") { schema?.selectedPath = field; schema?.selectedType = schema?.selectedField?.types.first?.type }
        case "compare":
            guard let session = connection.session else { return }
            let copy = CollectionNamespace(database: namespace.database, collection: namespace.collection + "_backup")
            _ = try? await CollectionCopy(source: .collection(namespace), target: copy).run(from: session, to: session)
            if let documents = try? await session.page(of: copy, spec: QuerySpec(sort: ["_id": .int32(1)]), window: PageWindow(skip: 0, limit: 6)).documents,
               documents.count == 6 {
                for document in documents.prefix(3) {
                    guard let id = document["_id"] else { continue }
                    _ = try? await session.update([UpdateStatement(filter: ["_id": id], update: .operators(["$set": .document(["vip": .bool(true)]), "$inc": .document(["loyalty.points": .int32(250)])]))],
                                                  in: copy, options: WriteOptions())
                }
                if let id = documents[4]["_id"] { _ = try? await session.delete([DeleteStatement(filter: ["_id": id], limit: .one)], in: copy, options: WriteOptions()) }
            }
            await connection.database(namespace.database)?.loadCollections()
            let compare = app.workspace.openCompare(CompareModel.Side(connectionID: connection.id, namespace: namespace),
                                                    target: CompareModel.Side(connectionID: connection.id, namespace: copy))
            compare?.run()
        case "profiler":
            guard let session = connection.session else { return }
            try? await session.setProfiler(ProfilerStatus(level: 2), of: namespace.database)
            for city in ["Portland", "Seattle", "Austin", "Denver"] {
                _ = try? await session.page(of: namespace, spec: QuerySpec(filter: ["address.city": .string(city)]), window: PageWindow(skip: 0, limit: 20))
            }
            _ = try? await session.page(of: CollectionNamespace(database: namespace.database, collection: "orders"),
                                        spec: QuerySpec(filter: ["status": .string("delivered")], sort: ["total": .int32(-1)]), window: PageWindow(skip: 0, limit: 50))
            _ = try? await session.aggregate(CollectionNamespace(database: namespace.database, collection: "orders"),
                                             pipeline: [["$group": .document(["_id": .string("$status"), "n": .document(["$sum": .int32(1)])])]], limit: 10)
            app.workspace.openProfiler(namespace.database, in: connection)
        case "tasks":
            let now = Date()
            let tasks: [TaskDefinition] = [
                TaskDefinition(name: "Nightly orders export", job: .script(ScriptTask(connectionID: connection.id, database: "shop", script: "db.orders.countDocuments()")),
                               schedule: TaskSchedule(recurrence: .daily(hour: 3, minute: 0), start: now)),
                TaskDefinition(name: "Customers to analytics", job: .copy(CopyTask(sourceConnectionID: connection.id, targetConnectionID: connection.id,
                                                                                   sources: [namespace], targetDatabase: "analytics")),
                               schedule: TaskSchedule(recurrence: .weekly(weekdays: [2, 5], hour: 21, minute: 30), start: now)),
                TaskDefinition(name: "Pet clinic counts", job: .script(ScriptTask(connectionID: connection.id, database: "petclinic",
                                                                                  script: "db.getCollectionNames().forEach(n => print(n, db.getCollection(n).countDocuments()))"))),
            ]
            for task in tasks { app.tasks.save(task) }
            app.tasks.run(tasks[2])
            for _ in 0..<100 where app.tasks.library.lastRun(of: tasks[2].id) == nil { try? await Task.sleep(for: .milliseconds(40)) }
            TasksWindowController.show(app.tasks, selecting: tasks[2].id)
        case "stats":
            controller.showCollectionStatistics(nil)
        case "dbstats":
            app.workspace.treeSelection = .database(connection.id, namespace.database)
            controller.showDatabaseStatistics(nil)
        case "jobs":
            let session = model.session
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(namespace.collection).json")
            app.operations.start("Export \(namespace.collection)", detail: "to \(url.lastPathComponent)", symbol: "square.and.arrow.up") { stop, progress in
                try await ExportJob(source: .collection(namespace), format: .json(JSONExportOptions()), destination: .file(url))
                    .run(session: session, stop: stop, progress: progress)
            }
            controller.showOperations(nil)
        default:
            break
        }
    }

    private static func snapshot(_ name: String, delegate: AppDelegate) {
        let windows = NSApp.windows.filter { $0.isVisible && $0.frame.width > 1 }
        let main = delegate.windowController?.window
        let update = windows.first { $0.windowController is UpdateWindowController }
        let about = windows.first { $0.windowController is AboutWindowController }
        let settings = windows.first { $0.identifier?.rawValue == "PuggleDBSettings" }
        let tasks = windows.first { $0.identifier?.rawValue == "PuggleDBTasks" }
        guard let base = update ?? about ?? settings ?? tasks ?? main else {
            print("DBSnapshot: no window")
            exit(1)
        }
        // The window, then every window of PuggleDB's over it (sheets, popovers, menus), each drawn where it is.
        let others = base === main
            ? windows.filter { $0 !== base && $0.frame.intersects(base.frame) && $0 !== about && $0 !== settings && $0 !== update && $0 !== tasks } : []
        let scale = base.backingScaleFactor
        let size = NSSize(width: base.frame.width * scale, height: base.frame.height * scale)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                         bitsPerPixel: 0) else { exit(1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for window in [base] + others.sorted(by: { $0.level.rawValue < $1.level.rawValue }) {
            guard let image = windowImage(window) else { continue }
            let origin = NSPoint(x: (window.frame.minX - base.frame.minX) * scale, y: (window.frame.minY - base.frame.minY) * scale)
            image.draw(in: NSRect(x: origin.x, y: origin.y, width: window.frame.width * scale, height: window.frame.height * scale))
        }
        NSGraphicsContext.restoreGraphicsState()
        let png = rep.representation(using: .png, properties: [:])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? png?.write(to: url)
        print("DBSnapshot: \(url.path)")
        if defaults.bool(forKey: "DBSnapshotPrint"), let png { print("DBSnapshotData: " + png.base64EncodedString()) }
        fflush(stdout)
        exit(0)
    }

    /// One window as the window server draws it, whatever is in front of it (through `CGWindowListCreateImage`,
    /// looked up at run time: it's deprecated, but a debug build may still use it), else drawn by its views.
    static func windowImage(_ window: NSWindow) -> NSImage? {
        typealias Create = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") {
            let create = unsafeBitCast(symbol, to: Create.self)
            if let image = create(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue() {
                return NSImage(cgImage: image, size: window.frame.size)
            }
        }
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }
}
#endif
