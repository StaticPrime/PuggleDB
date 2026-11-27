#if DEBUG
import AppKit
import PuggleDBKit

/// `-DBSelfTest YES`: drives the app against the in-memory sample server and prints `SELFTEST PASS` or `SELFTEST FAIL`
/// for each check, then `SELFTEST DONE` and quits. It uses the sample data only, never the saved connections, the
/// keychain or a real server, and doesn't need PuggleDB to be in front.
@MainActor
enum SelfTest {
    private static var passed = 0
    private static var failed = 0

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

    private static func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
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
    private static func waitFor(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    private static func run(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let controller = delegate.windowController else {
            check("the main window opens", false)
            return
        }
        let workspace = app.workspace
        check("the window opens with nothing connected", workspace.connections.isEmpty && workspace.tabs.isEmpty)
        check("the sample connections are listed", app.library.connections.count == 3)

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

        // MARK: A collection tab
        let customers = CollectionNamespace(database: "shop", collection: "customers")
        guard let model = workspace.openCollection(customers, in: open) else {
            check("a collection opens in a tab", false)
            return
        }
        check("a collection opens in a tab and runs its query", workspace.tabs.count == 1 && workspace.selectedTab?.collection === model)
        check("the first page loads", await waitFor { model.page != nil && !model.isRunning }, model.runError ?? "")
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
        _ = await waitFor { !model.isRunning }
        let points = model.documents.compactMap { $0.value(at: FieldPath(["loyalty", "points"]))?.exactInteger }
        check("the whole built query runs: groups, projection and sort",
              model.runError == nil && !model.documents.isEmpty && model.documents.allSatisfy { Set($0.keys).isSubset(of: ["_id", "email", "loyalty"]) }
                && points == points.sorted(),
              model.runError ?? model.query.filter)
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
        _ = await waitFor { !model.isRunning }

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
        if let readOnlySaved = app.library.connections.first(where: { $0.mongoDB.isReadOnly }) {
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
        var draft = ConnectionDraft(library: app.library)
        draft.profile.name = "Self-Test"
        draft.password = "secret"
        draft.profile.auth = Authentication(mechanism: .scramSHA256, username: "pug")
        let editor = ConnectionEditorState(app: app, draft: draft, isNew: true)
        let savedConnection = await editor.save()
        check("a new connection is saved", savedConnection != nil && app.library.connections.count == 4)
        if let savedConnection {
            let secrets = try? await app.library.secrets(for: savedConnection.id)
            check("its password goes to the secret store, not the settings", secrets?.password == "secret")
            let copy = try? await app.library.duplicate(savedConnection.id)
            var copiedPassword: String?
            if let copy { copiedPassword = (try? await app.library.secrets(for: copy.id))?.password }
            check("Duplicate copies the connection and its password", copiedPassword == "secret")
            await app.library.delete([savedConnection.id] + (copy.map { [$0.id] } ?? []))
            check("Delete removes connections", app.library.connections.count == 3)
        }
        let parsed = try? ConnectionDraft(parsing: "mongodb+srv://pug:pw@cluster0.example.net/shop?replicaSet=rs0", library: app.library)
        check("a pasted connection string fills in the settings", parsed?.serverType == .srv && parsed?.password == "pw" && parsed?.srvHost == "cluster0.example.net")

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

        // MARK: Closing
        workspace.closeTab(workspace.tabs.first?.id ?? UUID())
        check("closing the tab leaves none", workspace.tabs.isEmpty)
        workspace.disconnect(open.id)
        check("disconnecting removes the connection from the tree", workspace.connections.isEmpty)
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
}
#endif
