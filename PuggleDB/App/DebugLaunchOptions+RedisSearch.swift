#if DEBUG
import AppKit
import PuggleDBKit

extension DebugLaunchOptions {
    /// The Search area's own launch options, applied after `-DBConnect` has opened a Redis connection and the shared
    /// options (`-DBRedisTab`, `-DBRedisDrawer`, `-DBRedisInspector`) have run. They need a server with search: use
    /// `-DBLiveRedis YES -DBRedisPort <port>` with a `redis:8` of your own.
    /// - `-DBSearchSamples YES`: loads both sample datasets into database 0 first, when their indexes aren't there.
    /// - `-DBSearchPage list|query|builder|aggregate|library|details|wizard|empty|add-fields|field|sample|workbench`:
    ///   database 0's Search on that page or sheet. `builder` and `aggregate` fill the builder with several clauses or a
    ///   pipeline; `wizard` chooses the first key of `dog:`; `field` opens a vector field's Edit popover in it;
    ///   `workbench` docks the builder in a Workbench on database 0, fills it, and uses and runs its command there.
    /// - `-DBSearchIndex name`: the index (`idx:dogs` when there is one, else the first).
    /// - `-DBSearchQuery 'FT.SEARCH …'`: the editor's text; `-DBSearchRun YES|explain|profile` runs it (or explains or
    ///   profiles it), and `-DBSearchQueryCode YES` opens Query Code on it.
    static func applyRedisSearchOptions(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        guard let page = defaults.string(forKey: "DBSearchPage")?.lowercased(), connection.session != nil else { return }
        let workspace = controller.workspace
        let search = workspace.openSearch(in: connection, database: RedisIndexes.database)
        if defaults.bool(forKey: "DBSearchSamples"), let session = connection.session {
            let names = (try? await RedisIndexes.names(session: session)) ?? []
            for dataset in RedisSearchSampleData.datasets where !names.contains(dataset.index.name) {
                _ = try? await RedisSearchSampleData.load(dataset, session: session)
            }
            await connection.loadSearchIndexes(in: RedisIndexes.database)
            await connection.refreshKeyspace()
        }
        search.listIndexes()
        for _ in 0..<100 where !search.hasListed || search.isListing || search.indexes.contains(where: \.isIndexing) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let index = defaults.string(forKey: "DBSearchIndex") ?? (search.allNames.contains("idx:dogs") ? "idx:dogs" : search.allNames.first)
        func settle() async { try? await Task.sleep(for: .milliseconds(300)) }
        switch page {
        case "list", "details":
            search.listSelection = index
            search.showsListDetails = true
        case "query", "library", "builder", "aggregate":
            guard let index else { break }
            search.show(index: index)
            if page == "library" { search.queryPane = .library }
            if defaults.bool(forKey: "DBSearchDetails") { search.sidePanel = .details }
            if page == "builder" || page == "aggregate" {
                await demonstrateBuilder(search.builder, aggregate: page == "aggregate")
                search.sidePanel = .builder
            }
        case "wizard", "field":
            search.showIndexList()
            await settle()
            let wizard = RedisSearchWizard.show(.fromKeys, for: search, app: controller.app)
            wizard.keyPrefix = "dog:"
            wizard.scan()
            for _ in 0..<60 where wizard.isScanning || wizard.keys.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            if let key = wizard.keys.first { await wizard.choose(key) }
            for _ in 0..<60 where wizard.isInferring || wizard.rows.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            if page == "field" {
                wizard.editingRow = wizard.rows.first { $0.field.type == .vector }?.id ?? wizard.rows.first?.id
            }
        case "empty":
            search.showIndexList()
            await settle()
            let wizard = RedisSearchWizard.show(.empty, for: search, app: controller.app)
            wizard.name = "idx:pets"
            wizard.prefixes = ["pet:", "dog:"]
            wizard.addField()
            wizard.editingRow = nil
            wizard.addField()
            wizard.editingRow = nil
        case "add-fields":
            guard let index, let info = search.info(named: index) else { break }
            search.showIndexList()
            await settle()
            let wizard = RedisSearchWizard.show(.addFields(info), for: search, app: controller.app)
            wizard.addField()
            wizard.editingRow = nil
        case "sample":
            search.showIndexList()
            await settle()
            RedisSearchSampleSheet.show(for: search)
        case "workbench":
            guard let index else { break }
            let workbench = workspace.openWorkbench(in: connection, database: RedisIndexes.database)
            workspace.selectedTabID = workspace.tab(of: workbench)?.id
            workbench.showsQueryBuilder = true
            let builder = RedisSearchBuilderHost.model(for: workbench)
            for _ in 0..<60 where builder.indexNames.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            builder.setIndex(index)
            await demonstrateBuilder(builder, aggregate: false, simple: true)
            await settle()
            builder.onUseInEditor?(builder.builder.line)
            builder.onRun?(builder.builder)
            for _ in 0..<300 where workbench.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        default:
            break
        }
        if let text = rawArgument("DBSearchQuery") {
            search.queryPane = .editor
            search.query.script = text
            search.query.editorSelection = NSRange(location: 0, length: 0)
        }
        switch defaults.string(forKey: "DBSearchRun")?.lowercased() {
        case "yes", "true", "1": search.query.runAll()
        case "explain": search.query.explain()
        case "profile": search.query.profile()
        default: break
        }
        for _ in 0..<300 where search.query.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        if defaults.bool(forKey: "DBSearchQueryCode") {
            RedisQueryCodeSheet.show(for: search, settings: controller.app.settings, over: controller.window)
        }
    }

