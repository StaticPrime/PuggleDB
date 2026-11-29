#if DEBUG
import AppKit
import PuggleDBKit

/// The self-tests' checks of Search (Search area). Check names start with "redis search: ".
///
/// - The main self-test (`checkRedisSearchWithoutSearch`) connects the sample library's Redis connection to the sample
///   Redis, which has no search: Search says it isn't available and its commands are disabled, while a Workbench's ⌘B
///   still docks the builder's panel (which says why). It also checks the parts that need no server: the builder's
///   editing, its command and its Undo, the previews' coloring, and the new index's definition and problems.
/// - The Redis self-test (`checkRedisSearch`) runs against a real `redis:8`: sample data (under a `puggledb:selftest:search:`
///   namespace, so cleaning up never touches other areas' keys) and its indexes, a query with Explain and Profile, the
///   editor's completions, Query Code and Comment or Uncomment Lines, Browse Keys, the builder's operations and its runs (a
///   search, a vector search, an aggregation), the builder in a Workbench, saving and reopening a search, the new index's
///   sheet (FT.CREATE) and Add Fields (FT.ALTER), and deleting indexes, which deletes everything it wrote.
extension SelfTest {
    /// The self-test's namespace: every key and index it writes starts with it.
    private static let searchNamespace = "puggledb:selftest:search:"

    // MARK: The main self-test

