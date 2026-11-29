#if DEBUG
import AppKit
import PuggleDBKit

/// The module types' editors against a real `redis:8` (the Redis self-test, see SelfTest+Redis.swift), which has every
/// type built in: each check makes keys named `puggledb:selftest:module:…` in a database of its own, opens them in their
/// editor, edits them and checks the server, then deletes them. Check names start with "redis module types: ".
extension SelfTest {
    static func checkModuleTypesLive(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        guard let session = connection.session else { return }
        let database = connection.isCluster ? 0 : moduleScratchDatabase
        let prefix = "puggledb:selftest:module:"
        let names = ["stream", "json", "ts", "ts:hourly", "bloom", "cuckoo", "cms", "topk", "tdigest", "vectors", "array", "graph"].map { prefix + $0 }
        for name in names { await moduleSend(connection, database, ["DEL", name]) }
        let log = RedisModuleTypesLog()
        func context(_ name: String, _ type: RedisKeyType) -> RedisKeyContext {
            moduleContext(connection, database: database, key: prefix + name, type: type, log: log, window: controller.window)
        }

        await checkLiveStream(connection, database, context("stream", .stream), log)
        await checkLiveJSON(connection, database, context("json", .json), log)
        await checkLiveTimeSeries(session, connection, database, context("ts", .timeSeries), log)
        await checkLiveProbabilistic(session, database, prefix, log, context)
        await checkLiveVectorSet(session, database, context("vectors", .vectorSet), log)
        await checkLiveArray(session, database, context("array", RedisModuleTypeEditor.arrayType), log)

        // A graph key's view, on a server without the graph module, says so.
        let graph = RedisGraphModel(context: context("graph", .graph))
        await graph.reload()
        check("redis module types: a graph key on a server without the graph module says the server doesn’t have it",
              graph.phase == .unavailable(RedisGraphKeyError.unavailable.localizedDescription), "\(graph.phase)")

        for name in names { await moduleSend(connection, database, ["DEL", name]) }
    }

    // MARK: Streams and JSON

    private static func checkLiveStream(_ connection: RedisOpenConnection, _ database: Int, _ context: RedisKeyContext, _ log: RedisModuleTypesLog) async {
        let key = context.key.text
        for index in 1...3 { await moduleSend(connection, database, ["XADD", key, "\(index)-0", "event", "e\(index)", "tag", "a", "tag", "b"]) }
        await moduleSend(connection, database, ["XGROUP", "CREATE", key, "workers", "0"])
        await moduleSend(connection, database, ["XREADGROUP", "GROUP", "workers", "w1", "COUNT", "2", "STREAMS", key, ">"])
        let model = RedisStreamModel(context: context)
        await model.reload()
        check("redis module types: a real stream opens, a repeated field name getting a column for each time", model.phase == .ready
              && model.entries.count == 3 && model.columns.map { "\(RedisKey($0.name).text)\($0.occurrence)" } == ["event0", "tag0", "tag1"]
              && model.title(of: model.columns[2]) == "tag (2)", "\(model.columns)")
        let state = RedisStreamAddEntryState(model: model)
        state.idText = "2-5"
        check("redis module types: a real stream refuses an ID before its last one before sending it", state.problem?.contains("3-0") == true, state.problem ?? "")
        state.idText = "4-*"
        state.rows = [RedisStreamAddEntryState.Row(name: "event", value: "e4")]
        let added = await state.save()
        check("redis module types: an entry with an ID of milliseconds and an automatic sequence is added", added && model.entries.first?.id == RedisStreamID(milliseconds: 4),
              model.notice?.text ?? "")
        await model.show(.groups)
        if let group = model.groups.first { await model.selectGroup(group.name) }
        await model.showGroupPane(.pending)
        let pending = model.pending.map(\.id)
        let claimed = await model.claim(Array(pending.prefix(1)), to: Data("w2".utf8), minimumIdle: 0)
        check("redis module types: a real stream’s pending entry is claimed for a new consumer", claimed && pending.count == 2
              && model.consumers.map { RedisKey($0.name).text } == ["w1", "w2"], "\(model.consumers.map { RedisKey($0.name).text })")
        await model.acknowledge(pending)
        check("redis module types: a real stream’s pending entries are acknowledged", model.pending.isEmpty && model.group?.pendingCount == 0)
        await model.show(.entries)
        await model.trim(RedisStreamTrim(.maximumLength(0)))
        check("redis module types: a stream trimmed to nothing stays, empty", model.phase == .ready && model.info?.length == 0 && model.entries.isEmpty
              && log.changes.last == .valueChanged)
    }