    /// Fills the builder for a screenshot: several clauses in a group, and options (or just two clauses and options,
    /// `simple`), or an aggregation's pipeline.
    private static func demonstrateBuilder(_ builder: RedisSearchBuilderModel, aggregate: Bool, simple: Bool = false) async {
        for _ in 0..<60 where builder.fields.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
        builder.clear()
        func clause(_ field: String?, _ condition: RedisQueryBuilderCondition) -> RedisQueryBuilderItem {
            .clause(RedisQueryBuilderClause(field: field, condition: condition))
        }
        if aggregate {
            builder.edit { builder in
                builder.mode = .aggregate
                builder.root.items = [clause("size", .tag(RedisQueryBuilderTagMatch(values: ["small", "medium"])))]
                builder.pipeline = [
                    RedisAggregateStep(operation: .groupBy(RedisAggregateGroupBy(properties: ["shelter"], reducers: [
                        RedisAggregateReducer(function: .count, alias: "dogs"),
                        RedisAggregateReducer(function: .average, property: "age", alias: "average_age"),
                    ]))),
                    RedisAggregateStep(operation: .apply(RedisAggregateApply(expression: "floor(@average_age)", alias: "years"))),
                    RedisAggregateStep(operation: .sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "dogs", ascending: false)], max: 10))),
                    RedisAggregateStep(operation: .limit(offset: 0, count: 5)),
                ]
            }
            return
        }
        builder.edit { builder in
            builder.mode = .search
            builder.root.items = [
                clause("size", .tag(RedisQueryBuilderTagMatch(values: ["small", "medium"]))),
                clause("age", .numeric(RedisQueryBuilderRange(minimum: 1, maximum: 8, excludesMaximum: true))),
            ]
            builder.options.returnFields = ["name", "breed", "age", "shelter"].map { RedisQueryBuilderReturnField(field: $0) }
            builder.options.sortBy = RedisQueryBuilderSort(field: "age")
            builder.options.limit = 20
            guard !simple else { return }
            builder.root.items += [
                .group(RedisQueryBuilderGroup(match: .any, items: [
                    clause("story", .text(RedisQueryBuilderTextMatch(mode: .words, text: "nap"))),
                    clause("breed", .tag(RedisQueryBuilderTagMatch(values: ["Pug"]))),
                ])),
                .clause(RedisQueryBuilderClause(field: "good_with", condition: .tag(RedisQueryBuilderTagMatch(values: ["cats"])), isNegated: true)),
            ]
            builder.options.returnFields.removeLast()
        }
        if let first = builder.builder.root.items.first?.id { builder.selection = [first] }
    }
}
#endif
