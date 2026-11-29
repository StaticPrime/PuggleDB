#if DEBUG
import AppKit
import PuggleDBKit

extension DebugLaunchOptions {
    /// The Browser area's own launch options, applied after `-DBConnect` has opened a Redis connection and the shared
    /// options (`-DBRedisTab`, `-DBRedisDrawer`, `-DBRedisInspector`) have run. Any of them opens the database's Browser
    /// (`-DBRedisTab browser` need not be given):
    /// - `-DBRedisKeyView list|tree`: the key list's view;
    /// - `-DBRedisPattern 'user:*'` and `-DBRedisType hash` (as TYPE names it): the filter;
    /// - `-DBRedisSearchIndex idx:dogs` (with `-DBRedisQuery '@name:Biscuit'`): search by values with that index;
    /// - `-DBRedisFolder user`: that folder of the tree opened (`user/sessions` for one inside it);
    /// - `-DBRedisScanToEnd YES`: Scan to the End first;
    /// - `-DBRedisKey 'user:1003'`: that key selected, its details open (`\xHH` for a byte; a pattern, `session:*`, filters
    ///   on it and opens the first key it matches);
    /// - `-DBRedisValueFormat json` (a format's id, as `RedisValueFormat` names it): the window's format;
    /// - `-DBRedisEditValue YES`: the string's value (or the selected element's) being edited;
    /// - `-DBRedisListHidden YES`: the key list hidden, for a wide value;
    /// - `-DBRedisNewKey hash` (any type New Key offers, as TYPE or people name it: `json`, `"sorted set"`, `top-k`): the
    ///   New Key sheet on that type, filled in (a count-min sketch sized by `-DBRedisNewKeySizing errorRate`, if asked);
    /// - `-DBRedisBulkDelete 'session:*'`: the Delete Keys Matching sheet for that pattern (`count` in
    ///   `-DBRedisBulkDeleteStep` counts the keys first);
    /// - `-DBRedisBigTree 100000`: that many keys written to db8 of the sample (`selftest:big:<group>:<n>`), scanned to
    ///   the end as a tree, printing the main thread's longest pause (to check the tree stays smooth).
    static func applyRedisBrowserOptions(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        let names = ["DBRedisKeyView", "DBRedisPattern", "DBRedisType", "DBRedisSearchIndex", "DBRedisFolder", "DBRedisScanToEnd", "DBRedisKey",
                     "DBRedisValueFormat", "DBRedisEditValue", "DBRedisListHidden", "DBRedisNewKey", "DBRedisBulkDelete", "DBRedisBigTree"]
        guard names.contains(where: { defaults.object(forKey: $0) != nil }), let session = connection.session else { return }
        let workspace = controller.workspace
        if defaults.integer(forKey: "DBRedisBigTree") > 0 {
            await bigTree(defaults.integer(forKey: "DBRedisBigTree"), in: controller, connection: connection, session: session)
            return
        }
        let browser = workspace.openBrowser(in: connection, database: database)
        if let format = defaults.string(forKey: "DBRedisValueFormat").flatMap(RedisValueFormat.init(rawValue:)) { controller.setFormat(format) }
        if let view = defaults.string(forKey: "DBRedisKeyView").flatMap(RedisBrowserViewMode.init(rawValue:)) { browser.setViewMode(view) }
        await waitForKeys(browser)
        if let index = rawArgument("DBRedisSearchIndex") {
            browser.setSearchMode(.values)
            for _ in 0..<100 where browser.indexes == nil { try? await Task.sleep(for: .milliseconds(40)) }
            browser.queryText = rawArgument("DBRedisQuery") ?? ""
            browser.chooseIndex(index)
            await waitForKeys(browser)
        } else if rawArgument("DBRedisPattern") != nil || defaults.string(forKey: "DBRedisType") != nil {
            let pattern = rawArgument("DBRedisPattern").map { RedisPattern(text: $0) } ?? .all
            browser.setFilter(RedisKeyFilter(pattern: pattern, type: defaults.string(forKey: "DBRedisType").map { RedisKeyType(rawValue: $0) }))
            await waitForKeys(browser)
        }
        if defaults.bool(forKey: "DBRedisScanToEnd") {
            browser.scanToEnd()
            for _ in 0..<500 where browser.isScanning { try? await Task.sleep(for: .milliseconds(40)) }
        }
        if let folder = rawArgument("DBRedisFolder") {
            var segments: [Data] = []
            for part in folder.split(separator: "/") {
                segments.append(Data(part.utf8))
                browser.setFolder(RedisKeyTree.FolderID(segments: segments), expanded: true)
            }
            browser.listController.treeChanged()
        }
        if let name = rawArgument("DBRedisKey"), var key = RedisKey(typed: name) {
            // A pattern opens the first key it matches.
            if RedisPattern(text: name).isGlob {
                browser.setFilter(RedisKeyFilter(pattern: RedisPattern(text: name)))
                await waitForKeys(browser)
                key = browser.keys.min(by: RedisKeyOrder.precedes) ?? key
            }
            browser.open(key)
            for _ in 0..<100 where browser.details?.context == nil { try? await Task.sleep(for: .milliseconds(40)) }
            try? await Task.sleep(for: .milliseconds(300))
            if defaults.bool(forKey: "DBRedisEditValue") { startEditing(browser) }
        }
        if defaults.bool(forKey: "DBRedisListHidden") { browser.isListCollapsed = true }
        if let typeName = defaults.string(forKey: "DBRedisNewKey") {
            // A type as TYPE names it, or as people do ("json", "sorted set", "top-k").
            RedisNewKeySheet.show(browser: browser, type: RedisTypeStyle.type(named: typeName) ?? .hash)
            fillNewKey()
        }
        if let pattern = rawArgument("DBRedisBulkDelete") {
            RedisBulkDeleteSheet.show(browser: browser, filter: RedisKeyFilter(pattern: RedisPattern(text: pattern)))
            if defaults.string(forKey: "DBRedisBulkDeleteStep") == "count" { RedisBulkDeleteSheet.shownState?.count() }
        }
    }

