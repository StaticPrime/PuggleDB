#if DEBUG
import AppKit
import PuggleDBKit

extension DebugLaunchOptions {
    /// The Workbench area's own launch options, applied after `-DBConnect` has opened a Redis connection and the shared
    /// options (`-DBRedisTab`, `-DBRedisDrawer`, `-DBRedisInspector`) have run:
    /// - `-DBWorkbenchScript "<commands>"`: the commands in the selected Workbench's editor (one is opened when none is
    ///   selected); `\n` in the text starts a new line. `-DBWorkbenchSelect <start>,<length>` selects some of them.
    /// - `-DBWorkbenchRun cursor|all`: runs them, as Run and Run All do.
    /// - `-DBWorkbenchCards demo`: result cards for every view, from recorded replies (a hash, a time series, the client
    ///   list, a search, a plan, a profile, an index, a JSON document, places and an error), so screenshots need no server
    ///   with search or time series. `-DBWorkbenchCardsClosed YES` leaves them closed.
    /// - `-DBWorkbenchFullScreen <n>`: the nth card (from 1) full screen.
    /// - `-DBWorkbenchCompletions YES`: the editor's completions at the end of its text.
    /// - `-DBWorkbenchQueryCode YES`: the Query Code sheet.
    /// - `-DBCLILines "<line>;<line>"`: lines typed in the CLI, one after another.
    /// - `-DBHelperCommand <name>` or `-DBHelperSearch <text>`: the Command Helper on a command, or searching.
    /// - `-DBTutorial <id>` and `-DBTutorialPage <n>` (from 1): a tutorial open in the inspector.
    static func applyRedisWorkbenchOptions(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        let workspace = controller.workspace
        if connection.session != nil { await RedisCommandKnowledge.shared.loadCatalog(for: connection) }
        if let tutorial = defaults.string(forKey: "DBTutorial") {
            workspace.inspector.show(.tutorials)
            workspace.inspector.tutorials.open(tutorial)
            workspace.inspector.tutorials.pageIndex = max((Int(defaults.string(forKey: "DBTutorialPage") ?? "") ?? 1) - 1, 0)
        }
        if let command = defaults.string(forKey: "DBHelperCommand") {
            workspace.drawer.show(.commandHelper)
            workspace.drawer.commandHelper.shownCommand = command.uppercased()
        }
        if let search = defaults.string(forKey: "DBHelperSearch") {
            workspace.drawer.show(.commandHelper)
            workspace.drawer.commandHelper.searchText = search
        }
        if let lines = rawArgument("DBCLILines") {
            workspace.drawer.show(.cli)
            let session = workspace.drawer.cli.session(for: connection, database: database)
            for line in lines.components(separatedBy: ";") {
                session.submit(line, over: controller.window)
                for _ in 0..<100 where session.isRunning { try? await Task.sleep(for: .milliseconds(30)) }
            }
        }
        let wantsWorkbench = rawArgument("DBWorkbenchScript") != nil || defaults.string(forKey: "DBWorkbenchCards") != nil
            || defaults.bool(forKey: "DBWorkbenchQueryCode") || defaults.bool(forKey: "DBWorkbenchCompletions")
        guard wantsWorkbench else { return }
        let workbench = workspace.selectedTab?.workbench ?? workspace.openWorkbench(in: connection, database: database)
        if let script = rawArgument("DBWorkbenchScript") {
            workbench.script = script.replacingOccurrences(of: "\\n", with: "\n")
            let end = (workbench.script as NSString).length
            workbench.editorSelection = NSRange(location: end, length: 0)
            if let selection = defaults.string(forKey: "DBWorkbenchSelect")?.split(separator: ",").compactMap({ Int($0) }), selection.count == 2 {
                workbench.editorSelection = NSRange(location: selection[0], length: selection[1])
            }
            try? await Task.sleep(for: .milliseconds(300))
            if let editor = workbench.editor, NSMaxRange(workbench.editorSelection) <= (editor.string as NSString).length {
                editor.setSelectedRange(workbench.editorSelection)
            }
        }
        if defaults.string(forKey: "DBWorkbenchCards") == "demo" {
            for _ in 0..<100 where workbench.isLoadingHistory { try? await Task.sleep(for: .milliseconds(20)) }
            let closed = defaults.bool(forKey: "DBWorkbenchCardsClosed")
            workbench.cards = RedisWorkbenchSamples.results().map { result in
                RedisWorkbenchCard(content: .result(result), replyMode: .escaped, isExpanded: !closed)
            } + workbench.cards
        }
        switch defaults.string(forKey: "DBWorkbenchRun") {
        case "cursor": _ = await workbench.run(all: false)?.value
        case "all": _ = await workbench.run(all: true)?.value
        default: break
        }
        if let index = Int(defaults.string(forKey: "DBWorkbenchFullScreen") ?? ""), workbench.cards.indices.contains(index - 1) {
            RedisWorkbenchCardSheet.show(workbench.cards[index - 1], model: workbench)
        }
        if defaults.bool(forKey: "DBWorkbenchQueryCode") {
            RedisQueryCodeSheet.show(for: workbench, settings: controller.app.settings, over: controller.window)
        }
        if defaults.bool(forKey: "DBWorkbenchCompletions"), let editor = workbench.editor {
            controller.window?.makeFirstResponder(editor)
            try? await Task.sleep(for: .milliseconds(200))
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            editor.coordinator?.showCompletions(explicit: true)
            editor.coordinator?.updateAssists(typed: nil)
        }
    }
}