    private static func checkLiveJSON(_ connection: RedisOpenConnection, _ database: Int, _ context: RedisKeyContext, _ log: RedisModuleTypesLog) async {
        let many = (0..<1200).map(String.init).joined(separator: ",")
        await moduleSend(connection, database, ["JSON.SET", context.key.text, "$", "{\"id\": 18446744073709551615, \"many\": [\(many)], \"nested\": {\"a\": {\"b\": [true, null]}}}"])
        let model = RedisJSONModel(context: context)
        await model.reload()
        let root = RedisJSONPath.root, manyPath = root.appending(member: "many")
        check("redis module types: a real JSON document over 1 KB loads a level at a time, an unsigned 64-bit number kept",
              model.isLazy && model.nodes[root.appending(member: "id")]?.value == .number("18446744073709551615") && model.nodes[manyPath]?.length == 1200,
              "\(model.phase), lazy \(model.isLazy)")
        await model.expand(manyPath)
        let first = model.nodes[manyPath]?.children?.count
        let more = model.rows.contains { if case .more(manyPath, 700) = $0.kind { true } else { false } }
        await model.loadMoreChildren(of: manyPath)
        await model.loadMoreChildren(of: manyPath)
        check("redis module types: a container of 1,200 items opens 500 at a time, with Show More",
              first == 500 && more && model.nodes[manyPath]?.children?.count == 1200 && model.nodes[manyPath.appending(index: 1199)]?.value == .number("1199"),
              "\(first ?? -1), then \(model.nodes[manyPath]?.children?.count ?? -1)")
        let nested = root.appending(member: "nested").appending(member: "a").appending(member: "b")
        await model.expand(root.appending(member: "nested"))
        await model.expand(root.appending(member: "nested").appending(member: "a"))
        await model.setValue(at: nested.appending(index: 1), json: "12345678901234567890")
        check("redis module types: a big integer is written and read back exactly", model.nodes[nested.appending(index: 1)]?.value == .number("12345678901234567890"),
              "\(String(describing: model.nodes[nested.appending(index: 1)]?.value))")
        await model.delete(.root)
        check("redis module types: deleting a real document’s root deletes the key", model.phase == .missing && log.changes.last == .deleted)
    }

    // MARK: Time series