    static func checkRedisSearchWithoutSearch(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window,
              let saved = app.library.connections.first(where: { $0.kind == .redis }) else {
            check("redis search: the sample Redis connection is there", false)
            return
        }
        guard let controller = app.connect([saved], from: mongoNSWindow, inNewWindow: false) as? RedisWindowController,
              let window = controller.window, let connection = controller.workspace.connection(saved.id) else {
            check("redis search: the sample Redis connection opens in a Redis window", false)
            return
        }
        let workspace = controller.workspace
        let connected = await waitFor(10) { connection.session != nil && connection.keyspace != nil }
        check("redis search: the sample Redis connects", connected, "\(connection.state)")
        guard connected else { return }
        check("redis search: the sample Redis has no search", !connection.capabilities.search)
        workspace.treeSelection = .database(connection.id, 0)
        check("redis search: Search Indexes and New Search Index… are disabled without search",
              !controller.canPerform(#selector(RedisWindowController.showSearchIndexes(_:)))
                  && !controller.canPerform(#selector(RedisWindowController.newSearchIndex(_:))))
        let folder = controller.explorer.children(of: .database(connection.id, 0)).contains { if case .searchIndexes = $0.kind { true } else { false } }
        check("redis search: a database has no Search Indexes folder without search", !folder)
        let search = workspace.openSearch(in: connection, database: 0)
        check("redis search: a Search tab on a server without search says it isn’t available", search.availability == .noSearch)
        check("redis search: its query commands are disabled",
              !controller.canPerform(#selector(RedisWindowController.runQuery(_:))) && !controller.canPerform(#selector(RedisWindowController.toggleQueryBuilder(_:)))
                  && !controller.canPerform(#selector(RedisWindowController.explainQuery(_:))) && !controller.canPerform(#selector(RedisWindowController.saveQuery(_:))))
        search.refresh()
        check("redis search: it lists nothing and changes nothing", !search.hasListed && !search.canChange)
        let missing = connection.server.flatMap { RedisSearchSampleData.adoptableDogs.missingRequirement(on: $0) }
        check("redis search: the sample data says why it can’t be loaded", missing?.contains("search") == true, missing ?? "")
        search.switchDatabase(to: 3)
        check("redis search: on another database it still says search isn’t available", search.availability == .noSearch)

        checkRedisSearchWorkbenchWithoutSearch(controller: controller, connection: connection)
        checkRedisSearchBuilderOffline(connection: connection)
        checkRedisSearchColorsOffline()
        checkRedisSearchDefinitionOffline()

        window.close()
        check("redis search: closing the window disconnects the sample Redis", await waitFor { !app.isConnected(saved.id) })
        mongoWindow.bringForward()
    }

    /// The builder's editing without a server: clauses from fields, the command they write, grouping, moving,
    /// deleting, Undo, and reading a hand-written search back.
    private static func checkRedisSearchBuilderOffline(connection: RedisOpenConnection) {
        let builder = RedisSearchBuilderModel(connection: connection, index: "idx:dogs")
        let info = RedisIndexInfo(name: "idx:dogs", definition: RedisSearchSampleData.adoptableDogs.index)
        builder.indexInfoChanged(info)
        check("redis search: the palette groups the index’s fields by type",
              builder.palette.map(\.type) == [.text, .tag, .numeric, .geo, .vector] && builder.fields.count == 11, "\(builder.palette.map(\.type))")
        guard let size = builder.field(named: "size"), let age = builder.field(named: "age"), let personality = builder.field(named: "personality") else {
            check("redis search: the builder knows the index’s fields", false)
            return
        }
        builder.add(size)
        guard let sizeID = builder.selectedItems.first else {
            check("redis search: adding a field makes a clause", false)
            return
        }
        builder.updateCondition(sizeID, .tag(RedisQueryBuilderTagMatch(values: ["small"])))
        builder.add(age)
        if let ageID = builder.selectedItems.first {
            builder.updateCondition(ageID, .numeric(RedisQueryBuilderRange(minimum: 1, maximum: 5, excludesMaximum: true)))
        }
        check("redis search: clauses write the query", builder.builder.query == "@size:{small} @age:[1 (5]", builder.builder.query)
        builder.selection = Set(builder.builder.root.items.map(\.id))
        builder.groupSelection(.any)
        check("redis search: Group Selected puts the clauses in a group", builder.builder.root.items.count == 1 && builder.builder.root.items.first?.group?.match == .any
              && builder.builder.query == "(@size:{small} | @age:[1 (5])", builder.builder.query)
        builder.undoManager.undo()
        check("redis search: Undo takes the group back", builder.builder.root.items.count == 2, builder.builder.query)
        builder.selection = [sizeID]
        builder.moveSelectionDown()
        check("redis search: Move Down reorders the clauses", builder.builder.root.items.last?.id == sizeID)
        if let first = builder.builder.root.items.first?.id { builder.drop([QueryPartDrag.item(sizeID)], on: .wrap(item: first)) }
        check("redis search: dropping a clause on another’s edge groups them",
              builder.builder.root.items.count == 1 && builder.builder.root.items.first?.group?.items.count == 2, builder.builder.query)
        builder.undoManager.undo()
        builder.selection = [sizeID]
        builder.deleteSelection()
        check("redis search: Delete removes the selected clause", builder.builder.root.items.count == 1 && builder.builder.clause(sizeID) == nil)
        builder.add(personality)
        check("redis search: a VECTOR field makes the vector search", builder.builder.vectorSearch?.field == "personality")
        builder.setVector(RedisQueryBuilderVector(source: .numbers([0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8]), dataType: .float32, dimensions: 8),
                          for: builder.builder.root.id)
        let lines = builder.builder.formattedLines()
        check("redis search: the preview collapses the vector", lines.contains { $0.contains("<vector: 8 × FLOAT32>") } && builder.builder.line.contains("\\x"),
              lines.joined(separator: " / "))
        builder.clear()
        check("redis search: Clear empties the builder", builder.builder.isEmpty)
        check("redis search: a hand-written search reads into the builder",
              builder.read("FT.SEARCH idx:dogs \"@breed:{pug} -@size:{large}\" LIMIT 0 5") && builder.builder.root.items.count == 2
                  && builder.builder.options.limit == 5, builder.note ?? "")
        check("redis search: a search the builder can’t show says why",
              !builder.read("FT.SEARCH idx:dogs \"@breed:{pug}\" GEOFILTER location 1 2 3 km") && builder.note != nil, builder.note ?? "")
        builder.edit { $0.mode = .aggregate }
        builder.edit { $0.addStep(.groupBy(RedisAggregateGroupBy(properties: ["shelter"], reducers: [RedisAggregateReducer(function: .count, alias: "dogs")]))) }
        builder.edit { $0.addStep(.sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "dogs", ascending: false)], max: 5))) }
        if let last = builder.builder.pipeline.last { builder.dropStep(last.id, before: builder.builder.pipeline.first?.id) }
        check("redis search: dragging a step reorders the pipeline", builder.builder.pipeline.first.map { if case .sortBy = $0.operation { true } else { false } } ?? false)
        builder.undoManager.undo()
        check("redis search: the pipeline writes FT.AGGREGATE", builder.builder.line.hasPrefix("FT.AGGREGATE") && builder.builder.line.contains("GROUPBY 1 @shelter"),
              builder.builder.line)
    }

    /// A Workbench on a server without search: ⌘B docks the builder's panel all the same (it says search isn't
    /// available), and hides it again.
    private static func checkRedisSearchWorkbenchWithoutSearch(controller: RedisWindowController, connection: RedisOpenConnection) {
        let workspace = controller.workspace
        let workbench = workspace.openWorkbench(in: connection, database: 0)
        workspace.selectedTabID = workspace.tab(of: workbench)?.id
        check("redis search: ⌘B can dock the builder in a Workbench", controller.canPerform(#selector(RedisWindowController.toggleQueryBuilder(_:))))
        controller.toggleQueryBuilder(nil)
        let builderItem = NSMenuItem(title: "Show Visual Query Builder", action: #selector(RedisWindowController.toggleQueryBuilder(_:)), keyEquivalent: "b")
        _ = controller.validateMenuItem(builderItem)
        check("redis search: ⌘B docks it in the Workbench, and the menu says Hide", workbench.showsQueryBuilder && builderItem.title == "Hide Visual Query Builder")
        controller.toggleQueryBuilder(nil)
        check("redis search: ⌘B hides it again", !workbench.showsQueryBuilder)
        if let tab = workspace.tab(of: workbench) { workspace.closeTab(tab.id) }
    }

    /// The coloring of the commands the builder, saved searches and an index's definition show.
    private static func checkRedisSearchColorsOffline() {
        let tokens = RedisSearchSyntaxColors.tokens(in: "FT.SEARCH idx:dogs \"@breed:{pug}\" LIMIT 0 10 // first ten")
        check("redis search: previews color commands, strings, fields, options and comments",
              tokens.first?.kind == .command && tokens.contains { $0.kind == .field } && tokens.contains { $0.kind == .keyword }
                  && tokens.contains { $0.kind == .number } && tokens.last?.kind == .comment)
    }

    /// The new index's definition without a server: fields, prefixes and options write FT.CREATE, and problems are
    /// sentences.
    private static func checkRedisSearchDefinitionOffline() {
        var definition = RedisIndexDefinition(name: "idx:pets", keyType: .hash, prefixes: ["pet:", "dog:"], language: "german",
                                              fields: [RedisIndexField(identifier: "name", type: .text, isSortable: true, weight: 2),
                                                       RedisIndexField(identifier: "embedding", type: .vector,
                                                                       vector: RedisIndexVectorOptions(algorithm: .hnsw, dataType: .float32, dimensions: 4,
                                                                                                       distanceMetric: .cosine, maxEdges: 16))])
        check("redis search: a new index writes FT.CREATE with its prefixes, options and fields",
              definition.command.description == "FT.CREATE idx:pets ON HASH PREFIX 2 pet: dog: LANGUAGE german SCHEMA name TEXT WEIGHT 2 SORTABLE embedding VECTOR HNSW 8 TYPE FLOAT32 DIM 4 DISTANCE_METRIC COSINE M 16",
              definition.command.description)
        definition.fields.append(RedisIndexField(identifier: "name", type: .tag))
        check("redis search: a new index’s problems are sentences", definition.problems().contains { $0.severity == .error && $0.message.hasSuffix(".") })
    }

    // MARK: The Redis self-test

    static func checkRedisSearch(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        guard let session = connection.session else { return }
        guard connection.capabilities.search else {
            check("redis search: the server has search (run the Redis self-test against redis:8)", false)
            return
        }
        let workspace = controller.workspace
        let dogsIndex = searchNamespace + RedisSearchSampleData.adoptableDogs.index.name
        let pupsIndex = searchNamespace + RedisSearchSampleData.fosterPuppies.index.name
        let wizardIndex = searchNamespace + "idx:wizard"
        await cleanUpSearch(session: session, indexes: [dogsIndex, pupsIndex, wizardIndex])

        // MARK: Opening Search
        workspace.treeSelection = .database(connection.id, connection.profile.database)
        check("redis search: Search Indexes can open", controller.canPerform(#selector(RedisWindowController.showSearchIndexes(_:))))
        controller.showSearchIndexes(nil)
        guard let search = controller.selectedSearch else {
            check("redis search: Search Indexes opens database 0’s Search", false)
            return
        }
        check("redis search: Search Indexes opens database 0’s Search", search.database == 0 && search.page == .indexes)
        check("redis search: the index list is read", await waitFor(10) { search.hasListed && !search.isListing }, search.listError ?? "")

        // MARK: Sample data
        let dogsError = await search.loadSample(RedisSearchSampleData.adoptableDogs, namespace: searchNamespace)
        check("redis search: the dogs load as hashes, with their index", dogsError == nil, dogsError ?? "")
        let indexed = await waitFor(15) { (search.info(named: dogsIndex)?.documentCount ?? 0) == 20 && search.info(named: dogsIndex)?.isIndexing == false }
        check("redis search: the dogs’ index lists twenty documents", indexed, "\(search.info(named: dogsIndex)?.documentCount ?? -1)")
        check("redis search: loading opens the index’s Query Library", search.page == .query && search.selectedIndex == dogsIndex && search.queryPane == .library)
        check("redis search: the Query Library offers the dogs’ sample searches",
              RedisSearchLibrary.sampleSearches(for: dogsIndex, info: search.info(named: dogsIndex)).count == 5)
        let pupsError = await search.loadSample(RedisSearchSampleData.fosterPuppies, namespace: searchNamespace)
        check("redis search: the puppies load as JSON documents, with their index", pupsError == nil, pupsError ?? "")
        let again = await search.loadSample(RedisSearchSampleData.adoptableDogs, namespace: searchNamespace)
        check("redis search: sample data is never loaded over what’s there", again?.contains("already") == true, again ?? "")
        _ = await waitFor(10) { search.allNames.contains(pupsIndex) && search.info(named: pupsIndex)?.isIndexing == false }
        let rows = search.rows
        check("redis search: the index list has a row for each index, with its numbers",
              rows.contains { $0.name == dogsIndex && $0.documents == 20 && $0.fieldCount == 11 } && rows.contains { $0.name == pupsIndex && $0.documents == 12 },
              rows.map { "\($0.name) \($0.documents)" }.joined(separator: ", "))
        search.filter = "SEARCH:idx:PUPS"
        check("redis search: the filter narrows the list, ignoring case", search.rows.map(\.name) == [pupsIndex], search.rows.map(\.name).joined(separator: ", "))
        search.filter = ""
        let explorerListed = await waitFor(5) { connection.searchIndexes[0]?.contains(dogsIndex) == true }
        check("redis search: the explorer lists the new indexes", explorerListed)
        workspace.treeSelection = .searchIndex(connection.id, database: 0, name: pupsIndex)
        controller.showSearchIndexes(nil)
        check("redis search: Search Indexes on an index the explorer has selected opens its query page", search.page == .query && search.selectedIndex == pupsIndex)

        // MARK: Querying
        search.show(index: dogsIndex)
        search.queryPane = .editor
        search.query.script = "FT.SEARCH \(dogsIndex) \"@size:{small}\" RETURN 2 name age SORTBY age LIMIT 0 20"
        search.query.editorSelection = NSRange(location: 0, length: 0)
        check("redis search: Run can run the editor’s search", controller.canPerform(#selector(RedisWindowController.runQuery(_:))))
        controller.runQuery(nil)
        let ran = await waitFor(15) { !search.query.isRunning && search.query.cards.first?.isRunning == false }
        let card = search.query.cards.first
        var searchTotal: Int64 = 0
        if case .search(let result)? = card?.shown { searchTotal = result.total }
        check("redis search: a search’s result shows as a table of documents", ran && searchTotal > 0 && card?.view == .table
              && card?.table?.columns.first?.role == .key && card?.table?.columns.contains { $0.title == "name" } == true, card?.error ?? card?.summary ?? "")
        controller.explainQuery(nil)
        _ = await waitFor(15) { !search.query.isRunning }
        if case .plan(let plan)? = search.query.cards.first?.shown {
            check("redis search: Explain shows the server’s plan as a tree", plan.allNodes.contains { $0.kind == .tag })
        } else {
            check("redis search: Explain shows the server’s plan as a tree", false, search.query.cards.first?.error ?? "")
        }
        controller.explainAnalyze(nil)
        _ = await waitFor(15) { !search.query.isRunning }
        if case .profile(let profile)? = search.query.cards.first?.shown {
            check("redis search: Profile shows where the server spent its time", !profile.shards.isEmpty && search.query.cards.first?.table != nil)
        } else {
            check("redis search: Profile shows where the server spent its time", false, search.query.cards.first?.error ?? "")
        }
        search.query.script = "FT.SEARCH \(searchNamespace)idx:none \"*\""
        search.query.runAll()
        _ = await waitFor(15) { !search.query.isRunning }
        check("redis search: a search the server refuses says why", search.query.cards.first?.error?.isEmpty == false, search.query.cards.first?.error ?? "")
        check("redis search: the query page’s editor is the Workbench’s, on the server’s commands",
              await RedisCommandKnowledge.shared.loadCatalog(for: connection) != nil && search.query.catalog != nil)
        func completions(_ text: String) -> [RedisCompletionItem] {
            guard let context = search.query.completionContext() else { return [] }
            return RedisCompletion.completions(in: text, cursor: (text as NSString).length, context: context).items
        }
        let indexCompletions = completions("FT.SEARCH ")
        check("redis search: completion offers the indexes", indexCompletions.contains { $0.kind == .index && $0.text == dogsIndex },
              indexCompletions.map(\.text).joined(separator: ", "))
        let fieldCompletions = completions("FT.SEARCH \(dogsIndex) \"@br")
        check("redis search: completion offers the index’s fields with their snippet", fieldCompletions.first?.text == "@breed:{tag}",
              fieldCompletions.map(\.text).joined(separator: ", "))
        let history = app.queries.history.entries(kind: .redisSearch, database: "0", collection: dogsIndex)
        check("redis search: searches that ran are in the query history", !history.isEmpty)

        // MARK: Query Code and commenting in the editor
        let searchText = "FT.SEARCH \(dogsIndex) \"@size:{small}\""
        let editorShown = await waitFor { search.query.editor != nil }
        search.query.replaceText(searchText)
        search.query.editor?.setSelectedRange(NSRange(location: 0, length: 0))
        search.query.editorSelection = NSRange(location: 0, length: 0)
        let language = app.settings.redisQueryCodeLanguage
        check("redis search: Show Query Code can run on the editor’s search", controller.canPerform(#selector(RedisWindowController.showQueryCode(_:))))
        let earlierCode = RedisQueryCodeSheet.shownState
        controller.showQueryCode(nil)
        if let code = RedisQueryCodeSheet.shownState, code !== earlierCode {
            code.language = .go
            check("redis search: Query Code is the Workbench’s sheet, on database 0, with Save… and the language remembered",
                  code.database == 0 && code.fileName == "redis-search" && code.code.contains(dogsIndex) && code.code.contains("go-redis")
                      && app.settings.redisQueryCodeLanguage == .go && code.scope == "Every command in the editor",
                  code.code)
        } else {
            check("redis search: Query Code is the Workbench’s sheet, on database 0, with Save… and the language remembered", false, "no sheet")
        }
        app.settings.redisQueryCodeLanguage = language
        if let window = controller.window, let sheet = window.attachedSheet { window.endSheet(sheet) }
        check("redis search: Comment or Uncomment Lines can run in the query editor", editorShown && controller.canPerform(#selector(RedisWindowController.toggleComment(_:))))
        controller.toggleComment(nil)
        let commented = await waitFor { search.query.script == "// " + searchText }
        controller.toggleComment(nil)
        let uncommented = await waitFor { search.query.script == searchText }
        check("redis search: …and puts // before the line, then takes it off", commented && uncommented, search.query.script)

        // MARK: Browse Keys
        search.browseKeys(of: dogsIndex)
        let browser = workspace.selectedTab?.browser
        let browsed = await waitFor(10) { browser?.isScanning == false && browser?.scanState != nil }
        check("redis search: Browse Keys opens database 0’s Browser on the index’s prefix and key type, listing its keys",
              browsed && browser?.database == 0 && browser?.filter.pattern.text == searchNamespace + "dog:*" && browser?.filter.type == .hash
                  && browser?.keyCount == 20,
              "\(browser?.filter.pattern.text ?? "no Browser") \(String(describing: browser?.filter.type)): \(browser?.keyCount ?? -1) keys")
        search.browseKeys(of: pupsIndex, prefix: searchNamespace + "pup:")
        let rebrowsed = await waitFor(10) { browser?.isScanning == false && browser?.filter.type == .json && browser?.keyCount == 12 }
        check("redis search: …and, with that Browser open, Keys Starting with … shows another index’s keys, read again",
              rebrowsed && workspace.selectedTab?.browser === browser && browser?.patternText == searchNamespace + "pup:*",
              "\(browser?.patternText ?? "no Browser"): \(browser?.keyCount ?? -1) keys")
        workspace.closeTabs { $0.browser === browser }
        workspace.selectedTabID = workspace.tab(of: search)?.id

        // MARK: The visual query builder
        search.query.script = "FT.SEARCH \(dogsIndex) \"@size:{small}\" RETURN 2 name age"
        search.query.editorSelection = NSRange(location: 0, length: 0)
        controller.toggleQueryBuilder(nil)
        let builder = search.builder
        check("redis search: ⌘B shows the builder, with the editor’s search read into it",
              search.showsBuilder && builder.builder.root.items.first?.clause?.field == "size" && builder.builder.options.returnFields.count == 2,
              builder.note ?? builder.builder.query)
        let fieldsRead = await waitFor(5) { !builder.fields.isEmpty }
        check("redis search: the builder reads the index’s fields", fieldsRead && builder.palette.contains { $0.type == .vector })
        if let goodWith = builder.field(named: "good_with"), let age = builder.field(named: "age") {
            builder.add(goodWith)
            if let id = builder.selectedItems.first { builder.updateCondition(id, .tag(RedisQueryBuilderTagMatch(values: ["kids"]))) }
            builder.add(age)
            if let id = builder.selectedItems.first { builder.updateCondition(id, .numeric(RedisQueryBuilderRange(maximum: 10))) }
        }
        check("redis search: the builder’s clauses write the command", builder.builder.query == "@size:{small} @good_with:{kids} @age:[-inf 10]",
              builder.builder.query)
        builder.checkWithServer()
        check("redis search: the server reads the built query", await waitFor(15) { if case .fine = builder.serverCheck { true } else { false } }, "\(builder.serverCheck)")
        builder.onRun?(builder.builder)
        _ = await waitFor(15) { !search.query.isRunning }
        var builtTotal: Int64 = -1
        if case .search(let result)? = search.query.cards.first?.shown { builtTotal = result.total }
        check("redis search: Run runs the built search", builtTotal >= 0 && builtTotal <= searchTotal, search.query.cards.first?.error ?? "\(builtTotal)")
        builder.onUseInEditor?(builder.builder.line)
        check("redis search: Use in Editor puts the command in the editor", search.query.script == builder.builder.line && search.queryPane == .editor)
        // A vector search: the three dogs most like the first one.
        builder.clear()
        if let personality = builder.field(named: "personality") {
            builder.add(personality)
            builder.fetchVector(key: searchNamespace + "dog:1", for: builder.builder.root.id, fieldName: personality.name)
            _ = await waitFor(5) { builder.fetchingVector == nil }
            builder.edit { $0.vectorSearch?.k = 3; $0.vectorSearch?.scoreAlias = "distance"; $0.options.sortBy = RedisQueryBuilderSort(field: "distance") }
        }
        builder.onRun?(builder.builder)
        _ = await waitFor(15) { !search.query.isRunning }
        var nearest: [RedisSearchDocument] = []
        if case .search(let result)? = search.query.cards.first?.shown { nearest = result.documents }
        check("redis search: a vector search from another document’s vector finds its nearest neighbors",
              nearest.count == 3 && nearest.first?.key.text == searchNamespace + "dog:1", builder.vectorError ?? search.query.cards.first?.error ?? "\(nearest.count)")
        // An aggregation.
        builder.clear()
        builder.edit { $0.mode = .aggregate }
        builder.edit { $0.addStep(.groupBy(RedisAggregateGroupBy(properties: ["shelter"], reducers: [RedisAggregateReducer(function: .count, alias: "dogs")]))) }
        builder.edit { $0.addStep(.sortBy(RedisAggregateSortBy(keys: [RedisAggregateSortKey(property: "dogs", ascending: false)], max: 10))) }
        builder.onRun?(builder.builder)
        _ = await waitFor(15) { !search.query.isRunning }
        var groups = 0
        if case .aggregate(let result)? = search.query.cards.first?.shown { groups = result.rows.count }
        check("redis search: the builder’s pipeline runs as an aggregation", groups > 1, search.query.cards.first?.error ?? "\(groups)")

        await checkRedisSearchInWorkbench(controller: controller, connection: connection, index: dogsIndex)
        workspace.selectedTabID = workspace.tab(of: search)?.id

        // MARK: Saving and reopening a search
        let built = builder.builder
        guard let savedSearch = try? built.savedSearch() else {
            check("redis search: the built search can be saved", false)
            return
        }
        let state = SaveQueryState(body: .redisSearch(savedSearch), target: search.target(for: dogsIndex), existing: nil,
                                   suggestedName: "Self-Test search", queries: app.queries)
        var savedID: UUID?
        state.saved = { savedID = $0 }
        state.save(asNew: false)
        guard let savedID, let savedQuery = app.queries.library[savedID] else {
            check("redis search: Save Query keeps the search in the Query Library", false)
            return
        }
        check("redis search: a saved search keeps its index, database 0 and the builder’s state",
              savedQuery.target?.collection == dogsIndex && savedQuery.target?.database == "0" && savedSearch.builder != nil)
        check("redis search: the index’s Query Library lists it", search.savedSearches(on: dogsIndex, in: app.queries.library).map(\.id) == [savedID])
        search.builder.clear()
        search.sidePanel = nil
        check("redis search: opening the saved search brings its builder back",
              app.load(savedQuery) == nil && search.pendingSearch == savedSearch && search.savedQueryID == savedID && search.showsBuilder
                  && search.builder.builder.pipeline.count == 2 && search.builder.builder.mode == .aggregate)
        var renamed = savedQuery
        renamed.name = "Self-Test search, renamed"
        app.queries.save(renamed)
        check("redis search: a saved search can be renamed", app.queries.library[savedID]?.name == "Self-Test search, renamed")

        // MARK: A new index from keys, then new fields
        let wizard = RedisSearchWizard.show(.fromKeys, for: search, app: app)
        wizard.keyPrefix = searchNamespace + "dog:"
        wizard.scan()
        let keysListed = await waitFor(5) { !wizard.isScanning && wizard.keys.count == 20 }
        check("redis search: the new index’s sheet lists a prefix’s hashes", keysListed, "\(wizard.keys.count) \(wizard.scanError ?? "")")
        if let key = wizard.keys.first { await wizard.choose(key) }
        let inferred = await waitFor(10) { !wizard.isInferring && !wizard.rows.isEmpty }
        check("redis search: choosing a key suggests the fields its prefix’s keys have", inferred && wizard.prefixes == [searchNamespace + "dog:"]
              && wizard.rows.contains { $0.field.identifier == "personality" && $0.field.type == .vector && $0.field.vector?.dimensions == 8 },
              wizard.rows.map { "\($0.field.identifier) \($0.field.type.rawValue)" }.joined(separator: ", "))
        wizard.name = wizardIndex
        wizard.nameWasEdited = true
        check("redis search: the sheet shows the exact FT.CREATE", wizard.command.description.hasPrefix("FT.CREATE \(wizardIndex) ON HASH PREFIX 1 \(searchNamespace)dog: SCHEMA")
              && wizard.preview.contains("\n  SCHEMA"), wizard.command.description)
        wizard.name = dogsIndex
        check("redis search: a name another index has is a problem", wizard.problems.contains { $0.severity == .error && $0.message.contains("already") })
        wizard.name = wizardIndex
        await wizard.create()
        check("redis search: Create makes the index and opens it", wizard.createError == nil && search.selectedIndex == wizardIndex, wizard.createError ?? "")
        _ = await waitFor(10) { search.info(named: wizardIndex) != nil }
        if let info = search.info(named: wizardIndex) {
            let adding = RedisSearchWizard.show(.addFields(info), for: search, app: app)
            adding.addField()
            if let id = adding.rows.first?.id, let field = adding.binding(for: id) {
                field.wrappedValue = RedisIndexField(identifier: "story", alias: "story_words", type: .text, noStemming: true)
            }
            check("redis search: Add Fields writes FT.ALTER", adding.command.description == "FT.ALTER \(wizardIndex) SCHEMA ADD story AS story_words TEXT NOSTEM",
                  adding.command.description)
            await adding.create()
            let altered = await waitFor(10) { search.info(named: wizardIndex)?.field(named: "story_words") != nil }
            check("redis search: Add Fields adds the field to the index", adding.createError == nil && altered, adding.createError ?? "")
        } else {
            check("redis search: the new index is listed", false)
        }

        // MARK: Other databases, menus and deleting
        if connection.databaseCount > 1 {
            search.switchDatabase(to: 3)
            check("redis search: on another database, Search says indexes live in database 0", search.availability == .otherDatabase)
            search.switchDatabase(to: 0)
            _ = await waitFor(10) { search.hasListed }
        }
        search.show(index: dogsIndex)
        search.sidePanel = .builder
        let builderItem = NSMenuItem(title: "Show Visual Query Builder", action: #selector(RedisWindowController.toggleQueryBuilder(_:)), keyEquivalent: "b")
        controller.updateSearchItem(builderItem)
        check("redis search: the menu says Hide Visual Query Builder while it shows", builderItem.title == "Hide Visual Query Builder")
        let dropped = await search.drop(wizardIndex, deletingDocuments: false, app: app)
        let keysKept = (try? await session.send(RedisCommand("EXISTS", RedisArgument(searchNamespace + "dog:1")), database: 0))?.int == 1
        check("redis search: deleting an index keeps its documents", dropped && keysKept, search.notice?.text ?? "")
        let droppedDogs = await search.drop(dogsIndex, deletingDocuments: true, savedSearches: [savedID], app: app)
        let keysGone = (try? await session.send(RedisCommand("EXISTS", RedisArgument(searchNamespace + "dog:1")), database: 0))?.int == 0
        check("redis search: deleting an index with its documents deletes them, and its saved searches", droppedDogs && keysGone && app.queries.library[savedID] == nil,
              search.notice?.text ?? "")
        check("redis search: deleting the index on the query page goes back to the list", search.page == .indexes && search.selectedIndex == nil)
        let droppedPups = await search.drop(pupsIndex, deletingDocuments: true, app: app)
        check("redis search: the puppies’ index and documents are deleted too", droppedPups)
        _ = await waitFor(10) { !search.allNames.contains(pupsIndex) }
        check("redis search: the deleted indexes are gone from the list", !search.allNames.contains(dogsIndex) && !search.allNames.contains(pupsIndex))
        app.queries.editHistory { history in
            history.remove(Set(history.entries(kind: .redisSearch, database: "0").filter { $0.target.collection?.hasPrefix(searchNamespace) == true }.map(\.id)))
        }
        await cleanUpSearch(session: session, indexes: [dogsIndex, pupsIndex, wizardIndex])
    }

    /// The builder docked in a Workbench (⌘B): it lists the indexes to choose from, Run runs the built search as a
    /// Workbench card, Read Editor reads the search at the caret, and Use in Editor puts the command back in its place.
    private static func checkRedisSearchInWorkbench(controller: RedisWindowController, connection: RedisOpenConnection, index: String) async {
        let workspace = controller.workspace
        let workbench = workspace.openWorkbench(in: connection, database: 0, script: "PING")
        workspace.selectedTabID = workspace.tab(of: workbench)?.id
        defer { if let tab = workspace.tab(of: workbench) { workspace.closeTab(tab.id) } }
        controller.toggleQueryBuilder(nil)
        let builder = RedisSearchBuilderHost.model(for: workbench)
        check("redis search: ⌘B docks a builder of the Workbench’s own, with a choice of index",
              workbench.showsQueryBuilder && builder.allowsIndexChoice && RedisSearchBuilderHost.model(for: workbench) === builder)
        let listed = await waitFor(10) { builder.indexNames.contains(index) }
        check("redis search: the Workbench’s builder lists the indexes", listed, builder.indexNames.joined(separator: ", "))
        builder.setIndex(index)
        let fieldsRead = await waitFor(10) { builder.builder.index == index && !builder.fields.isEmpty }
        check("redis search: choosing an index reads its fields", fieldsRead, builder.fieldsError ?? "")
        if let size = builder.field(named: "size") {
            builder.add(size)
            if let id = builder.selectedItems.first { builder.updateCondition(id, .tag(RedisQueryBuilderTagMatch(values: ["small"]))) }
        }
        let before = workbench.cards.count
        builder.onRun?(builder.builder)
        let ran = await waitFor(15) { !workbench.isRunning && workbench.cards.count > before }
        var total: Int64 = -1
        if case .search(let result)? = workbench.cards.first(where: { $0.command?.name == "FT.SEARCH" })?.searchReply { total = result.total }
        check("redis search: Run runs the built search as a Workbench card", ran && total > 0, "\(workbench.cards.count) \(total)")
        builder.onUseInEditor?(builder.builder.line)
        check("redis search: Use in Editor puts the command on a line of its own in the Workbench’s editor",
              workbench.script == "PING\n" + builder.builder.line, workbench.script)
        workbench.replaceScript(with: "PING\nFT.SEARCH \(index) \"@age:[1 5]\"")
        workbench.editor?.setSelectedRange(NSRange(location: (workbench.script as NSString).length, length: 0))
        workbench.editorSelection = NSRange(location: (workbench.script as NSString).length, length: 0)
        if let text = builder.onReadEditor?() { builder.read(text) }
        check("redis search: Read Editor reads the Workbench’s search into the builder", builder.builder.root.items.first?.clause?.field == "age",
              builder.note ?? builder.builder.query)
        if let first = builder.builder.root.items.first?.id {
            builder.updateCondition(first, .numeric(RedisQueryBuilderRange(minimum: 2, maximum: 6)))
        }
        builder.onUseInEditor?(builder.builder.line)
        check("redis search: Use in Editor puts it back in place of the search it read", workbench.script == "PING\n" + builder.builder.line, workbench.script)
        controller.toggleQueryBuilder(nil)
        check("redis search: ⌘B hides the Workbench’s builder", !workbench.showsQueryBuilder)
    }

    /// Drops the self-test's indexes (with their documents) and deletes its keys, from an earlier run too.
    private static func cleanUpSearch(session: any RedisSession, indexes: [String]) async {
        for index in indexes {
            _ = try? await session.send(RedisCommand("FT.DROPINDEX", RedisArgument(index), "DD"), database: 0)
        }
        var cursor = "0"
        repeat {
            guard let reply = try? await session.send(RedisCommand("SCAN", RedisArgument(cursor), "MATCH", RedisArgument(searchNamespace + "*"), "COUNT", "1000"),
                                                      database: 0),
                  let parts = reply.elements, parts.count == 2 else { break }
            cursor = parts[0].string ?? "0"
            let keys = (parts[1].elements ?? []).compactMap(\.data)
            if !keys.isEmpty { _ = try? await session.send(RedisCommand("DEL", arguments: keys.map { RedisArgument($0) }), database: 0) }
        } while cursor != "0"
    }
}
#endif