/// Results recorded from a real `redis:8`, for screenshots and the self-test: one for each kind of view.
enum RedisWorkbenchSamples {
    static let executedAt = Date(timeIntervalSince1970: 1_795_780_800)

    static func result(_ id: Int, _ text: String, _ reply: RedisValue, database: Int = 0, roundTrip: Duration = .microseconds(420)) -> RedisWorkbenchResult {
        let arguments = (try? RedisCommandLine.split(text)) ?? []
        return RedisWorkbenchResult(id: id, commandID: id, text: text, arguments: arguments, outcome: .reply(reply), executedAt: executedAt.addingTimeInterval(Double(id)),
                                    roundTrip: roundTrip, node: RedisNode(host: "127.0.0.1", port: 6379), database: database)
    }

    /// `TS.RANGE` over a morning of temperatures.
    static var timeSeries: RedisWorkbenchResult {
        let values = ["20.5", "21", "21.8", "22.6", "23.1", "22.4", "21.9", "21.2"]
        let samples = values.enumerated().map { index, value in RedisValue.array([.integer(1_767_250_800_000 + Int64(index) * 300_000), .bulk(value)]) }
        return result(1, "TS.RANGE tutorial:bed:temperature - +", .array(samples))
    }

    /// `CLIENT LIST` with three connections.
    static var clientList: RedisWorkbenchResult {
        let lines = [
            "id=3 addr=127.0.0.1:52144 laddr=127.0.0.1:6379 fd=8 name=puggledb age=184 idle=2 flags=N db=0 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=1024 rbp=5 obl=0 oll=0 omem=0 tot-mem=1928 events=r cmd=info user=default redir=-1 resp=3 lib-name=PuggleDB lib-ver=1.0",
            "id=7 addr=127.0.0.1:52160 laddr=127.0.0.1:6379 fd=10 name=puggledb-workbench age=12 idle=0 flags=N db=0 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=26 qbuf-free=20448 argv-mem=10 multi-mem=0 rbs=1024 rbp=0 obl=0 oll=0 omem=0 tot-mem=22426 events=r cmd=client|list user=default redir=-1 resp=2 lib-name= lib-ver=",
            "id=9 addr=10.0.0.12:41522 laddr=127.0.0.1:6379 fd=12 name=pug-shop-worker age=3602 idle=45 flags=N db=2 sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=0 argv-mem=0 multi-mem=0 rbs=1024 rbp=0 obl=0 oll=0 omem=0 tot-mem=1928 events=r cmd=blpop user=worker redir=-1 resp=2 lib-name=pugshop lib-ver=2.4.0",
        ]
        return result(2, "CLIENT LIST", .bulk(lines.joined(separator: "\n") + "\n"))
    }