    private static func checkLiveTimeSeries(_ session: any RedisSession, _ connection: RedisOpenConnection, _ database: Int, _ context: RedisKeyContext,
                                            _ log: RedisModuleTypesLog) async {
        let series = RedisTimeSeries(session: session, database: database)
        let start: Int64 = 1_795_780_800_000
        do {
            _ = try await series.create(context.key, settings: RedisTimeSeriesSettings(labels: [RedisTimeSeriesLabel(name: "sensor", value: "selftest")]))
            for minute in 0..<120 { try await series.add(to: context.key, at: .milliseconds(start + Int64(minute) * 60_000), value: Double(minute % 30) + 0.5) }
        } catch {
            check("redis module types: a time series is made for the checks", false, OpenConnection.message(error))
            return
        }
        let model = RedisTimeSeriesModel(context: context)
        await model.reload()
        check("redis module types: a time series opens with its summary, chart and samples", model.phase == .ready && model.info?.totalSamples == 120
              && model.points.count == 120 && model.samples.count == 120 && model.samples.first?.timestamp == start + 119 * 60_000
              && model.facts.contains { $0.label == "Labels" && $0.value == "sensor=selftest" }, "\(model.phase)")
        model.aggregation = .average
        model.bucketText = "10"
        model.bucketUnit = .minutes
        await model.applyRange()
        check("redis module types: a time series aggregates into buckets", model.points.count == 12 && model.points.first?.value == 5.0,
              "\(model.points.count), \(model.points.first?.value ?? -1)")
        model.aggregation = nil
        await model.zoom(to: (start + 30 * 60_000)...(start + 39 * 60_000))
        check("redis module types: zooming shows that part of the range", model.points.count == 10 && model.points.first?.timestamp == start + 30 * 60_000)
        await model.resetZoom()
        model.span = .hour
        await model.applyRange()
        check("redis module types: the last hour is counted back from the last sample", model.points.count == 61, "\(model.points.count)")
        model.span = .all
        await model.applyRange()

        let add = RedisTimeSeriesAddSampleState(model: model)
        add.isNow = false
        add.date = Date(timeIntervalSince1970: Double(start / 1000 + 120 * 60))
        add.valueText = "99.25"
        let added = await add.save()
        check("redis module types: Add Sample adds a sample at a time", added && model.info?.totalSamples == 121 && model.samples.first?.text == "99.25",
              model.notice?.text ?? "")
        let deleted = await model.deleteSamples(from: start, to: start + 9 * 60_000)
        check("redis module types: Delete Range deletes the samples in it", deleted && model.info?.totalSamples == 111 && log.asked.last == .delete)

        let settings = RedisTimeSeriesSettingsState(model: model)
        settings.retentionText = "7"
        settings.retentionUnit = .days
        settings.labels.append(RedisTimeSeriesSettingsState.Label(name: "room", value: "kennel"))
        let altered = await settings.save()
        check("redis module types: Settings changes the retention and the labels", altered && model.info?.retentionMilliseconds == 604_800_000
              && model.info?.labels.map(\.name) == ["sensor", "room"], "\(model.info?.labels ?? [])")

        let rule = RedisTimeSeriesRuleState(model: model)
        let made = await rule.save()
        let destination = context.key.text + ":hourly"
        check("redis module types: New Rule makes the destination series and the rule", made
              && model.info?.rules.first?.destination.text == destination && model.info?.rules.first?.aggregation == .average, model.notice?.text ?? "")
        if database != 0 {
            // Redis 8.12 drops a series' rules when a sample replaces another outside database 0; the editor says so.
            let replaced = await model.addSample(at: .milliseconds(start + 60 * 60_000), value: 1, onDuplicate: .last)
            let dropped = model.info?.rules.isEmpty == true
            check("redis module types: when a replaced sample drops the rules, the editor says so",
                  replaced && (!dropped || model.notice?.text.contains("dropped the series’ compaction rules") == true), model.notice?.text ?? "")
            if dropped { _ = await model.createRule(to: RedisKey(destination), aggregation: .average, bucketMilliseconds: 3_600_000, createDestination: false) }
        }
        if let first = model.info?.rules.first {
            await model.deleteRule(first)
            check("redis module types: removing a rule leaves the series without it", model.info?.rules.isEmpty == true)
        }
        log.answer = false
        let declined = await model.addSample(at: .now, value: 1, onDuplicate: nil)
        log.answer = true
        check("redis module types: a sample the confirmation declines isn’t added", !declined && log.asked.last == .edit)
    }

    // MARK: Probabilistic types

