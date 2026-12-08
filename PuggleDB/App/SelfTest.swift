#if DEBUG
import AppKit
import PuggleDBKit

/// `-DBSelfTest YES`: drives the app against the in-memory sample server and prints `SELFTEST PASS` or `SELFTEST FAIL`
/// for each check, then `SELFTEST DONE` and quits. It uses the sample data only, never the saved connections, the
/// keychain or a real server, and doesn't need PuggleDB to be in front.
@MainActor
enum SelfTest {
    private(set) static var passed = 0
    private(set) static var failed = 0

    static func runIfRequested(_ delegate: AppDelegate) {
        guard UserDefaults.standard.bool(forKey: "DBSelfTest") else { return }
        // A test started from a script runs behind other windows: keep macOS from napping it.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB self-test")
        Task { @MainActor in
            await run(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    /// The kinds of database `-DBSelfTestOnly` names (a comma-separated list such as "sqlserver" or
    /// "postgresql,sqlserver"), or nil to check every kind. The checks every kind shares always run.
    /// MariaDB is a kind of its own here ("mariadb" checks MariaDB's area alone, never MySQL's), though its connections
    /// open in MySQL windows.
    static let onlyKinds: Set<DatabaseKind>? = UserDefaults.standard.string(forKey: "DBSelfTestOnly").map { list in
        Set(list.split(separator: ",").compactMap { name in
            DatabaseKind(rawValue: name.trimmingCharacters(in: .whitespaces).lowercased()).map { $0 == .mariaDB ? .mariaDB : $0.windowKind }
        })
    }

    /// Whether this run checks `kind`’s windows: always, unless `-DBSelfTestOnly` leaves that kind out.
    static func checks(_ kind: DatabaseKind) -> Bool {
        guard let onlyKinds else { return true }
        return kind == .mariaDB ? onlyKinds.contains(.mariaDB) : onlyKinds.contains(kind.windowKind)
    }

    static func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        // The MariaDB self-test runs MySQL's checks too, under MariaDB's name.
        let name = runsMariaDB && name.hasPrefix("mysql ") ? "mariadb " + name.dropFirst(6) : name
        if condition {
            passed += 1
            print("SELFTEST PASS \(name)")
        } else {
            failed += 1
            let extra = detail()
            print("SELFTEST FAIL \(name)" + (extra.isEmpty ? "" : " — \(extra)"))
        }
        fflush(stdout)
    }

    /// Waits until `condition` holds (up to `seconds`), and says whether it did.
    static func waitFor(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    private static func run(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let controller = app.frontmostWindow as? MainWindowController else {
            check("the main window opens", false)
            return
        }
        let workspace = controller.workspace
        check("the window opens with nothing connected", workspace.connections.isEmpty && workspace.tabs.isEmpty)
        // SwiftUI resolves colors on its own threads too (its animation thread, as a view animates in): a theme color
        // tied to the main actor stops the app there.
        let resolvedOffMain = await Task.detached { Theme.dynamicNS(light: 0x188038, dark: 0x81C995).usingColorSpace(.sRGB) != nil }.value
        check("the theme's colors resolve off the main thread, as SwiftUI's animation thread resolves them", resolvedOffMain)
        checkThemeContrast()
        checkCollectionRename()
        check("the sample connections are listed", app.library.connections.count == 6 && app.library.connections.last?.kind == .sqlServer
              && app.library.connections.dropLast().last?.kind == .redis && app.library.connections.dropLast(2).last?.kind == .postgreSQL)
        if UserDefaults.standard.bool(forKey: "DBSelfTestMultiSelect") {
            // Only the checks of several rows selected together (`-DBSelfTestMultiSelect YES`), as far as
            // `-DBSelfTestOnly` allows.
            print("SELFTEST ONLY multiselect")
            await checkMultiSelect(app: app, from: controller)
            return
        }
        if !checks(.mongoDB) {
            // Only the kinds `-DBSelfTestOnly` names: the shared window rules, then those kinds’ windows.
            print("SELFTEST ONLY \((onlyKinds ?? []).map(\.rawValue).sorted().joined(separator: ","))")
            checkRouting()
            await checkWindows(app: app, launchWindow: controller)
            return
        }

        // MARK: Connecting and browsing
        guard let saved = app.library.connections.first else { return }
        let open = workspace.connect(saved)
        check("connecting shows the connection in the tree straight away", workspace.connections.count == 1)
        let connected = await waitFor { open.session != nil && open.databases != nil }
        check("the connection connects and lists its databases", connected, "\(open.state)")
        let names = open.databases?.map(\.name) ?? []
        check("the sample databases are there", ["shop", "petclinic", "analytics"].allSatisfy(names.contains), names.joined(separator: ", "))
        check("the server is described", open.session?.server.version.isEmpty == false)
        guard let shop = open.database("shop") else { return }
        await shop.loadCollections()
        let collections = shop.userCollections.map(\.name)
        check("a database lists its collections", collections.contains("orders") && collections.contains("customers"), collections.joined(separator: ", "))
        check("views are listed as views", shop.collections?.contains { $0.kind == .view } == true)
        check("GridFS buckets are listed as buckets, not as their collections",
              shop.gridFSBuckets == ["fs"] && !collections.contains("fs.files"), shop.gridFSBuckets.joined(separator: ", "))
        check("connecting again doesn't add it twice", workspace.connect(saved) === open && workspace.connections.count == 1)
        await checkToolbarRoom("mongodb", "the tools", controller: controller, sidebarWidth: 269,
                               tools: ["Disconnect", "OpenCollection", "Aggregate", "Shell", "Refresh", "Import", "Export", "SavedQueries",
                                       "InsertDocument", "QueryBuilder"])
        await checkToolbarOrder("mongodb", "Disconnect goes to the » menu first, and Export and Operations last", controller: controller,
                                sidebarWidth: 269, first: ["Disconnect"], last: ["Export", "ServerStatus", "Operations"])

        // MARK: A collection tab
        let customers = CollectionNamespace(database: "shop", collection: "customers")
        guard let model = workspace.openCollection(customers, in: open) else {
            check("a collection opens in a tab", false)
            return
        }
        check("a collection opens in a tab and runs its query", workspace.tabs.count == 1 && workspace.selectedTab?.collection === model)
        // The self-test's first query: a busy Mac can take a while to answer it.
        check("the first page loads", await waitFor(20) { model.page != nil && !model.isRunning }, model.runError ?? "")
        check("the page has documents", !model.documents.isEmpty)
        check("the documents are counted", await waitFor { if case .known = model.count { true } else { false } })
        check("the readout says which documents show", model.documentsReadout.hasPrefix("Documents 1 to"), model.documentsReadout)

        model.setPageSize(5)
        _ = await waitFor { !model.isRunning && model.documents.count == 5 }
        check("the page size changes the page", model.documents.count == 5)
        let firstPageIDs = model.documents.compactMap { $0["_id"] }
        model.nextPage()
        _ = await waitFor { !model.isRunning && model.pagination.pageIndex == 1 }
        check("the next page shows other documents", model.documents.compactMap { $0["_id"] } != firstPageIDs && model.documentsReadout.hasPrefix("Documents 6 to"),
              model.documentsReadout)
        model.firstPage()
        _ = await waitFor { !model.isRunning && model.pagination.pageIndex == 0 }
        model.setPageSize(50)
        _ = await waitFor { !model.isRunning }

        // MARK: Queries
        model.query.filter = #"{ "name.first": { $regex: "^[A-E]" } }"#
        model.run()
        _ = await waitFor { !model.isRunning }
        let firstNames = model.documents.compactMap { $0.value(at: FieldPath(["name", "first"]))?.stringValue }
        check("a query filters the documents",
              !firstNames.isEmpty && firstNames.count == model.documents.count && firstNames.allSatisfy { $0.first.map("ABCDE".contains) == true },
              firstNames.joined(separator: ", "))
        model.query.filter = "{ name: shipped }"
        model.run()
        check("a query that doesn't parse is never sent, and says where it's wrong", model.queryErrors?.fields.first?.field == .filter)
        model.query = QueryText(filter: "", projection: "{ email: 1, _id: 0 }", sort: "{ email: -1 }", skip: "", limit: "3")
        model.run()
        _ = await waitFor { !model.isRunning }
        check("projection, sort and limit apply", model.documents.count == 3 && model.documents.allSatisfy { $0.keys == ["email"] })
        let descending = model.documents.compactMap { $0["email"]?.stringValue }
        check("the sort orders the documents", descending.count == 3 && descending == descending.sorted(by: >), descending.joined(separator: ", "))
        model.reverseSort()
        _ = await waitFor { !model.isRunning }
        let ascending = model.documents.compactMap { $0["email"]?.stringValue }
        check("Reverse Sort flips the sort", model.query.sort.contains("email: 1") && ascending.count == 3 && ascending == ascending.sorted(),
              model.query.sort + " " + ascending.joined(separator: ", "))
        model.clearQuery()
        check("Clear Query empties the query bar", model.query == QueryText())
        model.run()
        _ = await waitFor { !model.isRunning }

        // An _id typed on its own searches for it.
        if let id = model.documents.first?["_id"], case .objectId(let objectId) = id {
            model.query.filter = objectId.hex
            model.run()
            _ = await waitFor { !model.isRunning }
            check("a bare ObjectId searches by _id", model.documents.count == 1 && model.query.filter.contains("_id"), model.query.filter)
            let uuid = "0f0e0d0c-0b0a-4908-8706-050403020100"
            for (typed, expected) in [("42", "{ _id: 42 }"), (#""pug-42""#, #"{ _id: "pug-42" }"#), (uuid, #"{ _id: UUID("\#(uuid)") }"#)] {
                model.query.filter = typed
                model.run()
                _ = await waitFor { !model.isRunning }
                check("a bare \(typed) searches by _id", model.query.filter == expected, model.query.filter)
            }
            model.clearQuery()
            model.run()
            _ = await waitFor { !model.isRunning }
        }

        // MARK: The visual query builder, by drag and drop
        model.showsBuilder = true
        let root = model.builder.root.id
        model.drop(.field("address.city", value: .string("Portland")), on: .end(group: root))
        check("dropping a value from the results makes an equals condition", model.builder.root.conditions.first?.op == .equals)
        check("the condition is written into the query bar at once", model.query.filter == #"{ "address.city": "Portland" }"#, model.query.filter)
        check("the dropped condition's value field takes the keyboard", model.focusConditionID == model.builder.root.conditions.first?.id)
        model.run()
        _ = await waitFor { !model.isRunning }
        let cities = model.documents.compactMap { $0.value(at: FieldPath(["address", "city"]))?.stringValue }
        check("the builder's query finds the documents", !cities.isEmpty && cities.count == model.documents.count && cities.allSatisfy { $0 == "Portland" },
              model.runError ?? cities.joined(separator: ", "))
        if let condition = model.builder.root.conditions.first {
            model.drop(.field("address.country", value: .string("US")), on: .onto(condition: condition.id, group: root, index: 0))
            check("a field dropped on a condition takes its place", model.builder.root.conditions.first?.field == "address.country")
        }
        model.drop(.field("loyalty.points", value: .int32(100)), on: .end(group: root))
        if let points = model.builder.root.conditions.last {
            model.editBuilder { $0.updateCondition(points.id) { $0.changeOperator(to: .greaterThanOrEqual) } }
        }
        check("operators are written as the query operator", model.query.filter.contains("$gte: 100"), model.query.filter)
        let group = model.builder.root.id
        model.editBuilder { $0.addGroup(.any, to: group) }
        if let anyGroup = model.builder.root.items.last?.group {
            model.drop(.field("vip", value: .bool(true)), on: .end(group: anyGroup.id))
            model.drop(.field("pets.breed", value: .string("Puggle")), on: .end(group: anyGroup.id))
            check("a group of any becomes $or", model.query.filter.contains("$or"), model.query.filter)
            if let first = model.builder.root.conditions.first {
                model.drop(.item(first.id), on: .end(group: anyGroup.id))
                check("dragging a condition into a group moves it there", model.builder.location(of: first.id)?.group == anyGroup.id)
            }
        }
        model.drop(.field("email", value: nil), on: .projection(nil))
        model.drop(.field("loyalty.points", value: nil), on: .sort(nil))
        check("fields dropped on the projection and sort are written there",
              model.query.projection.contains("email: 1") && model.query.sort.contains(#""loyalty.points": 1"#), model.query.projection + " " + model.query.sort)
        model.run()
        _ = await waitFor(20) { !model.isRunning }
        let points = model.documents.compactMap { $0.value(at: FieldPath(["loyalty", "points"]))?.exactInteger }
        check("the whole built query runs: groups, projection and sort",
              model.runError == nil && !model.documents.isEmpty && model.documents.allSatisfy { Set($0.keys).isSubset(of: ["_id", "email", "loyalty"]) }
                && points == points.sorted(),
              model.runError ?? model.query.filter)
        check("fields the projection leaves out stay in the builder's field menus",
              model.knownFields.contains("address.city") && model.knownFields.contains("name.first"), model.knownFields.prefix(12).joined(separator: ", "))
        // A row added by double-clicking starts without a field, then takes the one chosen from its menu.
        model.editBuilder { $0.projection.append(ProjectionField(field: "")) }
        model.editBuilder { $0.sort.append(SortField(field: "")) }
        if let newField = model.builder.projection.last, let newSort = model.builder.sort.last {
            model.editBuilder { $0.updateProjectionField(newField.id) { $0.field = "name.first" } }
            model.editBuilder { $0.updateSortField(newSort.id) { $0.field = "name.first" } }
            model.editBuilder { $0.updateSortField(newSort.id) { $0.ascending = false } }
        }
        check("a projection or sort row added empty takes the field chosen for it",
              model.query.projection.contains(#""name.first": 1"#) && model.query.sort.contains(#""name.first": -1"#),
              model.query.projection + " " + model.query.sort)
        model.editBuilder { $0.isSortEnabled = false }
        check("switching a section off leaves it out of the query", model.query.sort.isEmpty)
        model.editBuilder { $0.isSortEnabled = true }

        // Typing in the query bar changes the builder's rows.
        model.query.filter = #"{ status: "gold", age: { $gt: 3, $lt: 9 } }"#
        check("the query bar reads back into the builder", model.readQueryBarIntoBuilder())
        check("a range reads back as one condition", model.builder.root.conditions.map(\.op) == [.equals, .betweenExclusive],
              model.builder.root.conditions.map(\.op.rawValue).joined(separator: ", "))
        model.query.filter = "{ $where: \"this.a > 1\" }"
        model.readQueryBarIntoBuilder()
        check("what the builder has no row for becomes a custom row", model.builder.root.conditions.first?.op == .custom)
        model.query.filter = "{ name: "
        check("a query bar that doesn't parse leaves the builder as it was", !model.readQueryBarIntoBuilder() && model.builderNote != nil)
        model.clearQuery()
        model.showsBuilder = false
        model.run()
        _ = await waitFor(20) { !model.isRunning }

        // MARK: Views
        let content = controller.window?.contentView
        let pageSize = model.documents.count
        model.view = .tree
        let treeRows = { find(ResultsOutlineView.self, in: content)?.numberOfRows ?? 0 }
        _ = await waitFor(3) { treeRows() >= pageSize }
        check("the Tree View shows a row for each document", pageSize > 0 && treeRows() >= pageSize, "\(treeRows()) rows for \(pageSize)")
        model.view = .table
        let tableRows = { find(ResultsGridView.self, in: content)?.numberOfRows ?? 0 }
        _ = await waitFor(3) { tableRows() == pageSize }
        check("the Table View shows a row for each document", tableRows() == pageSize, "\(tableRows()) rows for \(pageSize)")
        model.view = .json
        let jsonText = { find(DocumentsTextView.self, in: content)?.string ?? "" }
        _ = await waitFor(3) { jsonText().contains("/* \(pageSize) */") }
        check("the JSON View shows every document", jsonText().contains("/* 1 */") && jsonText().contains("/* \(pageSize) */"))
        model.view = .table
        if let index = model.documents.firstIndex(where: { $0["address"]?.documentValue != nil }) {
            model.tableScope = TableScope(path: FieldPath(["address"]))
            check("the table steps into an embedded field", !model.tableScope.isTop)
            model.stepOut()
            check("and back out", model.tableScope.isTop)
            model.tableScope = TableScope(path: FieldPath(["address"]), documentIndex: index)
            model.stepOut()
            check("stepping out of one document's field goes back to every document", model.tableScope.isTop)
        }

        // MARK: Changing documents
        // In the empty returns collection: the customers' unique email index would turn away a copy of a document.
        guard let scratch = workspace.openCollection(CollectionNamespace(database: "shop", collection: "returns"), in: open) else {
            check("a second collection opens in its own tab", false)
            return
        }
        check("a second collection opens in its own tab", workspace.tabs.count == 2 && workspace.selectedTab?.collection === scratch)
        _ = await waitFor { scratch.page != nil && !scratch.isRunning }
        let before = await countDocuments(scratch)
        let inserted = await scratch.insert([["name": .string("Self-Test Pug"), "age": .int32(2), "tags": .array([.string("test")])]])
        let after = await countDocuments(scratch)
        check("a document is inserted", inserted && after == before + 1, scratch.notice?.text ?? "")
        scratch.query.filter = #"{ name: "Self-Test Pug" }"#
        scratch.run()
        _ = await waitFor { !scratch.isRunning }
        guard let pug = scratch.documents.first else {
            check("the inserted document is found", false)
            return
        }
        check("the inserted document is found, with an ObjectId", pug["_id"]?.type == .objectId)
        let setAge = await scratch.setField(FieldPath(["age"]), to: .int32(3), in: pug)
        _ = await waitFor { !scratch.isRunning }
        check("a value is changed in place", setAge && scratch.documents.first?["age"] == .int32(3))
        if let current = scratch.documents.first {
            var edited = current
            edited["nickname"] = .string("Puggy")
            let replaced = await scratch.replace(current, with: edited)
            _ = await waitFor { !scratch.isRunning }
            check("a document is replaced from the editor", replaced && scratch.documents.first?["nickname"] == .string("Puggy"))
        }
        if let current = scratch.documents.first {
            let filter = FieldScope.currentDocument.filter(document: current, query: [:], field: "nickname")
            let renamed = await scratch.update(filter: filter, update: .operators(["$rename": .document(["nickname": .string("callName")])]), multi: false)
            _ = await waitFor { !scratch.isRunning }
            check("Rename Field renames it", renamed && scratch.documents.first?["callName"] != nil)
        }
        if let current = scratch.documents.first {
            await scratch.duplicate(current)
            _ = await waitFor { !scratch.isRunning }
            check("Duplicate Document makes a copy with a new _id", scratch.documents.count == 2 && Set(scratch.documents.compactMap { $0["_id"] }).count == 2)
        }
        let deleted = await scratch.delete(scratch.documents)
        _ = await waitFor { !scratch.isRunning }
        check("documents are deleted", deleted && scratch.documents.isEmpty)
        let afterDeleting = await countDocuments(scratch)
        check("the count goes back to what it was", afterDeleting == before)
        workspace.closeTab(workspace.tabs.first { $0.collection === scratch }?.id ?? UUID())

        // A copy of a customer breaks the unique index on email.
        if let customer = model.documents.first {
            await model.duplicate(customer)
            check("a write the server turns down says why", model.notice?.isError == true && model.notice?.text.contains("duplicate key") == true,
                  model.notice?.text ?? "no notice")
            model.notice = nil
        }

        // MARK: Read-only connections refuse writes
        if let readOnlySaved = app.library.connections.first(where: { $0.isReadOnly }) {
            let readOnly = workspace.connect(readOnlySaved)
            _ = await waitFor { readOnly.session != nil }
            if let session = readOnly.session {
                do {
                    _ = try await session.insert(try RawDocumentBatch([["x": .int32(1)]]), into: customers, options: WriteOptions())
                    check("a read-only connection refuses writes", false)
                } catch {
                    check("a read-only connection refuses writes", (error as? DatabaseError) == .readOnly, "\(error)")
                }
            }
            workspace.disconnect(readOnly.id)
        }

        // MARK: Explain
        model.query.filter = #"{ "address.city": "Portland" }"#
        model.explain()
        let explained = await waitFor { model.explanation != nil }
        let plan = ExplainPlan(model.explanation ?? [:])
        check("Explain shows the plan, and the index it uses", explained && !plan.stages.isEmpty && plan.usesIndex,
              plan.stages.map(\.name).joined(separator: " → "))

        // MARK: Saved connections
        let sampleCount = app.library.connections.count
        var draft = ConnectionDraft(library: app.library)
        draft.profile.name = "Self-Test"
        draft.password = "secret"
        draft.profile.auth = Authentication(mechanism: .scramSHA256, username: "pug")
        let editor = ConnectionEditorState(app: app, draft: draft, isNew: true)
        let savedConnection = await editor.save()
        check("a new connection is saved", savedConnection != nil && app.library.connections.count == sampleCount + 1)
        if let savedConnection {
            let secrets = try? await app.library.secrets(for: savedConnection.id)
            check("its password goes to the secret store, not the settings", secrets?.password == "secret")
            let copy = try? await app.library.duplicate(savedConnection.id)
            var copiedPassword: String?
            if let copy { copiedPassword = (try? await app.library.secrets(for: copy.id))?.password }
            check("Duplicate copies the connection and its password", copiedPassword == "secret")
            await app.library.delete([savedConnection.id] + (copy.map { [$0.id] } ?? []))
            check("Delete removes connections", app.library.connections.count == sampleCount)
        }
        let parsed = try? ConnectionDraft(parsing: "mongodb+srv://pug:pw@cluster0.example.net/shop?replicaSet=rs0", library: app.library)
        check("a pasted connection string fills in the settings", parsed?.serverType == .srv && parsed?.password == "pw" && parsed?.srvHost == "cluster0.example.net")

        // MARK: PostgreSQL connections
        var postgresDraft = PostgresConnectionDraft()
        postgresDraft.profile.name = "Self-Test PostgreSQL"
        postgresDraft.hosts = [HostRow(host: "pg.example.com", port: "6432"), HostRow(host: " ", port: "")]
        postgresDraft.password = "secret"
        let postgresEditor = PostgresConnectionEditorState(app: app, draft: postgresDraft, isNew: true)
        let missingUser = postgresEditor.validate()
        check("a PostgreSQL connection asks for its user name", missingUser == "Type the user name on the Authentication tab.", missingUser ?? "no problem")
        postgresEditor.draft.profile.username = "pug"
        postgresEditor.draft.parameters = [ParameterRow(key: "sslmode", value: "require")]
        let ownSetting = postgresEditor.validate()
        check("a parameter with a setting of its own is sent to its tab", ownSetting?.contains("on the TLS tab") == true, ownSetting ?? "no problem")
        postgresEditor.draft.parameters = [ParameterRow(key: "keepalives_idle", value: "30"), ParameterRow(key: "", value: "")]
        let savedPostgres = await postgresEditor.save()
        check("a new PostgreSQL connection is saved, without its empty rows",
              savedPostgres?.postgreSQL?.hosts == [PostgresHost(host: "pg.example.com", port: 6432)]
                && savedPostgres?.postgreSQL?.extraParameters == ["keepalives_idle": "30"] && app.library.connections.count == sampleCount + 1,
              postgresEditor.problem ?? "")
        if let savedPostgres {
            check("its password goes to the secret store too", (try? await app.library.secrets(for: savedPostgres.id))?.password == "secret")
            if let window = controller.window {
                ConnectionManager.show(app: app, over: window, startingWith: .edit(savedPostgres.id))
                _ = await waitFor { window.attachedSheet != nil }
                var edited = ""
                if case .postgresEditor(let editor)? = ConnectionManager.shownState?.page {
                    edited = editor.draft.hosts.map { "\($0.host):\($0.port)" }.joined(separator: ", ")
                }
                check("editing a PostgreSQL connection opens PostgreSQL’s editor", edited == "pg.example.com:6432", edited)
                ConnectionManager.closeIfOpen()
                _ = await waitFor { window.attachedSheet == nil }
            }
            await app.library.delete([savedPostgres.id])
        }

        // MARK: The query history
        check("running a query records it in the history",
              app.queries.history.entries(kind: .find, database: "shop", collection: "customers").contains { $0.body == .find(QueryText(filter: #"{ "address.city": "Portland" }"#)) })

        // MARK: Query Code
        model.query = QueryText(filter: "{ vip: true }", sort: "{ email: 1 }")
        if let input = model.queryCodeInput {
            let python = QueryCode.generate(input, language: .python, connectionString: ConnectionString.format(open.profile))
            check("Query Code writes the tab's query as a program", python.contains("pymongo") && python.contains("\"customers\"") && python.contains("True"), python)
            let shell = QueryCode.generate(input, language: .shell)
            check("Query Code's shell statement reads back as the same query",
                  shell.contains("db.getCollection(\"customers\").find(") && shell.contains("vip: true"), shell)
        } else {
            check("Query Code writes the tab's query as a program", false)
        }
        model.clearQuery()

        // MARK: The aggregation editor
        let orders = CollectionNamespace(database: "shop", collection: "orders")
        if let aggregation = workspace.openAggregation(orders, in: open, query: try? AggregationQuery.parse(
            #"[{ $match: { status: { $ne: "cancelled" } } }, { $group: { _id: "$status", orders: { $sum: 1 } } }, { $sort: { orders: -1 } }]"#).query) {
            check("the aggregation editor opens in its own tab", workspace.selectedTab?.aggregation === aggregation && aggregation.query.stages.count == 3)
            aggregation.run()
            let ranQuery = aggregation.query
            _ = await waitFor { aggregation.output.page != nil && !aggregation.output.isRunning }
            let groups = aggregation.output.documents
            let counts = groups.compactMap { $0["orders"]?.exactInteger }
            check("running the pipeline shows its output", !groups.isEmpty && counts == counts.sorted(by: >), aggregation.output.runError ?? "\(groups.count) groups")
            check("the pipeline's output can't be edited", aggregation.output.isReadOnly)
            aggregation.selectedStageID = aggregation.query.stages[1].id
            aggregation.runSelectedStage()
            _ = await waitFor { aggregation.stageInput.page != nil && aggregation.stageOutput.page != nil && !aggregation.stageInput.isRunning && !aggregation.stageOutput.isRunning }
            check("a stage's input is the documents before it, its output what it makes",
                  aggregation.stageInput.documents.first?["status"] != nil && aggregation.stageOutput.documents.count == groups.count,
                  "\(aggregation.stageInput.documents.count) in, \(aggregation.stageOutput.documents.count) out")
            aggregation.updateStage(aggregation.query.stages[1].id) { $0.isEnabled = false }
            check("a switched-off stage is left out of the pipeline", (try? aggregation.query.pipeline().count) == 2)
            aggregation.updateStage(aggregation.query.stages[1].id) { $0.isEnabled = true }
            aggregation.updateStage(aggregation.query.stages[2].id) { $0.body = "{ orders: }" }
            aggregation.run()
            check("a stage that doesn't read stops the run and says which", aggregation.runProblem?.hasPrefix("Stage 3") == true, aggregation.runProblem ?? "")
            aggregation.updateStage(aggregation.query.stages[2].id) { $0.body = "{ orders: -1 }" }
            aggregation.explain()
            _ = await waitFor { aggregation.output.explanation != nil || aggregation.output.explainError != nil }
            let aggregationPlan = ExplainPlan(aggregation.output.explanation ?? [:])
            check("Explain shows the pipeline's plan", !aggregationPlan.stages.isEmpty, aggregation.output.explainError ?? "")
            check("running a pipeline records it in the history",
                  app.queries.history.entries(kind: .aggregation, collection: "orders").first?.body == .aggregation(ranQuery))
            aggregation.addStage(StageOperators.named("$limit")!)
            check("a new stage starts from its operator's template", aggregation.selectedStage?.operatorName == "$limit" && aggregation.selectedStage?.body == "10")
            // A pipeline that writes, run as the editor's output runs it once confirmed.
            aggregation.output.run(pipeline: [["$match": .document(["status": .string("paid")])], ["$out": .string("selftest_paid")]], options: AggregateOptions())
            _ = await waitFor { !aggregation.output.isRunning }
            let written = (try? await open.session?.count(of: CollectionNamespace(database: "shop", collection: "selftest_paid"), spec: QuerySpec())) ?? -1
            check("a pipeline ending in $out writes its results and shows none", aggregation.output.documents.isEmpty && written > 0, "\(written) written")
            workspace.closeTab(workspace.selectedTab?.id ?? UUID())
        } else {
            check("the aggregation editor opens in its own tab", false)
        }

        // MARK: The shell
        if let shell = workspace.openShell(in: open, database: "shop") {
            check("a shell opens in its own tab", workspace.selectedTab?.shell === shell && shell.database == "shop")
            shell.script = "use petclinic\nprint(\"pets:\", db.pets.countDocuments())\ndb.pets.find({ species: \"dog\" }).sort({ name: 1 })"
            shell.runScript()
            _ = await waitFor(10) { !shell.isRunning && shell.output.contains { $0.kind == .info && $0.text.hasPrefix("Done") } }
            check("use changes the shell's database", shell.database == "petclinic", shell.database)
            check("what a script prints shows in its output", shell.output.contains { $0.text.hasPrefix("pets: ") },
                  shell.output.map(\.text).joined(separator: " | "))
            if let result = shell.results.first?.model {
                _ = await waitFor { result.page != nil && !result.isRunning }
                let species = Set(result.documents.compactMap { $0["species"]?.stringValue })
                let names = result.documents.compactMap { $0["name"]?.stringValue }
                check("a find shows as a result to page through, sorted as asked",
                      species == ["dog"] && names == names.sorted() && !result.isReadOnly, result.runError ?? "\(result.documents.count) documents")
            } else {
                check("a find shows as a result to page through, sorted as asked", false, shell.output.map(\.text).joined(separator: " | "))
            }
            shell.script = "6 * 7\nprint(\"second\")"
            shell.runStatement(selection: NSRange(location: 1, length: 0))
            _ = await waitFor(5) { !shell.isRunning && shell.output.last?.kind == .info }
            check("Run runs only the statement at the cursor", shell.output.contains { $0.text == "42" } && !shell.output.contains { $0.text == "second" },
                  shell.output.suffix(3).map(\.text).joined(separator: " | "))
            shell.script = "db.pets.find({ $nope: 1 }).toArray()"
            shell.runScript()
            _ = await waitFor(5) { !shell.isRunning && shell.output.last?.kind == .info }
            check("a server's error shows in the output, with its line", shell.output.contains { $0.kind == .error && $0.text.hasPrefix("Line 1:") },
                  shell.output.suffix(3).map(\.text).joined(separator: " | "))
            shell.script = "while (true) {}"
            shell.runScript()
            try? await Task.sleep(for: .milliseconds(300))
            shell.stop()
            let stopped = await waitFor(5) { !shell.isRunning }
            check("Stop stops a script that never ends", stopped && shell.output.contains { $0.text == "Stopped." },
                  shell.output.suffix(3).map(\.text).joined(separator: " | "))
            check("running a script records it in the history", app.queries.history.entries(kind: .script).first?.body == .script("while (true) {}"))
            workspace.closeTab(workspace.selectedTab?.id ?? UUID())
        } else {
            check("a shell opens in its own tab", false)
        }

        // MARK: Moving data and looking after the server
        if let window = controller.window {
            await checkTools(app: app, open: open, window: window)
            await checkInsight(app: app, open: open, window: window)
            await checkMongoCompareNamesWrittenTwoWays(app: app, open: open)
        }

        // MARK: Saved queries
        let savedQuery = SavedQuery(name: "Self-Test VIPs", body: .find(QueryText(filter: "{ vip: true }")),
                               target: QueryTarget(connectionID: open.id, connectionName: open.name, database: "shop", collection: "customers"))
        app.queries.save(savedQuery)
        check("a query is saved in the library", app.queries.library[savedQuery.id]?.name == "Self-Test VIPs")
        check("loading a saved query reports no problem", workspace.load(savedQuery) == nil)
        _ = await waitFor(20) { workspace.selectedTab?.collection?.query.filter == "{ vip: true }" && workspace.selectedTab?.collection?.isRunning == false }
        check("loading it opens its collection with its query", workspace.selectedTab?.collection?.query.filter == "{ vip: true }"
              && workspace.selectedTab?.collection?.documents.allSatisfy { $0["vip"] == .bool(true) } == true)
        app.queries.edit { $0.remove([savedQuery.id]) }

        // MARK: A link while the Connection Manager is open
        if let window = controller.window {
            ConnectionManager.show(app: app, over: window)
            _ = await waitFor { window.attachedSheet != nil }
            ConnectionManager.show(app: app, over: window, startingWith: .connectionString("mongodb://pug@links.example:27018/shop"))
            var linkHost = ""
            if case .editor(let editor)? = ConnectionManager.shownState?.page { linkHost = editor.draft.hosts.first?.host ?? "" }
            check("a link that comes while the Connection Manager is open opens its connection there", linkHost == "links.example", linkHost)
            ConnectionManager.closeIfOpen()
            _ = await waitFor { window.attachedSheet == nil }
        }

        // MARK: New Connection's kinds of database
        let missingLogos = DatabaseKind.allCases.filter { (NSImage(named: $0.logoName)?.size.width ?? 0) <= 0 }
        check("every kind of database has its logo", missingLogos.isEmpty, missingLogos.map(\.displayName).joined(separator: ", "))
        check("New Connection offers MongoDB first, then Amazon Aurora MySQL, Amazon DynamoDB, Amazon Redshift, Azure SQL Database, MariaDB, Microsoft SQL Server, MySQL, PostgreSQL, Redis, Snowflake and SQLite",
              DatabaseKind.offered == [.mongoDB, .auroraMySQL, .dynamoDB, .redshift, .azureSQL, .mariaDB, .sqlServer, .mySQL, .postgreSQL, .redis, .snowflake, .sqlite]
                  && DatabaseKind.offered.allSatisfy(\.isSupported),
              DatabaseKind.offered.map(\.displayName).joined(separator: ", "))
        if let window = controller.window {
            ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
            _ = await waitFor { window.attachedSheet != nil }
            var asksForKind = false
            if case .chooseKind? = ConnectionManager.shownState?.page { asksForKind = true }
            check("New Connection starts by asking for the kind of database", asksForKind)
            ConnectionManager.closeIfOpen()
            _ = await waitFor { window.attachedSheet == nil }
        }

        // MARK: Closing
        workspace.closeTab(workspace.tabs.first?.id ?? UUID())
        check("closing the tab leaves none", workspace.tabs.isEmpty)
        workspace.disconnect(open.id)
        check("disconnecting removes the connection from the tree", workspace.connections.isEmpty)

        // MARK: Windows
        checkRouting()
        await checkWindows(app: app, launchWindow: controller)
    }

    /// The first view of this class in `view`'s hierarchy.
    private static func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        if let match = view as? View { return match }
        for subview in view.subviews {
            if let found = find(type, in: subview) { return found }
        }
        return nil
    }

    private static func countDocuments(_ model: CollectionTabModel) async -> Int {
        (try? await model.session.count(of: model.namespace, spec: QuerySpec())) ?? -1
    }

    /// Rename Collection takes the name a collection has, white space at its ends and all, for no new name, and trims a name
    /// typed.
    static func checkCollectionRename() {
        let untouched = MainWindowController.newCollectionName(" a ", for: " a ")
        let typed = MainWindowController.newCollectionName(" b ", for: " a ")
        let unspaced = MainWindowController.newCollectionName("a", for: " a ")
        let blank = MainWindowController.newCollectionName("  ", for: " a ")
        check("Rename Collection takes the name a collection has, white space and all, for no new name, and trims a name typed",
              untouched == nil && typed == "b" && unspaced == "a" && blank == nil,
              [untouched, typed, unspaced, blank].map { $0.map { "“\($0)”" } ?? "none" }.joined(separator: " | "))
    }
}
#endif
