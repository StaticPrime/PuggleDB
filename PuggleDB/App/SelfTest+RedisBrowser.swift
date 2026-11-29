#if DEBUG
import AppKit
import PuggleDBKit

/// The self-tests' checks of the Browser (Browser area): the key list and tree, the filters, Scan More and Scan to the
/// End, keys' information, each core type's editing, the formats and decompression, New Key for every type the server
/// has, rename, time to live, duplicate and delete, Delete Keys Matching…, Flush Database…, read-only and production
/// connections, the menus and context menus. Check names start with "redis browser: ".
///
/// The same checks run twice: in the main self-test against the sample Redis (`checkRedisBrowserSample`, with the
/// sample's own data in db0 and scratch databases 5 to 8, which the sample leaves empty), and in the Redis self-test
/// against a real server (`checkRedisBrowser`, databases 5 to 7, plus search by values in db0). They write only keys
/// named `puggledb:selftest:browser:…` (and in the sample's db8, `selftest:big:…`), and delete them, but the scratch
/// databases are emptied before and after, whatever else is in them. On a server with search, Flush Database… is checked
/// up to its question and then cancelled, since flushing any database drops every search index on the server.
extension SelfTest {
    private static let browserPrefix = "puggledb:selftest:browser:"

    /// The Redis self-test's Browser checks, against the real server.
    static func checkRedisBrowser(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        guard !connection.isCluster else {
            check("redis browser: (a cluster has only database 0; the Browser's checks need scratch databases)", true)
            return
        }
        await checkRedisBrowserFlow(app: app, controller: controller, connection: connection, isSample: false)
    }