    private static func checkLiveProbabilistic(_ session: any RedisSession, _ database: Int, _ prefix: String, _ log: RedisModuleTypesLog,
                                               _ context: (String, RedisKeyType) -> RedisKeyContext) async {
        do {
            _ = try await RedisBloomFilters(session: session, database: database).create(RedisKey(prefix + "bloom"), errorRate: 0.01, capacity: 1000)
            _ = try await RedisCuckooFilters(session: session, database: database).create(RedisKey(prefix + "cuckoo"), capacity: 1000)
            _ = try await RedisCountMinSketches(session: session, database: database).create(RedisKey(prefix + "cms"), width: 2000, depth: 5)
            _ = try await RedisTopK(session: session, database: database).create(RedisKey(prefix + "topk"), k: 3)
            _ = try await RedisTDigests(session: session, database: database).create(RedisKey(prefix + "tdigest"))
        } catch {
            check("redis module types: the probabilistic keys are made for the checks", false, OpenConnection.message(error))
            return
        }
        func run(_ model: RedisProbabilisticModel, _ action: RedisProbabilisticModel.Action, _ input: String) async -> [String] {
            model.action = action
            model.input = input
            await model.run()
            return model.answers.map(\.answer)
        }

        let bloom = RedisProbabilisticModel(context: context("bloom", .bloomFilter))
        await bloom.reload()
        let addedToBloom = await run(bloom, .add, "otis\nbiscuit")
        let checkedBloom = await run(bloom, .check, "otis\nnot-a-pug")
        check("redis module types: a Bloom filter adds and checks items, its no certain", bloom.phase == .ready && addedToBloom == ["Added", "Added"]
              && checkedBloom == ["Probably added", "Not added (certain)"] && bloom.bloom?.itemCount == 2
              && bloom.facts.contains { $0.label == "Capacity" && $0.value == "1,000" }, "\(addedToBloom) \(checkedBloom)")

        let cuckoo = RedisProbabilisticModel(context: context("cuckoo", .cuckooFilter))
        await cuckoo.reload()
        _ = await run(cuckoo, .add, "otis\notis")
        let checkedCuckoo = await run(cuckoo, .check, "otis")
        let deletedCuckoo = await run(cuckoo, .delete, "otis\nnobody")
        check("redis module types: a cuckoo filter counts copies and deletes one at a time",
              checkedCuckoo == ["Probably added, about 2 copies"] && deletedCuckoo == ["Deleted one copy", "Not found"] && cuckoo.cuckoo?.deletedCount == 1,
              "\(checkedCuckoo) \(deletedCuckoo)")

        let sketch = RedisProbabilisticModel(context: context("cms", .countMinSketch))
        await sketch.reload()
        let counted = await run(sketch, .increment, "otis 3\nbiscuit 1")
        let estimated = await run(sketch, .check, "otis")
        sketch.action = .increment
        sketch.input = "otis three"
        check("redis module types: a count-min sketch adds to counts and estimates them", counted == ["About 3 now", "About 1 now"]
              && estimated == ["About 3 (never fewer)"] && sketch.countMin?.count == 4 && sketch.inputProblem != nil, "\(counted) \(estimated)")

        let topK = RedisProbabilisticModel(context: context("topk", .topK))
        await topK.reload()
        _ = await run(topK, .add, "otis\notis\nbiscuit")
        _ = await run(topK, .increment, "mochi 5")
        let inTop = await run(topK, .check, "mochi\nnobody")
        check("redis module types: a top-k list keeps its items with counts, most frequent first",
              topK.topItems.first.map { topK.shownItem($0) } == "mochi" && topK.topItems.first?.count == 5 && topK.topItems.count == 3
              && inTop == ["Among the top items", "Not among the top items"] && topK.action == .check, "\(topK.topItems.map { topK.shownItem($0) })")

        let digest = RedisProbabilisticModel(context: context("tdigest", .tDigest))
        await digest.reload()
        _ = await run(digest, .add, (1...100).map(String.init).joined(separator: " "))
        let quantiles = await run(digest, .quantiles, "0.5")
        let fractions = await run(digest, .cumulative, "50")
        let ranks = await run(digest, .ranks, "50 0.5")
        digest.action = .quantiles
        digest.input = "1.5"
        check("redis module types: a t-digest estimates quantiles, fractions and ranks, with its smallest and largest",
              digest.tDigestRange.minimum == 1 && digest.tDigestRange.maximum == 100 && quantiles.first?.hasPrefix("About 5") == true
              && (fractions.first?.hasPrefix("0.4") == true || fractions.first?.hasPrefix("0.5") == true),
              "\(quantiles) \(fractions) \(ranks)")
        check("redis module types: a t-digest’s ranks read as sentences, and a quantile over 1 is refused",
              ranks.count == 2 && ranks[0].hasPrefix("Rank ") && ranks[1] == "Below the smallest value" && digest.inputProblem == "Quantiles are fractions from 0 to 1.",
              "\(ranks)")
    }