    static var search: RedisWorkbenchResult {
        result(3, "FT.SEARCH idx:pugs \"@city:{Portland}\" SORTBY age ASC", .array([
            .integer(2),
            .bulk("pug:3"), .array([.bulk("name"), .bulk("Noodle"), .bulk("age"), .bulk("2"), .bulk("city"), .bulk("Portland"), .bulk("toy"), .bulk("ball")]),
            .bulk("pug:1"), .array([.bulk("name"), .bulk("Biscuit"), .bulk("age"), .bulk("3"), .bulk("city"), .bulk("Portland"), .bulk("toy"), .bulk("duck")]),
        ]))
    }

    static var plan: RedisWorkbenchResult {
        result(4, "FT.EXPLAIN idx:pugs \"@city:{Portland} @age:[0 3]\"",
               .bulk("INTERSECT {\n  TAG:@city {\n    portland\n  }\n  NUMERIC {0.000000 <= @age <= 3.000000}\n}\n"))
    }

    static var json: RedisWorkbenchResult {
        result(5, "JSON.GET product:sku-1001", .bulk(#"{"sku":"sku-1001","name":"Squeaky Duck","price":4.99,"stock":120,"tags":["toy","squeaky"],"dimensions":{"width":8,"height":7},"discontinued":false,"supplier":null,"barcode":12345678901234567890}"#))
    }

    static var places: RedisWorkbenchResult {
        result(6, "GEOSEARCH tutorial:parks FROMLONLAT -122.6765 45.5231 BYRADIUS 5 km WITHCOORD WITHDIST ASC", .array([
            .array([.bulk("Director Park"), .bulk("0.2127"), .array([.bulk("-122.68054"), .bulk("45.51870")])]),
            .array([.bulk("Laurelhurst Park"), .bulk("3.6211"), .array([.bulk("-122.62501"), .bulk("45.52133")])]),
            .array([.bulk("Washington Park"), .bulk("3.1902"), .array([.bulk("-122.71697"), .bulk("45.51212")])]),
            .array([.bulk("Overlook Park"), .bulk("3.5874"), .array([.bulk("-122.68275"), .bulk("45.55406")])]),
        ]))
    }

    static var hash: RedisWorkbenchResult {
        result(7, "HGETALL user:1001", .array([.bulk("name"), .bulk("Ada Pugsworth"), .bulk("email"), .bulk("ada@example.com"), .bulk("visits"), .bulk("42"),
                                                .bulk("bio"), .bulk("Loves pugs \u{1F436} and long naps")]))
    }

    static var failure: RedisWorkbenchResult {
        result(8, "INCR user:1001", .error(RedisError(message: "WRONGTYPE Operation against a key holding the wrong kind of value")))
    }

    static var indexInfo: RedisWorkbenchResult {
        result(9, "FT.INFO idx:pugs", .array([
            .bulk("index_name"), .bulk("idx:pugs"), .bulk("index_options"), .array([]),
            .bulk("index_definition"), .array([.bulk("key_type"), .bulk("HASH"), .bulk("prefixes"), .array([.bulk("pug:")]), .bulk("default_score"), .bulk("1")]),
            .bulk("attributes"), .array([
                .array([.bulk("identifier"), .bulk("name"), .bulk("attribute"), .bulk("name"), .bulk("type"), .bulk("TEXT"), .bulk("WEIGHT"), .bulk("1"), .bulk("SORTABLE")]),
                .array([.bulk("identifier"), .bulk("age"), .bulk("attribute"), .bulk("age"), .bulk("type"), .bulk("NUMERIC"), .bulk("SORTABLE")]),
                .array([.bulk("identifier"), .bulk("city"), .bulk("attribute"), .bulk("city"), .bulk("type"), .bulk("TAG"), .bulk("SEPARATOR"), .bulk(",")]),
            ]),
            .bulk("num_docs"), .integer(3), .bulk("max_doc_id"), .integer(3), .bulk("num_terms"), .integer(3), .bulk("num_records"), .integer(12),
            .bulk("indexing"), .integer(0), .bulk("percent_indexed"), .bulk("1"), .bulk("hash_indexing_failures"), .integer(0),
        ]))
    }

    /// One result for each view, in the order the screenshots show them.
    static func results() -> [RedisWorkbenchResult] {
        [hash, timeSeries, clientList, search, plan, indexInfo, json, places, failure]
    }
}
#endif