    /// The main self-test's Browser checks, against the sample Redis: the sample library's Redis connection opened in a
    /// Redis window of its own, which is closed afterwards.
    static func checkRedisBrowserSample(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window, let saved = app.library.connections.first(where: { $0.kind == .redis }) else {
            check("redis browser: the sample Redis connection is there", false)
            return
        }
        guard let controller = app.connect([saved], from: mongoNSWindow, inNewWindow: false) as? RedisWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("redis browser: the sample Redis connection opens in a Redis window", false)
            return
        }
        let connected = await waitFor(20) { connection.session != nil && connection.keyspace != nil }
        check("redis browser: the sample Redis connection connects", connected, "\(connection.state)")
        if connected {
            await checkRedisBrowserFlow(app: app, controller: controller, connection: connection, isSample: true)
        }
        controller.window?.close()
        mongoWindow.bringForward()
    }

    // MARK: The flow

    private static func checkRedisBrowserFlow(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection, isSample: Bool) async {
        guard let session = connection.session else { return }
        let confirmsDeletes = app.settings.confirmsDeletes
        let format = controller.workspace.valueFormat
        // Deletes are asked about only where a check says so.
        app.settings.confirmsDeletes = false
        let scratch = 5
        await clearScratch(session, scratch)
        guard await seedBrowserKeys(session, database: scratch, fieldTTL: connection.capabilities.hashFieldExpiration) else {
            check("redis browser: the scratch keys are written", false)
            return
        }
        let browser = controller.workspace.openBrowser(in: connection, database: scratch)
        await waitForPage(browser)
        await checkBrowserReading(browser, controller: controller, session: session, database: scratch)
        await checkBrowserEditing(browser, session: session, database: scratch, fieldTTL: connection.capabilities.hashFieldExpiration)
        await checkBrowserFormats(app: app, browser, controller: controller, connection: connection, database: scratch, isSample: isSample)
        await checkBrowserNewKeys(browser, session: session, database: scratch)
        await checkBrowserKeyCommands(app: app, browser, controller: controller, session: session, database: scratch)
        await checkBrowserMenus(browser, controller: controller)
        await checkBrowserBulk(controller: controller, connection: connection, session: session, database: 6)
        await checkBrowserFlush(controller: controller, connection: connection, session: session, database: 7)
        await checkBrowserCarefulConnections(app: app, controller: controller, connection: connection, session: session, database: scratch, isSample: isSample)
        if isSample {
            await checkBrowserSampleData(controller: controller, connection: connection, session: session)
            await checkBrowserSmoothness(controller: controller, connection: connection, session: session, database: 8)
        } else if connection.capabilities.search {
            await checkBrowserSearch(controller: controller, connection: connection, session: session)
        }

        // MARK: Cleaning up
        await clearScratch(session, scratch)
        controller.setFormat(format)
        app.settings.confirmsDeletes = confirmsDeletes
        controller.workspace.closeTabs { $0.category == .browser }
        await connection.refreshKeyspace()
    }

    // MARK: Reading

    private static func checkBrowserReading(_ browser: RedisBrowserModel, controller: RedisWindowController, session: any RedisSession,
                                            database: Int) async {
        let seeded = browserKeys
        check("redis browser: the Browser opens as a tree, scanned to the end of a small database",
              browser.viewMode == .tree && browser.scanState?.isFinished == true && browser.keyCount == seeded.count,
              "\(browser.viewMode) \(browser.keyCount) of \(seeded.count), \(String(describing: browser.scanState?.isFinished))")
        check("redis browser: the footer says every key was scanned", RedisBrowserFooterText.status(browser) == "All \(RedisBrowserText.keys(seeded.count))",
              RedisBrowserFooterText.status(browser))

        // The tree.
        let top = RedisKeyTree.FolderID(segments: ["puggledb", "selftest", "browser"].map { Data($0.utf8) })
        let built = await waitFor { browser.treeSnapshot.tree.folder(top)?.keyCount == seeded.count }
        let folder = RedisKeyTree.FolderID(segments: top.segments + [Data("folder".utf8)])
        check("redis browser: the tree splits names on “:”, each folder with its keys and its share",
              built && browser.treeSnapshot.tree.folder(folder)?.keyCount == 3
                  && abs((browser.treeSnapshot.tree.folder(folder)?.fraction ?? 0) - 3 / Double(seeded.count)) < 0.0001,
              "\(String(describing: browser.treeSnapshot.tree.folder(folder)))")
        let outline = browser.listController.outline
        let expanded = await waitFor { browser.listController.row(of: .folder(folder)) != nil }
        check("redis browser: the tree opens the single folders on the way down, and shows the keys under them",
              expanded && outline.numberOfRows > seeded.count / 2, "\(outline.numberOfRows) rows")
        if let row = browser.listController.row(of: .folder(folder)) {
            let menu = NSMenu()
            browser.listController.build(menu, forRow: row)
            check("redis browser: a folder’s context menu filters on it, copies its pattern, transfers and deletes its keys",
                  menuTitles(menu) == ["Show Only This Folder’s Keys", "Copy Pattern", "-", "Export Keys Matching…", "Copy Keys Matching To…", "-",
                                       "Delete Keys Matching…"], menuTitles(menu).joined(separator: ", "))
            check("redis browser: a folder’s pattern escapes its name and ends with its delimiter and *",
                  browser.pattern(for: folder)?.text == browserPrefix + "folder:*", browser.pattern(for: folder)?.text ?? "")
        }

        // The list.
        browser.setViewMode(.list)
        let listed = await waitFor { browser.listController.table.numberOfRows == seeded.count }
        let sorted = zip(browser.sortedKeys, browser.sortedKeys.dropFirst()).allSatisfy { RedisKeyOrder.precedes($0, $1) }
        check("redis browser: the list has a row for each key, sorted by name as people read them", listed && sorted,
              "\(browser.listController.table.numberOfRows) rows")
        check("redis browser: the list has real column headers: type, name, TTL, length and memory",
              browser.listController.table.tableColumns.map(\.title) == ["Type", "Name", "TTL", "Length", "Memory"]
                  && browser.listController.table.headerView != nil)
        browser.keysCameIntoView(browser.keys)
        let read = await waitFor(10) { browser.infos.count == seeded.count }
        let hash = RedisKey(browserPrefix + "hash")
        let expiring = RedisKey(browserPrefix + "string:ttl")
        check("redis browser: keys’ information is read for the rows asked for: type, length, time to live and memory",
              read && browser.infos[hash]?.type == .hash && browser.infos[hash]?.length == 3 && browser.infos[RedisKey(browserPrefix + "zset")]?.length == 3
                  && browser.infos[expiring]?.ttl?.seconds != nil && browser.infos[hash]?.ttl == .persistent && browser.infos[hash]?.memoryUsage.bytes != nil,
              "\(browser.infos.count) read; \(String(describing: browser.infos[hash]))")
        browser.setSortOrder(RedisBrowserModel.SortOrder(column: .length, ascending: false))
        let lengths = browser.sortedKeys.compactMap { browser.infos[$0]?.length }
        check("redis browser: sorting by length puts the longest first", lengths == lengths.sorted(by: >) && !lengths.isEmpty, "\(lengths.prefix(5))")
        browser.setSortOrder(RedisBrowserModel.SortOrder())

        // A key's row's context menu.
        if let row = browser.listController.row(of: .key(hash)) {
            let menu = NSMenu()
            browser.listController.build(menu, forRow: row)
            check("redis browser: a key’s context menu copies its name, renames, sets a time to live, duplicates, transfers, deletes and shows it in the tree",
                  menuTitles(menu) == ["Copy Name", "Copy Name as Hex", "-", "Rename…", "Set Time to Live…", "Duplicate…", "-", "Export…", "Copy To…", "-",
                                       "Delete…", "-", "Show in Tree"], menuTitles(menu).joined(separator: ", "))
        }

        // Filters.
        browser.patternText = browserPrefix + "folder:*"
        browser.applyPattern()
        await waitForPage(browser)
        check("redis browser: a pattern shows the keys it matches", browser.keyCount == 3 && browser.keys.allSatisfy { $0.text.hasPrefix(browserPrefix + "folder:") },
              "\(browser.keyCount)")
        check("redis browser: …and is remembered among the database’s recent patterns", browser.recentPatterns.first == browserPrefix + "folder:*")
        browser.patternText = browserPrefix + "zset"
        browser.applyPattern()
        await waitForPage(browser)
        check("redis browser: a name without wildcards is looked up exactly, with its type",
              browser.wasExactLookup && browser.keys == [RedisKey(browserPrefix + "zset")] && browser.type(of: RedisKey(browserPrefix + "zset")) == .sortedSet,
              "\(browser.keys)")
        browser.patternText = browserPrefix + "nothing-here"
        browser.applyPattern()
        await waitForPage(browser)
        check("redis browser: a name that isn’t there finds nothing, and says so", browser.wasExactLookup && browser.keyCount == 0
              && RedisBrowserFooterText.status(browser) == "No key has that name", RedisBrowserFooterText.status(browser))
        browser.patternText = browserPrefix + "\\xff*"
        browser.applyPattern()
        await waitForPage(browser)
        check("redis browser: a pattern can name bytes that aren’t UTF-8 as \\xHH", browser.keys == [binaryKey], "\(browser.keys)")
        browser.clearPattern()
        browser.setTypeFilter(.sortedSet)
        await waitForPage(browser)
        check("redis browser: the type filter shows only keys of that type", browser.keyCount == 1 && browser.keys.first == RedisKey(browserPrefix + "zset"),
              "\(browser.keys)")
        check("redis browser: the transfers start from the Browser’s filter, or its selection",
              browser.transferFilter?.types == [.sortedSet] && browser.selectedTransferKeys.isEmpty)
        browser.setTypeFilter(nil)
        await waitForPage(browser)
        check("redis browser: clearing the filters shows every key again", browser.keyCount == seeded.count, "\(browser.keyCount)")
        check("redis browser: binary key names are listed exactly, shown with \\xHH for bytes that aren’t UTF-8 and ␀ for NUL",
              browser.keys.contains(binaryKey) && binaryKey.shown(in: browser.connection) == browserPrefix + "\\xff\\xfe␀",
              binaryKey.shown(in: browser.connection))
        browser.copyNames([binaryKey])
        let copied = NSPasteboard.general.string(forType: .string)
        browser.copyNames([binaryKey], hex: true)
        check("redis browser: Copy Name copies the name as text, and as hex", copied == binaryKey.text
              && NSPasteboard.general.string(forType: .string) == binaryKey.hex)
        browser.setViewMode(.tree)
    }

    // MARK: Editing

    private static func checkBrowserEditing(_ browser: RedisBrowserModel, session: any RedisSession, database: Int, fieldTTL: Bool) async {
        func text(_ value: RedisValue?) -> String? { value?.string }

        // A string, its time to live kept.
        if case .string(let model)? = await openValue(browser, RedisKey(browserPrefix + "string:ttl")) {
            _ = await waitFor { model.formatted != nil }
            model.beginEditing()
            _ = await waitFor { model.isEditing }
            model.editText = "still expires"
            model.save()
            let saved = await waitFor { !model.isEditing && !model.isSaving }
            let value = await run(session, database, "GET", RedisArgument(browserPrefix + "string:ttl"))
            let ttl = await run(session, database, "PTTL", RedisArgument(browserPrefix + "string:ttl"))
            check("redis browser: a string’s value is edited, keeping its time to live",
                  saved && text(value) == "still expires" && (ttl?.int ?? 0) > 0, "\(String(describing: value)) \(String(describing: ttl)) \(model.problem ?? "")")
        } else {
            check("redis browser: a string opens in the string editor", false)
        }

        // A hash: values kept with their field's time to live, times to live set and removed, fields added and deleted.
        if case .hash(let model)? = await openValue(browser, RedisKey(browserPrefix + "hash")) {
            _ = await waitFor { !model.isLoading && model.rows.count == 3 }
            check("redis browser: a hash’s fields are listed, with their times to live", model.rows.count == 3
                  && (!fieldTTL || model.rows.contains { $0.fieldText == "treats" && $0.ttl?.seconds != nil }), "\(model.rows.map(\.fieldText))")
            let problem = await model.save("Tokyo", of: Data("city".utf8))
            let city = await run(session, database, "HGET", RedisArgument(browserPrefix + "hash"), "city")
            check("redis browser: a field’s value is edited", problem == nil && text(city) == "Tokyo", problem ?? "\(String(describing: city))")
            if fieldTTL {
                let saved = await model.save("13", of: Data("treats".utf8))
                let ttl = await run(session, database, "HPTTL", RedisArgument(browserPrefix + "hash"), "FIELDS", 1, "treats")
                check("redis browser: …and keeps the field’s own time to live", saved == nil && (ttl?.elements?.first?.int ?? -1) > 0,
                      saved ?? "\(String(describing: ttl))")
                model.beginTTLEdit(Data("name".utf8))
                model.editText = "300"
                model.commitEdit()
                let set = await waitFor { model.editing == nil }
                let named = await run(session, database, "HTTL", RedisArgument(browserPrefix + "hash"), "FIELDS", 1, "name")
                model.beginTTLEdit(Data("name".utf8))
                model.editText = ""
                model.commitEdit()
                let removed = await waitFor { model.editing == nil }
                let lasting = await run(session, database, "HTTL", RedisArgument(browserPrefix + "hash"), "FIELDS", 1, "name")
                check("redis browser: a field’s time to live is set, then removed", set && removed && (named?.elements?.first?.int ?? 0) > 200
                      && lasting?.elements?.first?.int == -1, "\(String(describing: named)) → \(String(describing: lasting)) \(model.problem ?? "")")
            }
            let added = await model.add([["owner", "Ada"] + (fieldTTL ? [""] : [])])
            let owner = await run(session, database, "HGET", RedisArgument(browserPrefix + "hash"), "owner")
            check("redis browser: a field is added", added == nil && text(owner) == "Ada", added ?? "\(String(describing: owner))")
            _ = await waitFor { model.rows.contains { $0.field == Data("owner".utf8) } }
            model.selection = [Data("owner".utf8)]
            model.deleteSelected()
            let deleted = await waitFor { model.rows.allSatisfy { $0.field != Data("owner".utf8) } }
            let exists = await run(session, database, "HEXISTS", RedisArgument(browserPrefix + "hash"), "owner")
            check("redis browser: a field is deleted", deleted && exists?.int == 0)
        } else {
            check("redis browser: a hash opens in the hash editor", false)
        }

        // A list.
        if case .list(let model)? = await openValue(browser, RedisKey(browserPrefix + "list")) {
            _ = await waitFor { !model.isLoading && model.rows.count == 4 }
            let saved = await model.save("z", at: 0)
            let first = await run(session, database, "LINDEX", RedisArgument(browserPrefix + "list"), 0)
            check("redis browser: a list’s element is edited by its index", saved == nil && text(first) == "z", saved ?? "")
            let pushed = await model.push(["e"], to: .tail)
            let length = await run(session, database, "LLEN", RedisArgument(browserPrefix + "list"))
            check("redis browser: an element is pushed at the tail", pushed == nil && length?.int == 5, pushed ?? "\(String(describing: length))")
            _ = await waitFor { !model.isLoading }
            model.jumpText = "-1"
            model.jump()
            let jumped = await waitFor { !model.isLoading && model.offset == 4 && model.rows.first?.text == "e" }
            check("redis browser: jumping to an index (-1, the last) shows the elements from there", jumped, "\(model.offset) \(model.rows.map(\.text))")
            model.removeFromEnd()
            await answerAlert(on: browser.hostWindow)
            let afterPop = await waitForValue { await run(session, database, "LLEN", RedisArgument(browserPrefix + "list"))?.int == 4 }
            check("redis browser: elements are taken off the tail", afterPop)
            model.jumpText = ""
            model.jump()
            _ = await waitFor { !model.isLoading && model.rows.count == 4 }
            if let row = model.rows.first(where: { $0.text == "b" }) {
                model.selection = [row.index]
                model.deleteSelected()
                let question = await answerAlert(on: browser.hostWindow)
                let removed = await waitForValue {
                    let elements = await run(session, database, "LRANGE", RedisArgument(browserPrefix + "list"), 0, -1)?.elements?.compactMap(\.string) ?? []
                    return !elements.contains("b") && elements.count == 3
                }
                check("redis browser: an element is removed by its value, after choosing all equal ones or the first", removed
                      && question?.contains("Remove “b” from the list?") == true, question ?? "no question")
            }
        } else {
            check("redis browser: a list opens in the list editor", false)
        }

        // A set.
        if case .set(let model)? = await openValue(browser, RedisKey(browserPrefix + "set")) {
            _ = await waitFor { !model.isLoading && model.rows.count == 3 }
            let added = await model.add(["purple"])
            _ = await waitFor { model.rows.contains { $0.member == Data("purple".utf8) } }
            model.selection = [Data("purple".utf8)]
            model.deleteSelected()
            let removed = await waitFor { !model.rows.contains { $0.member == Data("purple".utf8) } }
            let member = await run(session, database, "SISMEMBER", RedisArgument(browserPrefix + "set"), "purple")
            check("redis browser: a set’s member is added, then removed", added == nil && removed && member?.int == 0, added ?? "")
        } else {
            check("redis browser: a set opens in the set editor", false)
        }

        // A sorted set.
        if case .sortedSet(let model)? = await openValue(browser, RedisKey(browserPrefix + "zset")) {
            _ = await waitFor { !model.isLoading && model.rows.count == 3 }
            check("redis browser: a sorted set’s members go by rank, lowest score first, each score exactly as written",
                  model.rows.map(\.scoreText) == ["0.1", "1.5", "2"] && model.rows.first?.rank == 0, "\(model.rows.map(\.scoreText))")
            model.setDescending(true)
            _ = await waitFor { !model.isLoading && model.rows.first?.scoreText == "2" }
            check("redis browser: …or highest first", model.rows.map(\.scoreText) == ["2", "1.5", "0.1"], "\(model.rows.map(\.scoreText))")
            model.beginEditing(Data("Basil".utf8))
            model.editText = "7.25"
            model.commitEdit()
            _ = await waitFor { model.editing == nil }
            let score = await run(session, database, "ZSCORE", RedisArgument(browserPrefix + "zset"), "Basil")
            check("redis browser: a member’s score is edited", score?.string == "7.25" || score?.double == 7.25, "\(String(describing: score))")
            _ = await run(session, database, "ZREM", RedisArgument(browserPrefix + "zset"), "Mochi")
            model.beginEditing(Data("Mochi".utf8))
            model.editText = "5"
            model.commitEdit()
            let refused = await waitFor { model.problem != nil }
            let resurrected = await run(session, database, "ZSCORE", RedisArgument(browserPrefix + "zset"), "Mochi")
            check("redis browser: editing the score of a member removed meanwhile never brings it back", refused && resurrected?.isNull == true,
                  "\(String(describing: resurrected)) \(model.problem ?? "")")
            model.problem = nil
            model.cancelEdit()
            model.increment(Data("Luna".utf8))
            await answerAlert(on: browser.hostWindow)
            let incremented = await waitForValue { await run(session, database, "ZSCORE", RedisArgument(browserPrefix + "zset"), "Luna")?.double == 3 }
            check("redis browser: a member’s score is incremented", incremented)
        } else {
            check("redis browser: a sorted set opens in the sorted set editor", false)
        }

        // The last element taken out takes the key with it.
        if case .set(let model)? = await openValue(browser, RedisKey(browserPrefix + "lonely")) {
            _ = await waitFor { !model.isLoading && model.rows.count == 1 }
            model.selection = [Data("only".utf8)]
            model.deleteSelected()
            let gone = await waitFor { !browser.keys.contains(RedisKey(browserPrefix + "lonely")) && browser.details == nil }
            let exists = await run(session, database, "EXISTS", RedisArgument(browserPrefix + "lonely"))
            check("redis browser: deleting the last member deletes the key, and it leaves the list and the tree", gone && exists?.int == 0,
                  "\(String(describing: exists))")
        } else {
            check("redis browser: a set with one member opens", false)
        }
    }

    // MARK: Formats

    private static func checkBrowserFormats(app: AppModel, _ browser: RedisBrowserModel, controller: RedisWindowController, connection: RedisOpenConnection,
                                            database: Int, isSample: Bool) async {
        func formatted(_ name: String, as format: RedisValueFormat) async -> RedisFormattedValue? {
            controller.setFormat(format)
            guard case .string(let model)? = await openValue(browser, RedisKey(browserPrefix + name)) else { return nil }
            _ = await waitFor { model.formatted?.format == format }
            return model.formatted
        }
        if case .tree(let node)? = await formatted("msgpack", as: .messagePack)?.content {
            check("redis browser: MessagePack shows as a tree", node["name"]?.stringValue == "Biscuit", node.oneLineText)
        } else {
            check("redis browser: MessagePack shows as a tree", false)
        }
        if case .tree(let node)? = await formatted("vector", as: .vector32)?.content {
            check("redis browser: a 32-bit float vector shows as its numbers", node.count == 4 && node[0]?.numberText == "0.5", node.oneLineText)
        } else {
            check("redis browser: a 32-bit float vector shows as its numbers", false)
        }
        let hex = await formatted("string", as: .hex)
        check("redis browser: Hex shows every byte, and can’t be edited", hex?.content == .text(RedisTextEscaping.hex(Data("hello pug".utf8)))
              && hex?.isEditable == false)
        if case .tree(let node)? = await formatted("json-text", as: .json)?.content {
            check("redis browser: JSON shows as a tree", node["age"]?.numberText == "4", node.oneLineText)
        } else {
            check("redis browser: JSON shows as a tree", false)
        }
        if case .failed(let failure)? = await formatted("string", as: .json)?.content {
            check("redis browser: a value that isn’t JSON shows as text, with why", failure.rawText == "hello pug" && !failure.reason.isEmpty, failure.reason)
        } else {
            check("redis browser: a value that isn’t JSON shows as text, with why", false)
        }
        if case .date? = await formatted("timestamp", as: .timestamp)?.content {
            check("redis browser: a timestamp shows as a date", true)
        } else {
            check("redis browser: a timestamp shows as a date", false)
        }
        let item = NSMenuItem(title: "JSON", action: #selector(RedisWindowController.setValueFormat(_:)), keyEquivalent: "")
        item.representedObject = RedisValueFormat.json.id
        controller.setValueFormat(item)
        _ = controller.validateMenuItem(item)
        check("redis browser: Value ▸ Format sets the window’s format, remembered for new windows, and checks it",
              controller.workspace.valueFormat == .json && app.settings.redisValueFormat == .json && item.state == .on
                  && browser.details?.context?.format == .json)
        controller.setFormat(.unicode)

        // Decompression, with a copy of the connection set to GZIP.
        guard let original = app.library[connection.id] else { return }
        let saved = copy(of: original, named: " (GZIP)") { $0.compression = .gzip }
        try? await app.library.save(saved, secrets: ConnectionSecrets())
        let gzip = controller.workspace.connect(saved, using: isSample ? SampleRedis.connector : nil)
        _ = await waitFor(20) { gzip.session != nil }
        let gzipBrowser = controller.workspace.openBrowser(in: gzip, database: database)
        await waitForPage(gzipBrowser)
        if case .string(let model)? = await openValue(gzipBrowser, RedisKey(browserPrefix + "gzip")) {
            _ = await waitFor { model.formatted != nil }
            check("redis browser: with GZIP chosen for the connection, a compressed value shows decompressed, and can’t be edited",
                  model.formatted?.copyText == "<p>Wrinkles welcome</p>" && model.formatted?.decompressedFrom == .gzip
                      && model.whyNotEditable?.contains("decompressed") == true, model.formatted?.copyText ?? "nothing")
        } else {
            check("redis browser: a compressed string opens", false)
        }
        if isSample {
            let sampleBrowser = controller.workspace.openBrowser(in: gzip, database: 0)
            await waitForPage(sampleBrowser)
            if case .string(let model)? = await openValue(sampleBrowser, RedisKey("cache:page:home:gzip")) {
                _ = await waitFor { model.formatted != nil }
                check("redis browser: the sample’s compressed page reads as its HTML", model.formatted?.copyText.hasPrefix("<!doctype html>") == true,
                      String(model.formatted?.copyText.prefix(40) ?? ""))
            }
        }
        controller.workspace.disconnect(gzip.id)
        await app.library.delete([saved.id])
    }

    // MARK: New keys

    private static func checkBrowserNewKeys(_ browser: RedisBrowserModel, session: any RedisSession, database: Int) async {
        let capabilities = browser.connection.capabilities
        var types: [RedisKeyType] = [.string, .hash, .list, .set, .sortedSet, .stream]
        if capabilities.json { types.append(.json) }
        if capabilities.timeSeries { types.append(.timeSeries) }
        if capabilities.vectorSets { types.append(.vectorSet) }
        if browser.hasArrays { types.append(RedisTypeStyle.arrayType) }
        if capabilities.probabilistic { types += RedisNewKeyState.probabilisticTypes }
        RedisNewKeySheet.show(browser: browser, type: .string)
        if let state = RedisNewKeySheet.shownState {
            check("redis browser: New Key offers every type the server has, and only those", Set(state.types) == Set(types),
                  state.types.map(\.rawValue).joined(separator: ", "))
            state.closer.close()
            _ = await waitFor { browser.hostWindow?.attachedSheet == nil }
        }
        var made: [String] = []
        var failures: [String] = []
        for type in types {
            RedisNewKeySheet.show(browser: browser, type: type)
            guard let state = RedisNewKeySheet.shownState else {
                failures.append("\(type.rawValue): no sheet")
                continue
            }
            let name = browserPrefix + "new:" + type.rawValue
            state.name = name
            switch type {
            case .string:
                state.stringValue = "made here"
                state.ttlText = "600"
            case .hash:
                state.hashRows.rows[0].values = ["name", "Biscuit"] + (state.hashRows.columns.count > 2 ? ["600"] : [])
            case .list: state.listRows.rows[0].values = ["walk"]
            case .set: state.setRows.rows[0].values = ["nap"]
            case .sortedSet: state.sortedSetRows.rows[0].values = ["Biscuit", "42"]
            case .stream: state.streamRows.rows[0].values = ["event", "nap started"]
            case .json: state.jsonText = "{\"name\":\"Biscuit\",\"toys\":[\"rope\"]}"
            case .vectorSet: state.vectorRows.rows[0].values = ["Biscuit", "0.1, 0.2, 0.3", "{\"age\": 4}"]
            case .timeSeries:
                state.retentionText = "2"
                state.retentionUnit = .days
                state.duplicatePolicy = .last
                state.labelRows.rows[0].values = ["room", "kitchen"]
            case .bloomFilter:
                state.bloomErrorRate = "0.001"
                state.bloomCapacity = "500"
            case .cuckooFilter: state.cuckooCapacity = "2048"
            case .countMinSketch: state.sketchSizing = .errorRate
            case .topK:
                state.topKCount = "5"
                state.topKWidth = "50"
                state.topKDepth = "4"
                state.topKDecay = "0.95"
            case .tDigest: state.tDigestCompression = "200"
            default: state.arrayRows.rows[0].values = ["first"]
            }
            state.create()
            let finished = await waitFor(10) { state.isFinished || state.problem != nil }
            let typeName = await run(session, database, "TYPE", RedisArgument(name))?.string
            if finished, state.isFinished, typeName == type.rawValue {
                made.append(type.rawValue)
            } else {
                failures.append("\(type.rawValue): \(state.problem ?? typeName ?? "nothing")")
                state.closer.close()
            }
            _ = await waitFor { browser.hostWindow?.attachedSheet == nil }
        }
        check("redis browser: New Key makes a key of every type the server has", failures.isEmpty, "made \(made); " + failures.joined(separator: "; "))
        let ttl = await run(session, database, "TTL", RedisArgument(browserPrefix + "new:string"))?.int ?? 0
        check("redis browser: …with its time to live, and opens it", ttl > 0 && browser.details?.key.text.hasPrefix(browserPrefix + "new:") == true, "\(ttl)")
        if browser.connection.capabilities.hashFieldExpiration {
            let fieldTTL = await run(session, database, "HTTL", RedisArgument(browserPrefix + "new:hash"), "FIELDS", 1, "name")
            check("redis browser: …a hash’s fields with their own times to live", (fieldTTL?.elements?.first?.int ?? 0) > 0, "\(String(describing: fieldTTL))")
        }
        func newKey(_ type: RedisKeyType) -> RedisKey { RedisKey(browserPrefix + "new:" + type.rawValue) }
        if capabilities.timeSeries {
            let info = try? await RedisTimeSeries(session: session, database: database).info(of: newKey(.timeSeries))
            check("redis browser: …a time series with its retention, duplicate policy and labels",
                  info?.retentionMilliseconds == 2 * 86_400_000 && info?.duplicatePolicy == .last && info?.labels == [RedisTimeSeriesLabel(name: "room", value: "kitchen")],
                  "\(String(describing: info?.retentionMilliseconds)) \(String(describing: info?.duplicatePolicy)) \(info?.labels ?? [])")
        }
        if capabilities.probabilistic {
            let bloom = try? await RedisBloomFilters(session: session, database: database).info(of: newKey(.bloomFilter))
            let sketch = try? await RedisCountMinSketches(session: session, database: database).info(of: newKey(.countMinSketch))
            let topK = try? await RedisTopK(session: session, database: database).info(of: newKey(.topK))
            let digest = try? await RedisTDigests(session: session, database: database).info(of: newKey(.tDigest))
            check("redis browser: …and Bloom filters, count-min sketches, top-k lists and t-digests of the sizes given",
                  bloom?.capacity == 500 && (sketch?.width ?? 0) > 0 && topK?.k == 5 && topK?.width == 50 && topK?.depth == 4 && digest?.compression == 200,
                  "Bloom \(bloom?.capacity ?? -1), sketch \(sketch?.width ?? -1)×\(sketch?.depth ?? -1), top-k \(topK?.k ?? -1), t-digest \(digest?.compression ?? -1)")
            RedisNewKeySheet.show(browser: browser, type: .topK)
            if let state = RedisNewKeySheet.shownState {
                state.name = browserPrefix + "new:topk-half"
                state.topKWidth = "50"
                state.create()
                _ = await waitFor(10) { state.problem != nil || state.isFinished }
                check("redis browser: New Key asks for a top-k list’s width, depth and decay together", state.problem?.contains("together") == true && !state.isFinished,
                      state.problem ?? "no problem")
                state.closer.close()
                _ = await waitFor { browser.hostWindow?.attachedSheet == nil }
            }
        }
        RedisNewKeySheet.show(browser: browser, type: .string)
        if let state = RedisNewKeySheet.shownState {
            state.name = browserPrefix + "new:string"
            state.create()
            _ = await waitFor(10) { state.problem != nil || state.isFinished }
            check("redis browser: New Key refuses a name that’s taken", state.problem?.contains("already exists") == true, state.problem ?? "no problem")
            state.closer.close()
            _ = await waitFor { browser.hostWindow?.attachedSheet == nil }
        }
    }

    // MARK: Renaming, times to live, duplicating, deleting

    private static func checkBrowserKeyCommands(app: AppModel, _ browser: RedisBrowserModel, controller: RedisWindowController, session: any RedisSession,
                                                database: Int) async {
        let original = RedisKey(browserPrefix + "string")
        let renamed = RedisKey(browserPrefix + "renamed")
        let problem = await browser.rename(original, to: renamed.text)
        let moved = await waitFor { browser.keys.contains(renamed) && !browser.keys.contains(original) }
        let exists = await run(session, database, "EXISTS", RedisArgument(renamed.bytes))
        check("redis browser: a key is renamed, and its row follows", problem == nil && moved && exists?.int == 1, problem ?? "")
        let taken = await browser.rename(renamed, to: browserPrefix + "hash")
        check("redis browser: renaming to a name that’s taken is refused, saying so", taken?.contains("already exists") == true, taken ?? "no problem")
        let binaryRenamed = await browser.rename(binaryKey, to: browserPrefix + "\\xffrenamed")
        let binaryExists = await run(session, database, "EXISTS", RedisArgument(Data(browserPrefix.utf8) + Data([0xFF]) + Data("renamed".utf8)))
        check("redis browser: a binary name is renamed exactly, typed with \\xHH", binaryRenamed == nil && binaryExists?.int == 1, binaryRenamed ?? "")
        let ttlProblem = await browser.setTTL(renamed, seconds: 120)
        let ttl = await run(session, database, "TTL", RedisArgument(renamed.bytes))?.int ?? 0
        let removeProblem = await browser.removeTTL(renamed)
        let lasting = await run(session, database, "TTL", RedisArgument(renamed.bytes))?.int
        check("redis browser: a key’s time to live is set, then removed", ttlProblem == nil && ttl > 100 && removeProblem == nil && lasting == -1,
              "\(ttl) → \(String(describing: lasting))")
        let tooLong = await browser.setTTL(renamed, seconds: 2_147_483_648)
        check("redis browser: a time to live past 2,147,483,647 seconds is refused", tooLong != nil)
        let copy = RedisKey(browserPrefix + "renamed:copy")
        let copied = await browser.duplicate(renamed, to: copy.text)
        let copiedValue = await run(session, database, "GET", RedisArgument(copy.bytes))
        check("redis browser: Duplicate copies a key with its value", copied == nil && copiedValue?.string == "hello pug", copied ?? "")
        let expired = await browser.setTTL(copy, seconds: 0)
        let expiredExists = await waitForValue { await run(session, database, "EXISTS", RedisArgument(copy.bytes))?.int == 0 }
        check("redis browser: a time to live of 0 deletes the key, and it leaves the list", expired == nil && expiredExists && !browser.keys.contains(copy))
        // Deleting asks first, as Settings says.
        app.settings.confirmsDeletes = true
        browser.deleteKeys([renamed])
        let question = await answerAlert(on: browser.hostWindow)
        app.settings.confirmsDeletes = false
        let deleted = await waitFor { !browser.keys.contains(renamed) }
        let deletedExists = await run(session, database, "EXISTS", RedisArgument(renamed.bytes))
        check("redis browser: Delete Key… asks, then deletes the key", deleted && deletedExists?.int == 0 && question?.contains("Delete") == true,
              question ?? "no question")
    }

    // MARK: Menus

    private static func checkBrowserMenus(_ browser: RedisBrowserModel, controller: RedisWindowController) async {
        controller.workspace.selectedTabID = controller.workspace.tab(of: browser)?.id
        if case .hash(let model)? = await openValue(browser, RedisKey(browserPrefix + "hash")) {
            _ = await waitFor { !model.isLoading && !model.rows.isEmpty }
            model.selection = [model.rows[0].field]
        }
        _ = await waitFor { browser.details?.context?.valueCommands != nil }
        let add = NSMenuItem(title: "Add Element…", action: #selector(RedisWindowController.insertDocument(_:)), keyEquivalent: "")
        let enabled = controller.validateMenuItem(add)
        check("redis browser: Add Element… is named for the key’s type, and can run", enabled && add.title == "Add Field…", add.title)
        let tree = NSMenuItem(title: "Show Keys as Tree", action: #selector(RedisWindowController.showTree(_:)), keyEquivalent: "")
        _ = controller.validateMenuItem(tree)
        check("redis browser: View ▸ Show Keys as Tree is checked in the tree", tree.state == (browser.viewMode == .tree ? .on : .off))
        let commands: [Selector] = [#selector(RedisWindowController.newKey(_:)), #selector(RedisWindowController.renameKey(_:)),
                                    #selector(RedisWindowController.deleteKey(_:)), #selector(RedisWindowController.copyKeyName(_:)),
                                    #selector(RedisWindowController.refreshKey(_:)), #selector(RedisWindowController.deleteKeysMatching(_:)),
                                    #selector(RedisWindowController.editValue(_:)), #selector(RedisWindowController.copyValue(_:))]
        let disabled = commands.filter { !controller.canPerform($0) }
        check("redis browser: the Key and Value menus’ commands can run on the selected key", disabled.isEmpty, disabled.map { "\($0)" }.joined(separator: ", "))
        check("redis browser: Scan More can’t run once a small database is scanned to its end", !controller.canPerform(#selector(RedisWindowController.scanMore(_:))))
    }

    // MARK: Scan More, Scan to the End and Delete Keys Matching…

    private static func checkBrowserBulk(controller: RedisWindowController, connection: RedisOpenConnection, session: any RedisSession, database: Int) async {
        await clearScratch(session, database)
        let count = 12_000
        for batch in stride(from: 0, to: count, by: 1_000) {
            let commands = (batch..<min(batch + 1_000, count)).map { RedisCommand("SET", RedisArgument(browserPrefix + "bulk:\($0)"), "1") }
            _ = try? await session.pipeline(commands, database: database)
        }
        let browser = controller.workspace.openBrowser(in: connection, database: database)
        browser.setViewMode(.list)
        browser.refresh()
        await waitForPage(browser)
        check("redis browser: the list’s first page holds 500 keys of a big database, and says how much was scanned",
              browser.keyCount >= 500 && browser.keyCount < count && browser.canScanMore
                  && RedisBrowserFooterText.status(browser).hasSuffix("of \(count.formatted()) keys scanned"),
              "\(browser.keyCount); \(RedisBrowserFooterText.status(browser))")
        let before = browser.keyCount
        browser.scanMore()
        await waitForPage(browser)
        check("redis browser: Scan More adds the next page", browser.keyCount > before, "\(before) → \(browser.keyCount)")
        browser.scanToEnd()
        let ended = await waitFor(30) { !browser.isScanning }
        check("redis browser: Scan to the End scans every key, each once", ended && browser.keyCount == count && browser.scanState?.isFinished == true,
              "\(browser.keyCount)")
        browser.patternText = browserPrefix + "bulk:*"
        browser.applyPattern()
        await waitForPage(browser)
        RedisBulkDeleteSheet.show(browser: browser, filter: browser.filter)
        guard let state = RedisBulkDeleteSheet.shownState else {
            check("redis browser: Delete Keys Matching… opens", false)
            return
        }
        check("redis browser: Delete Keys Matching… starts from the key list’s filter, with an estimate from its scan",
              state.filter == browser.filter && state.estimate?.keys == count, "\(String(describing: state.estimate))")
        state.count()
        let counted = await waitFor(30) { state.phase == .ready && state.preview != nil }
        check("redis browser: …counts the keys without deleting them", counted && state.preview?.matched == count && state.preview?.isComplete == true,
              "\(String(describing: state.preview?.matched))")
        state.delete()
        let question = await answerAlert(on: browser.hostWindow)
        let done = await waitFor(30) { state.phase == .done }
        let left = await run(session, database, "DBSIZE")?.int
        check("redis browser: …asks, then deletes them all, and says so", done && state.summary?.deleted == count && left == 0
              && question?.contains("bulk:*") == true, "\(String(describing: state.summary?.deleted)) left \(String(describing: left)); \(question ?? "no question")")
        let emptied = await waitFor { browser.keyCount == 0 }
        check("redis browser: …and the deleted keys leave the list as they go", emptied, "\(browser.keyCount)")
        state.close()
        _ = await waitFor { browser.hostWindow?.attachedSheet == nil }
        controller.workspace.closeTabs { $0.browser === browser }
    }

    // MARK: Flush Database…

    private static func checkBrowserFlush(controller: RedisWindowController, connection: RedisOpenConnection, session: any RedisSession, database: Int) async {
        _ = try? await session.pipeline((0..<3).map { RedisCommand("SET", RedisArgument(browserPrefix + "flush:\($0)"), "1") }, database: database)
        await connection.refreshKeyspace()
        controller.workspace.treeSelection = .database(connection.id, database)
        check("redis browser: Flush Database… can run on the selected database", controller.canPerform(#selector(RedisWindowController.flushDatabase(_:))))
        let hasSearch = connection.capabilities.search
        controller.flushDatabase(nil)
        let question = await answerAlert(on: controller.window, button: hasSearch ? 1 : 0)
        if hasSearch {
            let left = await run(session, database, "DBSIZE")?.int
            check("redis browser: Flush Database… warns that flushing any database drops every search index on the server (checked, then cancelled)",
                  question?.contains("search index") == true && left == 3, question ?? "no question")
            await clearScratch(session, database)
        } else {
            let emptied = await waitForValue { await run(session, database, "DBSIZE")?.int == 0 }
            check("redis browser: Flush Database… asks, then empties the database", emptied && question?.contains("db\(database)") == true,
                  question ?? "no question")
        }
        controller.workspace.treeSelection = .connection(connection.id)
    }

    // MARK: Read-only and production connections

    private static func checkBrowserCarefulConnections(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection,
                                                       session: any RedisSession, database: Int, isSample: Bool) async {
        guard let original = app.library[connection.id] else { return }
        let readOnly = copy(of: original, named: " (Read-Only)") { $0.isReadOnly = true }
        try? await app.library.save(readOnly, secrets: ConnectionSecrets())
        let careful = controller.workspace.connect(readOnly, using: isSample ? SampleRedis.connector : nil)
        _ = await waitFor(20) { careful.session != nil }
        let browser = controller.workspace.openBrowser(in: careful, database: database)
        await waitForPage(browser)
        let hash = RedisKey(browserPrefix + "hash")
        let renamed = await browser.rename(hash, to: browserPrefix + "nope")
        check("redis browser: on a read-only connection nothing can be changed: New Key, renaming, deleting",
              !browser.canChange && !controller.canPerform(#selector(RedisWindowController.newKey(_:)))
                  && !controller.canPerform(#selector(RedisWindowController.deleteKeysMatching(_:))) && renamed?.contains("read-only") == true,
              renamed ?? "")
        if case .hash(let model)? = await openValue(browser, hash) {
            _ = await waitFor { !model.isLoading && !model.rows.isEmpty }
            let field = model.rows.first?.value ?? Data()
            check("redis browser: …nor its values, the reason in the controls’ tooltips",
                  !model.canPerform(.addElement) && RedisValueEditing.whyNotEditable(field, role: .hashValue, context: model.context)?.contains("read-only") == true)
        }
        var refused = false
        if let readOnlySession = careful.session {
            do {
                _ = try await RedisKeyOperations(session: readOnlySession, database: database).delete([hash])
            } catch DatabaseError.readOnly {
                refused = true
            } catch {}
        }
        check("redis browser: …and the client refuses writes anyway", refused)
        controller.workspace.disconnect(careful.id)

        let production = copy(of: original, named: " (Production)") { $0.environment = .production }
        try? await app.library.save(production, secrets: ConnectionSecrets())
        let live = controller.workspace.connect(production, using: isSample ? SampleRedis.connector : nil)
        _ = await waitFor(20) { live.session != nil }
        let productionBrowser = controller.workspace.openBrowser(in: live, database: database)
        await waitForPage(productionBrowser)
        productionBrowser.setViewMode(.list)
        productionBrowser.keysCameIntoView(productionBrowser.keys)
        _ = await waitFor { productionBrowser.infos[hash] != nil }
        check("redis browser: a production connection never measures memory: no Memory column",
              productionBrowser.listController.table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("memory"))?.isHidden == true
                  && productionBrowser.infos[hash]?.memoryUsage == .notRequested)
        _ = await run(session, database, "SET", RedisArgument(browserPrefix + "production:1"), "1")
        RedisBulkDeleteSheet.show(browser: productionBrowser, filter: RedisKeyFilter(pattern: RedisPattern(text: browserPrefix + "production:*")))
        if let state = RedisBulkDeleteSheet.shownState {
            state.delete()
            let typed = await answerTypedAlert(on: productionBrowser.hostWindow, typing: production.displayName)
            _ = await waitFor(10) { state.phase == .done }
            let left = await run(session, database, "EXISTS", RedisArgument(browserPrefix + "production:1"))
            check("redis browser: on a production connection a bulk delete is confirmed by typing the connection’s name", typed && left?.int == 0,
                  "\(String(describing: left))")
            state.close()
            _ = await waitFor { productionBrowser.hostWindow?.attachedSheet == nil }
        }
        controller.workspace.disconnect(live.id)
        await app.library.delete([readOnly.id, production.id])
    }

    // MARK: The sample's own data

    private static func checkBrowserSampleData(controller: RedisWindowController, connection: RedisOpenConnection, session: any RedisSession) async {
        let browser = controller.workspace.openBrowser(in: connection, database: 0)
        await waitForPage(browser)
        // Other areas' checks run first on the same sample, and their cleanup can still be finishing: the list and a
        // fresh count are compared until they agree, scanning again in between.
        var total = -1
        for attempt in 1...5 {
            await connection.refreshKeyspace()
            total = connection.keys(in: 0) ?? -1
            if browser.keyCount == total || attempt == 5 { break }
            browser.refresh()
            await waitForPage(browser)
        }
        check("redis browser: the sample’s db0 is listed whole: \(total) keys", browser.keyCount == total, "\(browser.keyCount)")
        let users = RedisKeyTree.FolderID(segments: [Data("user".utf8)])
        _ = await waitFor { browser.treeSnapshot.tree.folder(users) != nil }
        check("redis browser: the sample’s user folder holds its 40 customers", browser.treeSnapshot.tree.folder(users)?.keyCount == 40,
              "\(String(describing: browser.treeSnapshot.tree.folder(users)?.keyCount))")
        // user:1003's reset token expires; editing it keeps that (and the value is put back).
        if case .hash(let model)? = await openValue(browser, RedisKey("user:1003")) {
            _ = await waitFor { !model.isLoading && !model.rows.isEmpty }
            let token = model.rows.first { $0.fieldText == "reset_token" }
            if let token, case .expires? = token.ttl {
                let problem = await model.save("edited", of: token.field)
                let ttl = await run(session, 0, "HPTTL", "user:1003", "FIELDS", 1, "reset_token")
                let restored = await model.save(String(decoding: token.value, as: UTF8.self), of: token.field)
                check("redis browser: user:1003’s expiring reset token is edited and keeps its time to live", problem == nil && restored == nil
                      && (ttl?.elements?.first?.int ?? -1) > 0, problem ?? "\(String(describing: ttl))")
            } else {
                check("redis browser: user:1003 has a field with a time to live", false, "\(model.rows.map { "\($0.fieldText) \(String(describing: $0.ttl))" })")
            }
        }
        if case .sortedSet(let model)? = await openValue(browser, RedisKey("leaderboard:treats")) {
            _ = await waitFor { !model.isLoading && !model.rows.isEmpty }
            let scores = model.rows.map(\.score)
            check("redis browser: leaderboard:treats lists its 36 members by score", model.length == 36 && scores == scores.sorted(), "\(model.length)")
        }
        if case .list(let model)? = await openValue(browser, RedisKey("pug:facts")) {
            _ = await waitFor { !model.isLoading && !model.rows.isEmpty }
            check("redis browser: pug:facts lists its 5 elements by index", model.length == 5 && model.rows.first?.index == 0, "\(model.length)")
        }
        if case .set(let model)? = await openValue(browser, RedisKey("visitors:today")) {
            _ = await waitFor { !model.isLoading && !model.rows.isEmpty }
            check("redis browser: visitors:today lists its members", model.length > 100 && model.rows.count == model.length, "\(model.rows.count) of \(model.length)")
        }
        if case .string(let model)? = await openValue(browser, RedisKey("cache:pet:biscuit:msgpack")) {
            // Chosen at once, usually while the value is still being read: it comes in the format chosen, not as an
            // empty value that can't be read.
            controller.setFormat(.messagePack)
            _ = await waitFor(20) { !model.isLoading && model.formatted?.format == .messagePack }
            if case .tree(let node)? = model.formatted?.content {
                check("redis browser: the sample’s MessagePack profile reads as a tree", node["breed"]?.stringValue == "Pug", node.oneLineText)
            } else {
                check("redis browser: the sample’s MessagePack profile reads as a tree", false, "\(String(describing: model.formatted?.format)): \(String(describing: model.formatted?.content))")
            }
            controller.setFormat(.unicode)
        }
        let binary = RedisKey(Data([0x62, 0x69, 0x6E, 0x3A, 0xFF, 0xFE, 0x00, 0x01]))
        check("redis browser: the sample’s key whose name isn’t UTF-8 is listed", browser.keys.contains(binary))
        controller.workspace.closeTabs { $0.browser === browser }
    }

    // MARK: A hundred thousand keys

    /// Scan to the End of 100,000 keys in tree view, with the main thread watched: the tree is built off it, so the
    /// window never stops for long.
    private static func checkBrowserSmoothness(controller: RedisWindowController, connection: RedisOpenConnection, session: any RedisSession,
                                               database: Int) async {
        let count = 100_000
        for batch in stride(from: 0, to: count, by: 2_000) {
            let commands = (batch..<min(batch + 2_000, count)).map { RedisCommand("SET", RedisArgument("selftest:big:\($0 % 100):\($0)"), "1") }
            _ = try? await session.pipeline(commands, database: database)
        }
        let browser = controller.workspace.openBrowser(in: connection, database: database)
        browser.setViewMode(.tree)
        await waitForPage(browser)
        let heartbeat = Heartbeat()
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated { heartbeat.beat() }
        }
        RunLoop.main.add(timer, forMode: .common)
        browser.longestMainThreadStep = 0
        browser.scanToEnd()
        let scanned = await waitFor(60) { !browser.isScanning }
        let built = await waitFor(30) { browser.treeSnapshot.tree.keyCount == count }
        try? await Task.sleep(for: .milliseconds(300))
        timer.invalidate()
        let longest = heartbeat.longest
        let step = browser.longestMainThreadStep
        check("redis browser: 100,000 keys scanned to the end make a tree off the main thread (its longest step there \(Int(step * 1000)) ms; "
              + "the window’s longest pause \(Int(longest * 1000)) ms)",
              scanned && built && browser.keyCount == count && step < 1, "\(browser.keyCount) keys, tree \(browser.treeSnapshot.tree.keyCount)")
        controller.workspace.closeTabs { $0.browser === browser }
        _ = await run(session, database, "FLUSHDB")
    }

    // MARK: Search by values

    private static func checkBrowserSearch(controller: RedisWindowController, connection: RedisOpenConnection, session: any RedisSession) async {
        let index = browserPrefix + "idx"
        _ = await run(session, 0, "FT.DROPINDEX", RedisArgument(index))
        let dogs = ["Biscuit", "Waffles", "Noodle"]
        for (number, name) in dogs.enumerated() {
            _ = await run(session, 0, "HSET", RedisArgument(browserPrefix + "dog:\(number)"), "name", RedisArgument(name))
        }
        _ = await run(session, 0, "FT.CREATE", RedisArgument(index), "ON", "HASH", "PREFIX", 1, RedisArgument(browserPrefix + "dog:"), "SCHEMA", "name", "TEXT")
        _ = await waitForValue {
            (await run(session, 0, "FT.SEARCH", RedisArgument(index), "*", "NOCONTENT")?.elements?.first?.int ?? 0) == 3
        }
        let browser = controller.workspace.openBrowser(in: connection, database: 0)
        await waitForPage(browser)
        browser.setSearchMode(.values)
        let listed = await waitFor(10) { browser.indexes?.contains(index) == true }
        browser.queryText = ""
        browser.chooseIndex(index)
        await waitForPage(browser)
        check("redis browser: search by values lists the server’s indexes, and an index’s keys fill the list",
              listed && browser.keyCount == 3, "\(browser.keyCount); \(browser.indexError ?? "")")
        browser.queryText = "@name:Biscuit"
        browser.applyQuery()
        await waitForPage(browser)
        check("redis browser: a query finds the keys whose values match", browser.keys == [RedisKey(browserPrefix + "dog:0")]
              && RedisBrowserFooterText.status(browser) == "1 of 1 matching keys", "\(browser.keys); \(RedisBrowserFooterText.status(browser))")
        check("redis browser: …and the transfers start from the keys found", browser.transferFilter?.keys == browser.keys)
        browser.setSearchMode(.keyName)
        let elsewhere = controller.workspace.openBrowser(in: connection, database: 5)
        check("redis browser: outside db0, search by values says indexes read only database 0", elsewhere.searchUnavailableReason?.contains("database 0") == true)
        controller.workspace.closeTabs { $0.browser === browser || $0.browser === elsewhere }
        _ = await run(session, 0, "FT.DROPINDEX", RedisArgument(index))
        for number in dogs.indices { _ = await run(session, 0, "UNLINK", RedisArgument(browserPrefix + "dog:\(number)")) }
    }

    // MARK: Helpers

    /// The keys the checks start with, each with its type, in the scratch database.
    private static var browserKeys: [RedisKey] {
        ["hash", "list", "set", "zset", "string", "string:ttl", "json-text", "msgpack", "vector", "gzip", "timestamp", "lonely", "folder:a:1", "folder:a:2",
         "folder:b:1"].map { RedisKey(browserPrefix + $0) } + [binaryKey]
    }

    private static var binaryKey: RedisKey { RedisKey(Data(browserPrefix.utf8) + Data([0xFF, 0xFE, 0x00])) }

    private static func seedBrowserKeys(_ session: any RedisSession, database: Int, fieldTTL: Bool) async -> Bool {
        func key(_ name: String) -> RedisArgument { RedisArgument(browserPrefix + name) }
        var vector = Data()
        for value: Float in [0.5, -1, 2, 0.25] {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { vector.append(contentsOf: $0) }
        }
        let gzip = RedisTextEscaping.data(fromHex: "1f8b08000000000002ffb329b00b2fcacccbce492d56284fcd49cecf4db5d12fb00300ed3e2e0817000000") ?? Data()
        var commands: [RedisCommand] = [
            RedisCommand("HSET", key("hash"), "name", "Biscuit", "city", "Portland", "treats", "12"),
            RedisCommand("RPUSH", key("list"), "a", "b", "c", "d"),
            RedisCommand("SADD", key("set"), "red", "green", "blue"),
            RedisCommand("ZADD", key("zset"), "1.5", "Basil", "2", "Luna", "0.1", "Mochi"),
            RedisCommand("SET", key("string"), "hello pug"),
            RedisCommand("SET", key("string:ttl"), "expires", "EX", 600),
            RedisCommand("SET", key("json-text"), #"{"name":"Biscuit","age":4}"#),
            RedisCommand("SET", key("msgpack"), RedisArgument(Data([0x81, 0xA4]) + Data("name".utf8) + Data([0xA7]) + Data("Biscuit".utf8))),
            RedisCommand("SET", key("vector"), RedisArgument(vector)),
            RedisCommand("SET", key("gzip"), RedisArgument(gzip)),
            RedisCommand("SET", key("timestamp"), "1764345909"),
            RedisCommand("SADD", key("lonely"), "only"),
            RedisCommand("SET", key("folder:a:1"), "1"),
            RedisCommand("SET", key("folder:a:2"), "2"),
            RedisCommand("SET", key("folder:b:1"), "3"),
            RedisCommand(arguments: [Data("SET".utf8), binaryKey.bytes, Data("binary name".utf8)]),
        ]
        if fieldTTL { commands.append(RedisCommand("HEXPIRE", key("hash"), 600, "FIELDS", 1, "treats")) }
        guard let replies = try? await session.pipeline(commands, database: database) else { return false }
        return replies.allSatisfy { $0.error == nil }
    }

    /// Takes every key out of a scratch database, key by key (flushing would drop the server's search indexes).
    private static func clearScratch(_ session: any RedisSession, _ database: Int) async {
        var cursor = "0"
        repeat {
            guard let reply = try? await session.send(RedisCommand("SCAN", RedisArgument(cursor), "COUNT", 1000), database: database),
                  let parts = reply.elements, parts.count == 2 else { return }
            cursor = parts[0].string ?? "0"
            let keys = (parts[1].elements ?? []).compactMap(\.data)
            if !keys.isEmpty { _ = try? await session.pipeline(keys.map { RedisCommand(arguments: [Data("UNLINK".utf8), $0]) }, database: database) }
        } while cursor != "0"
    }

    @discardableResult
    private static func run(_ session: any RedisSession, _ database: Int, _ name: String, _ arguments: RedisArgument...) async -> RedisValue? {
        try? await session.send(RedisCommand(name, arguments: arguments), database: database)
    }

    /// Waits until a page of keys (or a search) has come.
    private static func waitForPage(_ browser: RedisBrowserModel) async {
        _ = await waitFor(1) { browser.isScanning }
        _ = await waitFor(20) { !browser.isScanning && (browser.scanState != nil || browser.searchPage != nil || browser.scanError != nil) }
    }

    /// Opens a key's details and waits for its value's editor.
    private static func openValue(_ browser: RedisBrowserModel, _ key: RedisKey) async -> RedisKeyDetailsModel.CoreValue? {
        browser.open(key)
        _ = await waitFor(10) { browser.details?.key == key && (browser.details?.value != nil || browser.details?.problem != nil) }
        return browser.details?.key == key ? browser.details?.value : nil
    }

    /// Waits until something asked of the server holds.
    private static func waitForValue(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while await !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    /// The alert in front of a window (over any sheet), when one comes.
    private static func frontAlert(of window: NSWindow?) async -> NSWindow? {
        guard let window else { return nil }
        var found: NSWindow?
        _ = await waitFor(5) {
            var front = window
            while let sheet = front.attachedSheet { front = sheet }
            if front !== window, front is NSPanel { found = front }
            return found != nil
        }
        return found
    }

    /// Answers the alert in front of a window with a button (0 is the first), and returns its words.
    @discardableResult
    private static func answerAlert(on window: NSWindow?, button: Int = 0) async -> String? {
        guard let alert = await frontAlert(of: window), let parent = alert.sheetParent else { return nil }
        let words = texts(in: alert.contentView).joined(separator: "\n")
        parent.endSheet(alert, returnCode: NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + button))
        return words
    }

    /// Answers a confirmation by typing: types the name in its field, then clicks its first button.
    private static func answerTypedAlert(on window: NSWindow?, typing name: String) async -> Bool {
        guard let alert = await frontAlert(of: window), let parent = alert.sheetParent,
              let field = fields(in: alert.contentView).first(where: { $0.isEditable }) else { return false }
        field.stringValue = name
        parent.endSheet(alert, returnCode: .alertFirstButtonReturn)
        return true
    }

    private static func texts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
        return own + view.subviews.flatMap { texts(in: $0) }
    }

    private static func fields(in view: NSView?) -> [NSTextField] {
        guard let view else { return [] }
        return ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap { fields(in: $0) }
    }

    /// A copy of a saved connection under another name, with its settings changed, for checks that need it otherwise.
    private static func copy(of saved: SavedConnection, named suffix: String, _ change: (inout RedisProfile) -> Void) -> SavedConnection {
        var copy = saved.duplicate(id: ConnectionProfile.ID(UUID()))
        if var profile = copy.redis {
            profile.name = saved.name + suffix
            change(&profile)
            copy.redis = profile
        }
        return copy
    }

    private static func menuTitles(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
    }
}
/// The main thread's beat while the self-test watches it: the longest gap between two timer ticks.
@MainActor
private final class Heartbeat {
    private var last = Date()
    private(set) var longest: TimeInterval = 0

    func beat() {
        let now = Date()
        longest = max(longest, now.timeIntervalSince(last))
        last = now
    }
}
#endif