    // MARK: Vector sets

    private static func checkLiveVectorSet(_ session: any RedisSession, _ database: Int, _ context: RedisKeyContext, _ log: RedisModuleTypesLog) async {
        do {
            _ = try await RedisVectorSets(session: session, database: database).create(context.key, elements: [
                RedisVectorSetNewElement(name: Data("otis".utf8), vector: .values([1, 0, 0]), attributes: "{\"breed\": \"pug\", \"age\": 3}"),
                RedisVectorSetNewElement(name: Data("biscuit".utf8), vector: .values([0.9, 0.1, 0]), attributes: "{\"breed\": \"pug\", \"age\": 7}"),
                RedisVectorSetNewElement(name: Data("rex".utf8), vector: .values([0, 0, 1]), attributes: "{\"breed\": \"beagle\", \"age\": 2}"),
            ])
        } catch {
            check("redis module types: a vector set is made for the checks", false, OpenConnection.message(error))
            return
        }
        let model = RedisVectorSetModel(context: context)
        await model.reload()
        check("redis module types: a vector set opens with its summary and its elements in order", model.phase == .ready && model.info?.size == 3
              && model.info?.dimension == 3 && model.elements.map { model.shownName($0.name) } == ["biscuit", "otis", "rex"] && !model.isSample,
              "\(model.elements.map { model.shownName($0.name) })")
        model.selection = [Data("otis".utf8)]
        await model.selectionChanged()
        check("redis module types: an element shows its vector and attributes", model.vector?.count == 3 && (model.vector?[0] ?? 0) > 0.9
              && model.attributesDraft.contains("\"breed\": \"pug\""), model.vectorText)
        model.attributesDraft = "{\"breed\": \"pug\", \"age\": 4}"
        await model.saveAttributes()
        let stored = try? await RedisVectorSets(session: session, database: database).attributes(of: Data("otis".utf8), in: context.key)
        check("redis module types: an element’s attributes are edited as JSON", stored.map { String(decoding: $0, as: UTF8.self) } == "{\"breed\":\"pug\",\"age\":4}")
        model.attributesDraft = "[1, 2]"
        check("redis module types: attributes that aren’t a JSON object are refused", model.attributesProblem != nil)
        model.revertAttributes()

        await model.findSimilar(to: Data("otis".utf8))
        check("redis module types: Find Similar lists elements by similarity, the element itself first",
              model.pane == .search && model.matches?.first.map { model.shownName($0.element) } == "otis" && model.matches?.count == 3
              && (model.matches?.first?.score ?? 0) > 0.99 && model.matches?.first?.attributes != nil, "\(model.matches ?? [])")
        model.searchMode = .vector
        model.searchVector = "[0, 0.1, 0.9]"
        model.searchFilter = ".breed == \"pug\""
        await model.search()
        check("redis module types: a pasted vector and a filter narrow the search", model.matches?.count == 2
              && model.matches?.allSatisfy { model.shownName($0.element) != "rex" } == true, "\(model.matches ?? [])")
        model.searchVector = "1, 2"
        check("redis module types: a vector of the wrong size is refused with a sentence", model.searchProblem?.contains("dimensions") == true)

        let add = RedisVectorSetAddState(model: model)
        add.name = "mochi"
        add.vectorText = "0.5 0.5 0"
        add.attributesText = "{\"breed\": \"pug\"}"
        let added = await add.save()
        check("redis module types: Add Element adds an element stored the set’s way", added && model.info?.size == 4 && model.detailName == Data("mochi".utf8)
              && model.info?.quantization == .int8, model.notice?.text ?? "")
        add.vectorText = "1 2 3 4"
        check("redis module types: Add Element refuses a vector of another dimension", add.problem?.contains("dimensions") == true)
        let all = model.elements.map(\.name)
        await model.remove(all)
        check("redis module types: removing the last elements deletes the key and tells the Browser", model.phase == .missing && log.changes.last == .deleted)
    }

