#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// What a module type's editor told the Browser and asked about, for the checks: the changes it reported, the
/// confirmations it asked for, and the answer the checks give them.
@MainActor
final class RedisModuleTypesLog {
    var changes: [RedisKeyChange] = []
    var asked: [RedisChangeRisk] = []
    var answer = true
}

/// The module types' editors' checks (module-types area), in the main self-test against the sample Redis (its stream
/// `events:orders` and JSON documents `product:<sku>`: streams and JSON in depth), and in the Redis self-test against
/// a real `redis:8` (every type, on keys of its own). Check names start with "redis module types: ".
extension SelfTest {
    /// The main self-test's way in: opens the sample library's Pug Cache (Redis) connection in a Redis window of its
    /// own, runs `checkRedisModuleTypes`, and closes the window.
    static func checkRedisModuleTypesOnSample(app: AppModel, from window: DatabaseWindowController?) async {
        guard let saved = app.library.connections.first(where: { $0.kind == .redis }),
              let controller = app.connect(saved, from: nil, inNewWindow: true) as? RedisWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("redis module types: the sample Redis connection opens in a Redis window", false)
            return
        }
        let connected = await waitFor(30) { connection.session != nil }
        check("redis module types: the sample Redis connection connects", connected, "\(connection.state)")
        if connected { await checkRedisModuleTypes(app: app, controller: controller, connection: connection) }
        controller.window?.close()
        window?.bringForward()
    }

    /// The module types' editors, against the server the connection reaches: the sample Redis (in the main self-test)
    /// for streams and JSON in depth, or a real server (in the Redis self-test) for every type.
    static func checkRedisModuleTypes(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        if DebugLaunchOptions.usesSampleRedis {
            await checkModuleStreamsOnSample(app: app, controller: controller, connection: connection)
            await checkModuleJSONOnSample(app: app, controller: controller, connection: connection)
            checkModuleTypeCommands()
        } else {
            await checkModuleTypesLive(app: app, controller: controller, connection: connection)
        }
    }

    // MARK: Helpers

    /// The logical database the checks make their keys in: one no other area's checks use (the transfers' use 9 to 14).
    static let moduleScratchDatabase = 15

    /// A key's context for an editor, reporting to a log.
    static func moduleContext(_ connection: RedisOpenConnection, database: Int, key: String, type: RedisKeyType, log: RedisModuleTypesLog,
                              window: NSWindow? = nil) -> RedisKeyContext {
        let context = RedisKeyContext(connection: connection, database: database, key: RedisKey(key), type: type)
        context.hostWindow = window
        context.changed = { log.changes.append($0) }
        context.confirm = { risk, _, _, _ in
            log.asked.append(risk)
            return log.answer
        }
        return context
    }

    /// Sends a command, for setting a check up; nil when it fails.
    @discardableResult
    static func moduleSend(_ connection: RedisOpenConnection, _ database: Int, _ words: [String]) async -> RedisValue? {
        guard let session = connection.session, let name = words.first else { return nil }
        return try? await session.send(RedisCommand(name, arguments: words.dropFirst().map { RedisArgument($0) }), database: database)
    }

    /// Shows an editor in a window of its own (invisible, behind the others), so its view loads its model; returns the
    /// window, to close.
    static func hostModuleEditor(_ context: RedisKeyContext) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: RedisModuleTypeEditor(context: context).frame(width: 960, height: 640))
        window.alphaValue = 0
        window.orderBack(nil)
        return window
    }

    /// The first view of a class in a view's subtree.
    static func firstSubview<View: NSView>(of type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        if let match = view as? View { return match }
        for subview in view.subviews {
            if let match = firstSubview(of: type, in: subview) { return match }
        }
        return nil
    }

    // MARK: Streams, on the sample

    private static func checkModuleStreamsOnSample(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        let log = RedisModuleTypesLog()
        let context = moduleContext(connection, database: 0, key: "events:orders", type: .stream, log: log, window: controller.window)
        let model = RedisStreamModel(context: context)
        await model.reload()
        check("redis module types: a stream opens with its entries, newest first, and its length", model.phase == .ready
              && model.info?.length == 120 && model.entries.count == 120 && model.entries.first?.id == model.info?.lastEntry?.id,
              "\(model.phase), \(model.entries.count) of \(model.info?.length ?? -1)")
        let names = model.columns.map { RedisKey($0.name).text }
        check("redis module types: the grid has a column for each field name, in the order first seen",
              names == ["order", "user", "sku", "quantity", "status"] && model.title(of: model.columns[0]) == "order", names.joined(separator: ", "))
        check("redis module types: the status bar counts the entries", model.entriesSummary == "120 entries", model.entriesSummary)
        await model.setOrder(.ascending)
        let ascending = model.entries
        check("redis module types: oldest first lists the stream the other way round",
              ascending.first?.id == model.info?.firstEntry?.id && ascending.count == 120 && zip(ascending, ascending.dropFirst()).allSatisfy { $0.id < $1.id })

        // Paging, both ways.
        let paged = RedisStreamModel(context: context)
        paged.pageSize = 50
        await paged.reload()
        let firstPage = paged.entries.count
        await paged.loadMore()
        await paged.loadMore()
        check("redis module types: entries load a page at a time until the stream ends, none twice",
              firstPage == 50 && paged.entries.count == 120 && Set(paged.entries.map(\.id)).count == 120 && paged.nextRange == nil,
              "\(firstPage), then \(paged.entries.count)")
        await paged.setOrder(.ascending)
        await paged.loadMore()
        check("redis module types: oldest first pages too", paged.entries.count == 100 && paged.entries.first?.id == ascending.first?.id
              && paged.entries.last?.id == ascending[99].id, "\(paged.entries.count)")

        // Ranges by ID and by time.
        model.rangeKind = .ids
        model.startID = ascending[10].id.description
        model.endID = ascending[19].id.description
        await model.applyRange()
        check("redis module types: a range by ID shows the entries between the two IDs", model.entries.map(\.id) == ascending[10...19].map(\.id)
              && model.isRangeNarrowed && model.entriesSummary == "10 entries in this range", model.entriesSummary)
        model.startID = "yesterday"
        check("redis module types: an ID that isn’t one is refused with a sentence", model.rangeProblem?.contains("isn’t an entry ID") == true)
        model.rangeKind = .times
        if let first = ascending.first?.id.date {
            model.startTime = first
            model.endTime = first.addingTimeInterval(1800)
            await model.applyRange()
            let low = UInt64((first.timeIntervalSince1970 / 60).rounded(.down) * 60_000)
            let high = UInt64(((first.timeIntervalSince1970 + 1800) / 60).rounded(.down) * 60_000 + 59_999)
            check("redis module types: a range by time shows the entries of those minutes", !model.entries.isEmpty && model.entries.count < 120
                  && model.entries.allSatisfy { (low...high).contains($0.id.milliseconds) }, "\(model.entries.count)")
        }
        await model.resetRange()
        check("redis module types: Show All shows the whole stream again", model.entries.count == 120 && !model.isRangeNarrowed)

        // Consumer groups, consumers and pending entries.
        await model.show(.groups)
        let groupNames = model.groups.map { RedisKey($0.name).text }
        let fulfillment = model.groups.first { RedisKey($0.name).text == "fulfillment" }
        let analytics = model.groups.first { RedisKey($0.name).text == "analytics" }
        check("redis module types: the stream’s consumer groups list with consumers, pending entries and the last delivered ID",
              groupNames == ["analytics", "fulfillment"] && fulfillment?.consumerCount == 3 && fulfillment?.pendingCount == 18
              && analytics?.pendingCount == 0 && fulfillment?.lastDeliveredID == ascending[104].id && fulfillment?.pending?.smallestID == ascending[4].id,
              "\(groupNames), \(String(describing: fulfillment))")
        if let fulfillment { await model.selectGroup(fulfillment.name) }
        check("redis module types: a group lists its consumers with their pending entries",
              model.consumers.map { RedisKey($0.name).text } == ["packer-1", "packer-2", "packer-3"] && model.consumers.map(\.pendingCount) == [7, 11, 0],
              "\(model.consumers.map { "\(RedisKey($0.name).text) \($0.pendingCount)" })")
        await model.showGroupPane(.pending)
        check("redis module types: a group lists its pending entries with consumer, idle time and deliveries",
              model.pending.count == 18 && model.pending.allSatisfy { $0.deliveryCount >= 1 } && model.pendingNext == nil, "\(model.pending.count)")
        await model.filterPending(by: Data("packer-1".utf8))
        check("redis module types: pending entries can be narrowed to one consumer’s",
              model.pending.count == 7 && model.pending.allSatisfy { $0.consumer == Data("packer-1".utf8) }, "\(model.pending.count)")

        // Editing, on a copy of the stream in a database of the checks' own.
        let scratch = "puggledb:selftest:orders", scratchDatabase = Self.moduleScratchDatabase
        await moduleSend(connection, 0, ["COPY", "events:orders", scratch, "DB", String(scratchDatabase), "REPLACE"])
        let copyContext = moduleContext(connection, database: scratchDatabase, key: scratch, type: .stream, log: log, window: controller.window)
        let editor = RedisStreamModel(context: copyContext)
        await editor.reload()
        let entry = RedisStreamAddEntryState(model: editor)
        entry.rows = [RedisStreamAddEntryState.Row(name: "order", value: "ord:selftest"), RedisStreamAddEntryState.Row(name: "status", value: "placed")]
        let saved = await entry.save()
        let added = editor.entries.first
        check("redis module types: Add Entry adds an entry with an ID Redis chooses, shown first and selected",
              saved && editor.info?.length == 121 && added.map { $0.fields.map { RedisKey($0.value).text } == ["ord:selftest", "placed"] } == true
              && editor.selection == Set(added.map { [$0.id] } ?? []) && log.changes.last == .valueChanged, editor.notice?.text ?? "")
        entry.idText = "1-1"
        check("redis module types: an entry ID that isn’t after the stream’s last is refused before it’s sent",
              entry.problem?.contains("must be greater than the stream’s last ID") == true, entry.problem ?? "")
        entry.idText = "0-0"
        let zero = entry.problem
        entry.idText = "*"
        entry.rows = [RedisStreamAddEntryState.Row()]
        check("redis module types: 0-0 and an entry without fields are refused with sentences",
              zero?.contains("0-0") == true && entry.problem == RedisStreamError.noFields.localizedDescription, "\(zero ?? ""); \(entry.problem ?? "")")
        if let added {
            await editor.deleteEntries([added.id])
            check("redis module types: deleting an entry asks first and removes it", editor.info?.length == 120 && log.asked.last == .delete
                  && !editor.entries.contains { $0.id == added.id })
        }
        let trim = RedisStreamTrimState(model: editor)
        trim.lengthText = "100"
        let trimmed = await trim.save()
        check("redis module types: Trim keeps the newest entries", trimmed && editor.info?.length == 100 && editor.entries.first?.id == ascending.last?.id,
              editor.notice?.text ?? "")

        await editor.show(.groups)
        let newGroup = RedisStreamGroupState(model: editor, group: nil)
        newGroup.name = "selftest"
        let created = await newGroup.save()
        let made = editor.groups.first { RedisKey($0.name).text == "selftest" }
        check("redis module types: New Group makes a group that reads new entries only", created && made?.lastDeliveredID == editor.info?.lastGeneratedID
              && editor.selectedGroup == made?.name, "\(String(describing: made))")
        newGroup.name = "fulfillment"
        check("redis module types: a group’s name that’s taken is refused", newGroup.problem?.contains("already has a group") == true)
        if let made {
            let setID = RedisStreamGroupState(model: editor, group: made)
            setID.startText = "0"
            let moved = await setID.save()
            check("redis module types: Set Last Delivered ID moves a group back to the start",
                  moved && editor.groups.first { $0.name == made.name }?.lastDeliveredID == .zero)
            await editor.deleteGroup(made.name)
            check("redis module types: deleting a group removes it", !editor.groups.contains { $0.name == made.name } && log.asked.last == .delete)
        }
        if let group = editor.groups.first(where: { RedisKey($0.name).text == "fulfillment" }) { await editor.selectGroup(group.name) }
        await editor.showGroupPane(.pending)
        await editor.filterPending(by: Data("packer-1".utf8))
        // The newest two: the trim above removed the oldest entries, which a claim skips (and drops from the pending list).
        let claimed = Array(editor.pending.suffix(2).map(\.id))
        editor.selectedPending = Set(claimed)
        let claim = RedisStreamClaimState(model: editor, ids: claimed)
        check("redis module types: Claim offers the consumer with the fewest pending entries", claim.consumer == "packer-3", claim.consumer)
        let didClaim = await claim.save()
        let packer3 = editor.consumers.first { RedisKey($0.name).text == "packer-3" }
        check("redis module types: Claim gives pending entries to another consumer", didClaim && packer3?.pendingCount == 2
              && editor.notice?.text == "Gave 2 entries to “packer-3”.", editor.notice?.text ?? "")
        await editor.filterPending(by: Data("packer-3".utf8))
        if let first = editor.pending.first?.id {
            await editor.acknowledge([first])
            check("redis module types: Acknowledge takes an entry off the pending list",
                  editor.pending.map(\.id) == [claimed[1]] && editor.group?.pendingCount == 17, "\(editor.pending.map(\.id))")
        }
        await editor.deleteConsumer(Data("packer-3".utf8))
        check("redis module types: removing a consumer drops it and its pending entries",
              editor.consumers.map { RedisKey($0.name).text } == ["packer-1", "packer-2"] && editor.group?.pendingCount == 16 && editor.pendingConsumer == nil,
              "\(editor.consumers.map { RedisKey($0.name).text }), \(editor.group?.pendingCount ?? -1)")

        // Production: a change the person declines isn't made.
        log.answer = false
        let declined = await editor.addEntry(id: .automatic, fields: [RedisStreamField(name: "order", value: "ord:declined")])
        log.answer = true
        check("redis module types: a change the confirmation declines isn’t made", !declined && editor.info?.length == 100 && log.asked.last == .edit)

        // A read-only connection reads but changes nothing.
        let readOnly = SavedConnection(redis: RedisProfile(name: "Self-Test Read-Only Cache", color: .graphite,
                                                           hosts: connection.profile.hosts, database: 0, isReadOnly: true))
        try? await app.library.save(readOnly, secrets: ConnectionSecrets())
        let lockedConnection = controller.workspace.connect(readOnly)
        if await waitFor(30, { lockedConnection.session != nil }) {
            let locked = RedisStreamModel(context: moduleContext(lockedConnection, database: scratchDatabase, key: scratch, type: .stream, log: log))
            await locked.reload()
            let tried = await locked.addEntry(id: .automatic, fields: [RedisStreamField(name: "order", value: "ord:locked")])
            check("redis module types: on a read-only connection a stream shows, and edits are refused with the reason", locked.phase == .ready
                  && !locked.canEdit && !tried && locked.notice?.text == RedisModuleText.readOnly && locked.readOnlyHelp == RedisModuleText.readOnly
                  && !locked.canPerform(.addElement))
        } else {
            check("redis module types: a read-only connection to the sample connects", false, "\(lockedConnection.state)")
        }
        controller.workspace.disconnect(readOnly.id)
        await app.library.delete([readOnly.id])

        // The view: it loads its model, and its grid shows every entry with a column per field.
        let window = hostModuleEditor(context)
        let shown = await waitFor(10) { (RedisModuleTypeCommands.editor(for: context) as? RedisStreamModel)?.phase == .ready }
        let grid = await waitFor(5) { firstSubview(of: RedisStreamTableView.self, in: window.contentView)?.numberOfRows == 120 }
        let table = firstSubview(of: RedisStreamTableView.self, in: window.contentView)
        check("redis module types: the stream editor’s view shows the entries in a grid", shown && grid && table?.tableColumns.count == 6
              && table?.tableColumns.first?.title == "Entry ID" && table?.tableColumns[1].title == "order", "\(table?.numberOfRows ?? -1) rows")
        check("redis module types: the Value menu’s commands reach the stream editor",
              RedisModuleTypeCommands.canPerform(.addElement, for: context) && RedisModuleTypeCommands.editor(for: context)?.title(for: .addElement) == "Add Entry…"
              && !RedisModuleTypeCommands.canPerform(.deleteElement, for: context))
        window.close()

        // A key that changed type, then vanished, is said so, and the Browser told.
        await moduleSend(connection, scratchDatabase, ["DEL", scratch])
        await moduleSend(connection, scratchDatabase, ["SET", scratch, "now a string"])
        log.changes = []
        let retyped = RedisStreamModel(context: copyContext)
        await retyped.reload()
        check("redis module types: a stream that became another type says so and tells the Browser",
              retyped.phase == .retyped(.string) && log.changes == [.valueChanged], "\(retyped.phase)")
        await moduleSend(connection, scratchDatabase, ["DEL", scratch])
        log.changes = []
        await retyped.reload()
        check("redis module types: a stream that vanished says so and tells the Browser", retyped.phase == .missing && log.changes == [.deleted],
              "\(retyped.phase)")
    }

    // MARK: JSON, on the sample

    private static func checkModuleJSONOnSample(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        let log = RedisModuleTypesLog()
        let big = moduleContext(connection, database: 0, key: "product:PUG-HARNESS-S", type: .json, log: log, window: controller.window)
        let model = RedisJSONModel(context: big)
        await model.reload()
        let root = RedisJSONPath.root
        let reviews = root.appending(member: "reviews")
        check("redis module types: a big JSON document loads a level at a time, its containers unopened",
              model.phase == .ready && model.isLazy && model.root?.children?.count == 12 && model.nodes[reviews]?.type == .array
              && model.nodes[reviews]?.children == nil && model.nodes[reviews]?.length == 8, "\(model.phase), lazy \(model.isLazy)")
        check("redis module types: numbers keep the text the server wrote", model.nodes[root.appending(member: "price")]?.value == .number("28.99"),
              "\(String(describing: model.nodes[root.appending(member: "price")]?.value))")
        let rowsBefore = model.rows.count
        await model.expand(reviews)
        check("redis module types: opening a container loads its children", model.nodes[reviews]?.children?.count == 8
              && model.rows.count == rowsBefore + 8 && model.nodes[reviews.appending(index: 0)]?.type == .object, "\(model.rows.count)")
        model.collapse(reviews)
        check("redis module types: closing a container hides its children", model.rows.count == rowsBefore)
        check("redis module types: a container’s row says how big it is", model.summary(of: model.nodes[reviews]!) == "[…]  8 items")
        let small = RedisJSONModel(context: moduleContext(connection, database: 0, key: "product:PUG-HARNESS-M", type: .json, log: log))
        await small.reload()
        check("redis module types: a small JSON document loads whole", small.phase == .ready && !small.isLazy
              && small.nodes[root.appending(member: "tags").appending(index: 0)]?.value == .string("harness"), "lazy \(small.isLazy)")

        // Editing, on a copy in a database of the checks' own.
        let scratch = "puggledb:selftest:product", scratchDatabase = Self.moduleScratchDatabase
        await moduleSend(connection, 0, ["COPY", "product:PUG-HARNESS-S", scratch, "DB", String(scratchDatabase), "REPLACE"])
        defer { Task { await moduleSend(connection, scratchDatabase, ["DEL", scratch]) } }
        let context = moduleContext(connection, database: scratchDatabase, key: scratch, type: .json, log: log, window: controller.window)
        let editor = RedisJSONModel(context: context)
        await editor.reload()
        let price = root.appending(member: "price")
        await editor.setValue(at: price, json: "12345678901234567890")
        check("redis module types: editing a value keeps a big integer’s every digit",
              editor.nodes[price]?.value == .number("12345678901234567890") && log.changes.last == .valueChanged, editor.notice?.text ?? "")
        let stock = root.appending(member: "stock")
        let addedMember = await editor.addMember(to: stock, name: "aisle", json: "\"3B\"")
        check("redis module types: a member is added to an object, shown and selected", addedMember
              && editor.nodes[stock.appending(member: "aisle")]?.value == .string("3B") && editor.selection == stock.appending(member: "aisle"))
        let duplicate = await editor.addMember(to: stock, name: "aisle", json: "1")
        check("redis module types: a member’s name the object has is refused", !duplicate && editor.notice?.text.contains("already has a member") == true,
              editor.notice?.text ?? "")
        let tags = root.appending(member: "tags")
        await editor.appendItem(to: tags, json: "\"selftest\"")
        check("redis module types: an item is added to the end of an array", editor.nodes[tags]?.length == 4
              && editor.nodes[tags.appending(index: 3)]?.value == .string("selftest"))
        let name = root.appending(member: "name")
        let invalid = await editor.setValue(at: name, json: "{nope")
        check("redis module types: text that isn’t JSON is refused, saying where", !invalid && editor.notice?.text.contains("isn’t valid JSON") == true
              && editor.notice?.text.contains("at character") == true, editor.notice?.text ?? "")
        if let value = editor.nodes[name]?.value {
            let edit = RedisJSONEditState(model: editor, path: name, value: value)
            edit.text = "\"Self-Test Harness\""
            let ok = edit.problem == nil ? await edit.save() : false
            check("redis module types: Edit Value saves JSON text at a path", ok && editor.nodes[name]?.value == .string("Self-Test Harness"))
            edit.text = "[1, 2,"
            check("redis module types: Edit Value checks the JSON as it’s typed", edit.problem?.contains("isn’t valid JSON") == true)
        }
        let variants = root.appending(member: "variants")
        await editor.delete(variants)
        check("redis module types: deleting a path removes it", editor.nodes[variants] == nil && log.asked.last == .delete && editor.phase == .ready)
        editor.copyPath(stock.appending(member: "count"))
        check("redis module types: Copy Path copies the path as the server reads it",
              NSPasteboard.general.string(forType: .string) == "$.stock.count", NSPasteboard.general.string(forType: .string) ?? "")
        await editor.copyValue(tags)
        check("redis module types: Copy Value copies the value as JSON", (try? RedisJSONDocumentValue(parsing: NSPasteboard.general.string(forType: .string) ?? ""))?.count == 4)

        await editor.show(.text)
        let document = try? RedisJSONDocumentValue(parsing: editor.documentText)
        check("redis module types: the whole document shows as text", document?.value(at: name) == .string("Self-Test Harness")
              && document?.value(at: price) == .number("12345678901234567890"))
        editor.draftText = editor.documentText.replacingOccurrences(of: "\"USD\"", with: "\"EUR\"")
        let savedText = await editor.saveDraft()
        check("redis module types: the document’s text can be edited and saved whole", savedText
              && (try? RedisJSONDocumentValue(parsing: editor.documentText))?.value(at: root.appending(member: "currency")) == .string("EUR"))
        editor.draftText = "{\"broken\": "
        check("redis module types: the document’s text is checked before it’s saved", editor.draftProblem != nil && editor.hasDraftChanges)
        editor.revertDraft()
        await editor.show(.tree)

        log.answer = false
        let declined = await editor.setValue(at: name, json: "\"Declined\"")
        log.answer = true
        check("redis module types: a JSON edit the confirmation declines isn’t made", !declined && editor.nodes[name]?.value == .string("Self-Test Harness"))
        await editor.loadWhole()
        check("redis module types: Load Whole Value loads every level at once", !editor.isLazy && editor.nodes[reviews.appending(index: 0)]?.children != nil)

        // The view loads its model, and the Value menu reaches it.
        let window = hostModuleEditor(big)
        let shown = await waitFor(10) { (RedisModuleTypeCommands.editor(for: big) as? RedisJSONModel)?.phase == .ready }
        check("redis module types: the JSON editor’s view loads the document", shown)
        check("redis module types: the Value menu’s commands reach the JSON editor",
              RedisModuleTypeCommands.canPerform(.addElement, for: big) && RedisModuleTypeCommands.canPerform(.loadWholeValue, for: big)
              && RedisModuleTypeCommands.editor(for: big)?.title(for: .addElement) == "Add Member…")
        window.close()

        await editor.delete(.root)
        let exists = await moduleSend(connection, scratchDatabase, ["EXISTS", scratch])
        check("redis module types: deleting the root deletes the key and tells the Browser", editor.phase == .missing && log.changes.last == .deleted
              && exists?.int == 0)
    }

    // MARK: The Value menu's registry

    private static func checkModuleTypeCommands() {
        check("redis module types: the module types’ editor knows which types are its own",
              RedisModuleTypeEditor.handles(.stream) && RedisModuleTypeEditor.handles(.tDigest) && RedisModuleTypeEditor.handles(RedisModuleTypeEditor.arrayType)
              && !RedisModuleTypeEditor.handles(.hash) && !RedisModuleTypeEditor.handles(.string))
    }
}
#endif