    /// `-DBRedisBigTree`: many keys in db8, scanned to the end as a tree while the main thread's pauses are measured.
    private static func bigTree(_ count: Int, in controller: RedisWindowController, connection: RedisOpenConnection, session: any RedisSession) async {
        let database = 8
        var started = Date()
        for batch in stride(from: 0, to: count, by: 2_000) {
            let commands = (batch..<min(batch + 2_000, count)).map { RedisCommand("SET", RedisArgument("selftest:big:\($0 % 100):\($0)"), "1") }
            _ = try? await session.pipeline(commands, database: database)
        }
        print("DBRedisBigTree: wrote \(count) keys in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        let browser = controller.workspace.openBrowser(in: connection, database: database)
        browser.setViewMode(.tree)
        await waitForKeys(browser)
        var last = Date()
        var longest: TimeInterval = 0
        var pauses: [Int] = []
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                let gap = now.timeIntervalSince(last)
                if gap > 0.1 { pauses.append(Int(gap * 1000)) }
                longest = max(longest, gap)
                last = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        started = Date()
        browser.scanToEnd()
        for _ in 0..<1_500 where browser.isScanning { try? await Task.sleep(for: .milliseconds(40)) }
        let scanned = Date().timeIntervalSince(started)
        for _ in 0..<500 where browser.treeSnapshot.tree.keyCount < count { try? await Task.sleep(for: .milliseconds(40)) }
        try? await Task.sleep(for: .milliseconds(300))
        timer.invalidate()
        print("DBRedisBigTree: scanned \(browser.keyCount) keys in \(Int(scanned * 1000)) ms, tree \(browser.treeSnapshot.tree.keyCount); "
              + "longest pause \(Int(longest * 1000)) ms; pauses over 100 ms: \(pauses)")
        fflush(stdout)
    }

    /// Waits for a scan (or a search) to finish its page.
    private static func waitForKeys(_ browser: RedisBrowserModel) async {
        for _ in 0..<150 {
            if !browser.isScanning, browser.scanState != nil || browser.searchPage != nil || browser.scanError != nil { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    /// Starts editing what's on screen: a string's value, or the first element of a collection.
    private static func startEditing(_ browser: RedisBrowserModel) {
        switch browser.details?.value {
        case .string(let model)?:
            model.beginEditing()
        case .hash(let model)?:
            if let row = model.rows.first {
                model.selection = [row.field]
                model.editText = model.context.formatted(row.value, role: .hashValue).editText ?? ""
                model.editing = .value(row.field)
            }
        case .list(let model)?:
            if let row = model.rows.first {
                model.selection = [row.index]
                model.editText = row.text
                model.editing = row.index
            }
        case .sortedSet(let model)?:
            if let row = model.rows.first {
                model.selection = [row.member]
                model.beginEditing(row.member)
            }
        default:
            break
        }
    }

    /// Fills the New Key sheet in, for its screenshot.
    private static func fillNewKey() {
        guard let state = RedisNewKeySheet.shownState else { return }
        state.name = "pug:biscuit"
        state.ttlText = "3600"
        state.stringValue = "{\"name\":\"Biscuit\",\"breed\":\"Pug\"}"
        state.hashRows.rows[0].values = ["name", "Biscuit"] + (state.hashRows.columns.count > 2 ? [""] : [])
        state.hashRows.addRow()
        state.hashRows.rows[1].values = ["snores", "loudly"] + (state.hashRows.columns.count > 2 ? ["600"] : [])
        state.listRows.rows[0].values = ["walk"]
        state.sortedSetRows.rows[0].values = ["Biscuit", "42"]
        state.streamRows.rows[0].values = ["event", "nap started"]
        state.jsonText = "{\n    \"name\": \"Biscuit\",\n    \"toys\": [\"squeaky taco\", \"rope\"]\n}"
        state.retentionText = "30"
        state.duplicatePolicy = .last
        state.labelRows.rows[0].values = ["room", "kitchen"]
        state.labelRows.addRow()
        state.labelRows.rows[1].values = ["dog", "biscuit"]
        if let sizing = defaults.string(forKey: "DBRedisNewKeySizing").flatMap(RedisNewKeyState.SketchSizing.init(rawValue:)) { state.sketchSizing = sizing }
    }
}
#endif