    // MARK: Arrays

    private static func checkLiveArray(_ session: any RedisSession, _ database: Int, _ context: RedisKeyContext, _ log: RedisModuleTypesLog) async {
        let arrays = RedisArrayKeys(session: session, database: database)
        guard await arrays.isAvailable() else {
            let model = RedisArrayModel(context: context)
            await model.reload()
            check("redis module types: on a server without arrays, an array key says so",
                  model.phase == .unavailable(RedisArrayKeyError.unavailable.localizedDescription), "\(model.phase)")
            return
        }
        do {
            _ = try await arrays.create(context.key, values: ["10", "20", "30"].map { Data($0.utf8) })
        } catch {
            check("redis module types: an array is made for the checks", false, OpenConnection.message(error))
            return
        }
        let model = RedisArrayModel(context: context)
        await model.reload()
        check("redis module types: an array opens with its length, count and values", model.phase == .ready && model.length == 3 && model.count == 3
              && model.slots.map { $0.value.map { String(decoding: $0, as: UTF8.self) } } == ["10", "20", "30"] && model.endText == "2", "\(model.phase)")
        let set = RedisArrayValuesState(model: model, mode: .set, index: 10)
        set.text = "x\ny"
        let wrote = await set.save()
        model.endText = "11"
        await model.showRange()
        check("redis module types: Set writes values from an index, and a range shows the empty slots between",
              wrote && model.length == 12 && model.count == 5 && model.slots.count == 12 && model.slots[5].value == nil, "\(model.length), \(model.count)")
        model.showsEmpty = false
        await model.showRange()
        check("redis module types: a range can show only the filled slots", model.slots.map(\.index) == [0, 1, 2, 10, 11])
        model.showsEmpty = true
        model.endText = "2000000"
        check("redis module types: a range with its empty slots is capped at 1,000,000 indexes, saying so",
              model.rangeProblem?.contains("1,000,000") == true, model.rangeProblem ?? "")
        model.endText = "11"
        await model.showRange()

        model.conditions = [RedisArrayModel.Condition(test: .contains, text: "0")]
        await model.search()
        check("redis module types: an array’s values are searched", model.searchResults?.map(\.index) == [0, 1, 2], "\(model.searchResults ?? [])")
        model.aggregateStartText = "0"
        model.aggregateEndText = "2"
        model.operation = .sum
        await model.aggregate()
        check("redis module types: an array’s values are aggregated", model.aggregateResult == .some("60"), "\(String(describing: model.aggregateResult))")

        let append = RedisArrayValuesState(model: model, mode: .append, index: model.length)
        append.text = "z"
        let appended = await append.save()
        check("redis module types: Add puts a value after the array’s last, selected", appended && model.length == 13 && model.selection == [12])
        let edit = RedisArrayValuesState(model: model, mode: .edit, index: 0)
        check("redis module types: Edit Value starts from the value", edit.text == "10")
        edit.text = "11"
        _ = await edit.save()
        check("redis module types: Edit Value replaces the value", model.slots.first?.value == Data("11".utf8))
        await model.delete([1, 2])
        check("redis module types: deleting values empties their slots", model.count == 4 && log.asked.last == .delete)
        await model.deleteRange(0...20)
        check("redis module types: deleting the last values deletes the key and tells the Browser", model.phase == .missing && log.changes.last == .deleted)
    }
}
#endif
