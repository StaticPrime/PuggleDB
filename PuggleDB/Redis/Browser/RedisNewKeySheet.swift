import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Key ▸ New Key… (⇧⌘K): a key of any type the server has, with its first value and an optional time to live. A
/// string's value; a hash's fields (each with its own time to live on Redis 7.4 and later); a list's elements; a set's
/// members; a sorted set's members and scores; a JSON document (checked as it's typed, or read from a file with
/// Upload…); a stream's first entry; a time series' retention, duplicate policy and labels; a vector set's elements; an
/// array's values; and the size of a Bloom or cuckoo filter, a count-min sketch, a top-k list or a t-digest. Types a
/// module adds are offered only when the server has them. Making it is refused when a key has the name already.
@MainActor
enum RedisNewKeySheet {
    static func show(browser: RedisBrowserModel, type: RedisKeyType = .hash) {
        guard browser.canChange else { return }
        let closer = SheetCloser()
        let state = RedisNewKeyState(browser: browser, type: type, closer: closer)
        if !state.types.contains(type) { state.type = .hash }
        let host = NSHostingController(rootView: RedisNewKeyView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "New Key"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 600, height: 520))
        sheet.minSize = NSSize(width: 520, height: 420)
        closer.window = sheet
        shownState = state
        if let window = browser.hostWindow { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// The sheet on screen, for the self-test and screenshots.
    private(set) static weak var shownState: RedisNewKeyState?
}

@MainActor
@Observable
final class RedisNewKeyState {
    let browser: RedisBrowserModel
    var type: RedisKeyType {
        didSet { problem = nil }
    }
    var name = ""
    var ttlText = ""
    var stringValue = ""
    var jsonText = "{\n    \n}"
    var streamID = "*"
    var arrayStart = "0"
    let hashRows: RedisRowsState
    let listRows = RedisRowsState(columns: [RedisRowsState.Column(title: "Element", placeholder: "value")])
    let setRows = RedisRowsState(columns: [RedisRowsState.Column(title: "Member", placeholder: "value")])
    let sortedSetRows = RedisRowsState(columns: [RedisRowsState.Column(title: "Member", placeholder: "value"),
                                                  RedisRowsState.Column(title: "Score", placeholder: "0", width: 110)])
    let streamRows = RedisRowsState(columns: [RedisRowsState.Column(title: "Field", placeholder: "name"), RedisRowsState.Column(title: "Value", placeholder: "value")])
    let vectorRows = RedisRowsState(columns: [RedisRowsState.Column(title: "Element", placeholder: "name"),
                                              RedisRowsState.Column(title: "Vector", placeholder: "0.1, 0.2, 0.3"),
                                              RedisRowsState.Column(title: "Attributes", placeholder: "{\"year\": 2026}", width: 150)])
    let arrayRows = RedisRowsState(columns: [RedisRowsState.Column(title: "Value", placeholder: "value")])

    // MARK: A time series' settings

    /// How long samples are kept, in `retentionUnit`s; empty for the server's setting.
    var retentionText = ""
    var retentionUnit = RedisTimeSeriesModel.TimeUnit.days
    /// What happens to a sample at a time that has one; nil for the server's setting.
    var duplicatePolicy: RedisTimeSeriesDuplicatePolicy?
    let labelRows = RedisRowsState(columns: [RedisRowsState.Column(title: "Label", placeholder: "room"),
                                             RedisRowsState.Column(title: "Value", placeholder: "kitchen")])

    // MARK: Probabilistic types' sizes

    /// How a count-min sketch is sized: by its counters, or by the error it may make.
    enum SketchSizing: String, CaseIterable, Identifiable {
        case dimensions, errorRate
        var id: Self { self }
    }

    var bloomErrorRate = "0.01"
    var bloomCapacity = "1000"
    var cuckooCapacity = "1000"
    var sketchSizing = SketchSizing.dimensions
    var sketchWidth = "2000"
    var sketchDepth = "5"
    var sketchErrorRate = "0.001"
    var sketchProbability = "0.01"
    var topKCount = "10"
    /// A top-k list's width, depth and decay: all three, or none for the server's.
    var topKWidth = ""
    var topKDepth = ""
    var topKDecay = ""
    /// A t-digest's compression; empty for the server's.
    var tDigestCompression = ""

    var problem: String?
    private(set) var isCreating = false
    /// Whether the key was made (and the sheet closed).
    private(set) var isFinished = false
    @ObservationIgnored let closer: SheetCloser

    init(browser: RedisBrowserModel, type: RedisKeyType, closer: SheetCloser) {
        self.browser = browser
        self.type = type
        self.closer = closer
        var hashColumns = [RedisRowsState.Column(title: "Field", placeholder: "name"), RedisRowsState.Column(title: "Value", placeholder: "value")]
        if browser.connection.capabilities.hashFieldExpiration { hashColumns.append(RedisRowsState.Column(title: "TTL (s)", placeholder: "none", width: 80)) }
        hashRows = RedisRowsState(columns: hashColumns)
        let prefix = browser.filter.pattern.isGlob ? Self.prefix(of: browser.filter.pattern.text) : ""
        name = prefix
    }

    /// The types the server can make, in the menu's order: time series and the probabilistic types only when it has
    /// them, like vector sets and arrays.
    var types: [RedisKeyType] {
        let capabilities = browser.connection.capabilities
        var types: [RedisKeyType] = [.string, .hash, .list, .set, .sortedSet]
        if capabilities.json { types.append(.json) }
        types.append(.stream)
        if capabilities.timeSeries { types.append(.timeSeries) }
        if capabilities.vectorSets { types.append(.vectorSet) }
        if browser.hasArrays { types.append(RedisTypeStyle.arrayType) }
        if capabilities.probabilistic { types += Self.probabilisticTypes }
        return types
    }

    /// The probabilistic types, which the menu lists apart.
    static let probabilisticTypes: [RedisKeyType] = [.bloomFilter, .cuckooFilter, .countMinSketch, .topK, .tDigest]

    /// A pattern's text up to its first wildcard, to start a new key's name with (“user:” for “user:*”).
    static func prefix(of pattern: String) -> String {
        String(pattern.prefix { $0 != "*" && $0 != "?" && $0 != "[" && $0 != "\\" })
    }

    /// Why the JSON text isn't JSON, as it's typed.
    var jsonProblem: String? {
        guard type == .json else { return nil }
        do {
            _ = try RedisJSONDocumentValue(parsing: jsonText)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Typed text as bytes: ASCII's escapes read back when ASCII is the window's format, else UTF-8.
    private func bytes(_ text: String) throws -> Data {
        if browser.format == .ascii {
            guard let data = try? RedisTextEscaping.asciiUnescape(text) else {
                throw RedisKeyError.invalidInput("“\(text)” has an escape ASCII doesn’t read.")
            }
            return data
        }
        return Data(text.utf8)
    }

    // MARK: Uploading JSON

    /// Upload…: reads a JSON file into the editor.
    func uploadJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .plainText]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a JSON file. Its text goes in the editor; nothing is saved until you click Add Key."
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    self?.problem = "“\(url.lastPathComponent)” isn’t UTF-8 text."
                    return
                }
                self?.jsonText = text
            } catch {
                self?.problem = error.localizedDescription
            }
        }
        if let window = closer.window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    // MARK: Making the key

    func create() {
        guard let session = browser.session else {
            problem = "The connection isn’t connected."
            return
        }
        guard let key = RedisKey(typed: name), !key.bytes.isEmpty else {
            problem = name.isEmpty ? "Enter a name for the key." : "The name has a backslash that isn’t \\xHH or \\\\. Write a backslash as \\\\."
            return
        }
        let ttlTrimmed = ttlText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "")
        var ttl: Int?
        if !ttlTrimmed.isEmpty {
            guard let seconds = Int(ttlTrimmed), seconds >= 1, seconds <= 2_147_483_647 else {
                problem = "A time to live is a number of seconds from 1 to 2,147,483,647. Leave it empty for a key that never expires."
                return
            }
            ttl = seconds
        }
        let database = browser.database
        let type = type
        isCreating = true
        problem = nil
        Task {
            defer { isCreating = false }
            do {
                let work = try makeWork(key: key, ttl: ttl)
                guard await browser.confirm(.edit, title: "Make the key “\(key.quotedForMessage)”?",
                                            message: "A new \(RedisTypeStyle.noun(type)) in db\(database).", action: "Add Key") else { return }
                let expiryError = try await work(session, database)
                browser.keyAppeared(key, type: type)
                if let expiryError {
                    browser.showNotice("Made “\(key.quotedForMessage)”, but its time to live couldn’t be set: \(expiryError.message)", isError: true)
                } else {
                    browser.showNotice("Made the \(RedisTypeStyle.noun(type)) “\(key.quotedForMessage)”.", isError: false)
                }
                isFinished = true
                closer.close()
            } catch {
                problem = browser.failureMessage(error)
            }
        }
    }

    /// What makes the key, checked first; it returns why the time to live couldn't be set, if it couldn't.
    private func makeWork(key: RedisKey, ttl: Int?) throws -> (any RedisSession, Int) async throws -> RedisError? {
        switch type {
        case .string, .hash, .list, .set, .sortedSet:
            let value: RedisNewKeyValue
            switch type {
            case .string:
                value = .string(try bytes(stringValue))
            case .hash:
                value = .hash(try hashRows.filledRows.map { row in
                    var ttl: RedisTTL?
                    if row.count > 2, let seconds = Int64(row[2].trimmingCharacters(in: .whitespaces)) { ttl = .expires(milliseconds: seconds * 1000) }
                    if row.count > 2, !row[2].trimmingCharacters(in: .whitespaces).isEmpty, ttl == nil {
                        throw RedisKeyError.invalidInput("A field’s time to live is a number of seconds from 1 to 2,147,483,647.")
                    }
                    return RedisHashField(field: try bytes(row[0]), value: try bytes(row[1]), ttl: ttl)
                })
            case .list:
                value = .list(try listRows.filledRows.map { try bytes($0[0]) })
            case .set:
                value = .set(try setRows.filledRows.map { try bytes($0[0]) })
            default:
                value = .sortedSet(try sortedSetRows.filledRows.map { row in
                    guard let member = RedisSortedSetMember(member: try bytes(row[0]), scoreText: row[1]) else {
                        throw RedisKeyError.invalidInput("“\(row[1])” isn’t a score. A score is a number, like 3, -1.5 or 2e10, or inf or -inf.")
                    }
                    return member
                })
            }
            let newKey = RedisNewKey(name: key, value: value, ttlSeconds: ttl.map(Int64.init))
            if let problem = newKey.problem { throw RedisKeyError.invalidInput(problem) }
            return { session, database in
                try await newKey.create(session: session, database: database)
                return nil
            }
        case .json:
            if let problem = jsonProblem { throw RedisKeyError.invalidInput(problem) }
            let text = jsonText
            return { session, database in
                try await RedisJSONDocuments(session: session, database: database).create(key, json: text, ttl: ttl).expiryError
            }
        case .stream:
            guard let id = RedisStreamNewID(streamID) else {
                throw RedisKeyError.invalidInput("“\(streamID)” isn’t an entry ID. Enter * to let Redis choose one, or milliseconds and a sequence number such as 1700000000000-0.")
            }
            let fields = try streamRows.filledRows.map { RedisStreamField(name: try bytes($0[0]), value: try bytes($0[1])) }
            guard !fields.isEmpty else { throw RedisKeyError.invalidInput("A stream’s first entry needs at least one field.") }
            return { session, database in
                try await RedisStreams(session: session, database: database).create(key, entries: [RedisStreamNewEntry(id: id, fields: fields)], ttl: ttl).expiryError
            }
        case .vectorSet:
            let elements = try vectorRows.filledRows.map { row in
                let attributes = row[2].trimmingCharacters(in: .whitespaces)
                return RedisVectorSetNewElement(name: try bytes(row[0]), vector: try RedisVectorSetVector(parsing: row[1]),
                                                attributes: attributes.isEmpty ? nil : attributes)
            }
            guard !elements.isEmpty else { throw RedisKeyError.invalidInput("A vector set needs at least one element.") }
            return { session, database in
                try await RedisVectorSets(session: session, database: database).create(key, elements: elements, ttl: ttl).expiryError
            }
        case RedisTypeStyle.arrayType:
            guard let start = UInt64(arrayStart.trimmingCharacters(in: .whitespaces)) else {
                throw RedisKeyError.invalidInput("The first index is a whole number, 0 or more.")
            }
            let values = try arrayRows.filledRows.map { try bytes($0[0]) }
            guard !values.isEmpty else { throw RedisKeyError.invalidInput("An array needs at least one value.") }
            return { session, database in
                try await RedisArrayKeys(session: session, database: database).create(key, values: values, from: start, ttl: ttl).expiryError
            }
        case .timeSeries:
            let settings = try timeSeriesSettings()
            return { session, database in
                try await RedisTimeSeries(session: session, database: database).create(key, settings: settings, ttl: ttl).expiryError
            }
        case .bloomFilter:
            let errorRate = try Self.fraction(bloomErrorRate, "The error rate")
            let capacity = try Self.size(bloomCapacity, "The capacity")
            return { session, database in
                try await RedisBloomFilters(session: session, database: database).create(key, errorRate: errorRate, capacity: capacity, ttl: ttl).expiryError
            }
        case .cuckooFilter:
            let capacity = try Self.size(cuckooCapacity, "The capacity")
            return { session, database in
                try await RedisCuckooFilters(session: session, database: database).create(key, capacity: capacity, ttl: ttl).expiryError
            }
        case .countMinSketch:
            switch sketchSizing {
            case .dimensions:
                let width = try Self.size(sketchWidth, "The width")
                let depth = try Self.size(sketchDepth, "The depth")
                return { session, database in
                    try await RedisCountMinSketches(session: session, database: database).create(key, width: width, depth: depth, ttl: ttl).expiryError
                }
            case .errorRate:
                let errorRate = try Self.fraction(sketchErrorRate, "The error rate")
                let probability = try Self.fraction(sketchProbability, "The probability")
                return { session, database in
                    try await RedisCountMinSketches(session: session, database: database).create(key, errorRate: errorRate, probability: probability, ttl: ttl)
                        .expiryError
                }
            }
        case .topK:
            let k = try Self.size(topKCount, "The number of items")
            let (width, depth, decay) = try topKTuning()
            return { session, database in
                try await RedisTopK(session: session, database: database).create(key, k: k, width: width, depth: depth, decay: decay, ttl: ttl).expiryError
            }
        case .tDigest:
            let text = tDigestCompression.trimmingCharacters(in: .whitespaces)
            let compression: Int64? = try text.isEmpty ? nil : Self.size(text, "The compression")
            return { session, database in
                try await RedisTDigests(session: session, database: database).create(key, compression: compression, ttl: ttl).expiryError
            }
        default:
            throw RedisKeyError.invalidInput("PuggleDB can’t make keys of this type.")
        }
    }

    /// The time series' settings as typed: the retention (left out when empty, for the server's), the duplicate policy
    /// and the labels.
    private func timeSeriesSettings() throws -> RedisTimeSeriesSettings {
        var settings = RedisTimeSeriesSettings(duplicatePolicy: duplicatePolicy)
        let retention = retentionText.trimmingCharacters(in: .whitespaces)
        if !retention.isEmpty {
            guard let count = RedisModuleInput.integer(retention), count >= 0 else {
                throw RedisKeyError.invalidInput("The retention is a whole number, 0 to keep samples forever. Leave it empty for the server’s setting.")
            }
            let (milliseconds, overflow) = count.multipliedReportingOverflow(by: retentionUnit.milliseconds)
            guard !overflow else { throw RedisKeyError.invalidInput("That retention is longer than a time series can keep. Choose a shorter one.") }
            settings.retentionMilliseconds = milliseconds
        }
        let labels = labelRows.filledRows.map {
            RedisTimeSeriesLabel(name: $0[0].trimmingCharacters(in: .whitespaces), value: $0[1].trimmingCharacters(in: .whitespaces))
        }
        if labels.contains(where: { $0.name.isEmpty }) { throw RedisKeyError.invalidInput("Every label needs a name.") }
        if let problem = RedisTimeSeriesModel.labelProblem(labels) { throw RedisKeyError.invalidInput(problem) }
        if !labels.isEmpty { settings.labels = labels }
        return settings
    }

    /// A top-k list's width, depth and decay as typed: all three, or none (nil) for the server's.
    private func topKTuning() throws -> (width: Int64?, depth: Int64?, decay: Double?) {
        let typed = [topKWidth, topKDepth, topKDecay].map { $0.trimmingCharacters(in: .whitespaces) }
        guard typed.contains(where: { !$0.isEmpty }) else { return (nil, nil, nil) }
        guard !typed.contains(where: \.isEmpty) else {
            throw RedisKeyError.invalidInput("Give the width, depth and decay together, or leave all three empty for the server’s.")
        }
        let width = try Self.size(typed[0], "The width")
        let depth = try Self.size(typed[1], "The depth")
        guard let decay = Double(typed[2]), decay > 0, decay <= 1 else {
            throw RedisKeyError.invalidInput("The decay is a number more than 0 and at most 1, such as 0.9.")
        }
        return (width, depth, decay)
    }

    /// A setting that's a share of 1 (an error rate, a probability), typed: more than 0 and less than 1.
    private static func fraction(_ text: String, _ name: String) throws -> Double {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value > 0, value < 1 else {
            throw RedisKeyError.invalidInput("\(name) is a number between 0 and 1, such as 0.01.")
        }
        return value
    }

    /// A size (a capacity, a width, a count), typed: a whole number, 1 or more.
    private static func size(_ text: String, _ name: String) throws -> Int64 {
        guard let value = RedisModuleInput.integer(text), value >= 1 else {
            throw RedisKeyError.invalidInput("\(name) is a whole number, 1 or more.")
        }
        return value
    }
}

private struct RedisNewKeyView: View {
    @Bindable var state: RedisNewKeyState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("New Key").font(.db(15, .semibold)).foregroundStyle(Theme.textPrimary)
                    Text("in db\(state.browser.database) of “\(state.browser.connection.name)”").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    if state.browser.connection.isProduction { RedisProductionCapsule() }
                }
                FieldRow("Type", width: 70) {
                    Picker("Type", selection: $state.type) {
                        let probabilistic = state.types.filter { RedisNewKeyState.probabilisticTypes.contains($0) }
                        ForEach(state.types.filter { !probabilistic.contains($0) }, id: \.rawValue) { typeItem($0) }
                        if !probabilistic.isEmpty {
                            Divider()
                            ForEach(probabilistic, id: \.rawValue) { typeItem($0) }
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                FieldRow("Name", width: 70) {
                    TextField("user:1001", text: $state.name)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(12))
                        .accessibilityLabel("Key name")
                }
                FieldRow("TTL", width: 70) {
                    HStack {
                        TextField("No limit", text: $state.ttlText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                            .accessibilityLabel("Time to live in seconds")
                        Text("seconds; leave it empty for a key that never expires").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .padding(20)
            Divider()
            valueSection
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                if let problem = state.problem {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger).accessibilityHidden(true)
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(3).textSelection(.enabled)
                }
                Spacer()
                if state.isCreating { ProgressView().controlSize(.small) }
                Button("Cancel") { state.closer.close() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Key") { state.create() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isCreating)
                    .help("Add Key (⌘Return)")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 520, minHeight: 420)
        .background(Theme.surface)
    }

    @ViewBuilder private var valueSection: some View {
        switch state.type {
        case .string:
            section("Value", note: "The string’s bytes, as typed. It may be empty.") {
                RedisTextEditor(text: $state.stringValue, accessibilityLabel: "Value")
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
            }
        case .hash:
            section("Fields", note: state.browser.connection.capabilities.hashFieldExpiration
                    ? "Each field may have its own time to live, in seconds." : "Redis can’t keep an empty hash: add at least one field.") {
                ScrollView { RedisRowsEditor(state: state.hashRows, addTitle: "Add Field") }
            }
        case .list:
            section("Elements", note: "In order, from the head. Redis can’t keep an empty list.") {
                ScrollView { RedisRowsEditor(state: state.listRows, addTitle: "Add Element") }
            }
        case .set:
            section("Members", note: "Each member once; repeats are kept once.") {
                ScrollView { RedisRowsEditor(state: state.setRows, addTitle: "Add Member") }
            }
        case .sortedSet:
            section("Members", note: "Each with a score: a number like 3, -1.5 or 2e10, or inf or -inf.") {
                ScrollView { RedisRowsEditor(state: state.sortedSetRows, addTitle: "Add Member") }
            }
        case .json:
            section("Document", note: state.jsonProblem ?? "Valid JSON.", noteIsProblem: state.jsonProblem != nil) {
                VStack(alignment: .trailing, spacing: 6) {
                    RedisTextEditor(text: $state.jsonText, accessibilityLabel: "JSON document")
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
                    Button("Upload…") { state.uploadJSON() }
                        .controlSize(.small)
                        .help("Read a JSON file into the editor")
                }
            }
        case .stream:
            section("First entry", note: "Its ID: * lets Redis choose one, or milliseconds and a sequence number (1700000000000-0).") {
                VStack(alignment: .leading, spacing: 8) {
                    FieldRow("Entry ID", width: 70) {
                        TextField("*", text: $state.streamID).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    }
                    ScrollView { RedisRowsEditor(state: state.streamRows, addTitle: "Add Field") }
                }
            }
        case .vectorSet:
            section("Elements", note: "Each with its vector (numbers separated by commas or spaces, all of the same length) and optional JSON attributes.") {
                ScrollView { RedisRowsEditor(state: state.vectorRows, addTitle: "Add Element") }
            }
        case RedisTypeStyle.arrayType:
            section("Values", note: "Stored at consecutive indexes from the first index.") {
                VStack(alignment: .leading, spacing: 8) {
                    FieldRow("First index", width: 70) {
                        TextField("0", text: $state.arrayStart).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                    }
                    ScrollView { RedisRowsEditor(state: state.arrayRows, addTitle: "Add Value") }
                }
            }
        case .timeSeries:
            section("Series", note: "Samples are added once it’s made.") {
                VStack(alignment: .leading, spacing: 8) {
                    FieldRow("Retention", width: 90) {
                        HStack(spacing: 6) {
                            TextField("Default", text: $state.retentionText)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)
                                .accessibilityLabel("Retention")
                            Picker("Unit", selection: $state.retentionUnit) {
                                ForEach(RedisTimeSeriesModel.TimeUnit.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .accessibilityLabel("Retention unit")
                            hint("how long samples are kept; 0 keeps them forever")
                        }
                    }
                    FieldRow("Duplicates", width: 90) {
                        HStack(spacing: 6) {
                            Picker("Duplicates", selection: $state.duplicatePolicy) {
                                Text("Do as the server says").tag(RedisTimeSeriesDuplicatePolicy?.none)
                                Divider()
                                ForEach(RedisTimeSeriesDuplicatePolicy.allCases, id: \.self) { policy in
                                    Text(RedisTimeSeriesModel.name(of: policy)).tag(Optional(policy))
                                }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .accessibilityLabel("Duplicate policy")
                            hint("when a sample comes for a time that has one")
                        }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            RedisRowsEditor(state: state.labelRows, addTitle: "Add Label")
                            hint("TS.MRANGE, TS.MGET and TS.QUERYINDEX find series by their labels.")
                        }
                    }
                }
            }
        case .bloomFilter:
            section("Size", note: "It answers “probably there” or “certainly not”.") {
                VStack(alignment: .leading, spacing: 8) {
                    numberRow("Error rate", text: $state.bloomErrorRate, placeholder: "0.01", hint: "how often “probably there” is wrong, between 0 and 1")
                    numberRow("Capacity", text: $state.bloomCapacity, placeholder: "1000", hint: "items it holds before Redis makes it bigger")
                }
            }
        case .cuckooFilter:
            section("Size", note: "Like a Bloom filter, and items can be deleted from it.") {
                numberRow("Capacity", text: $state.cuckooCapacity, placeholder: "1000", hint: "items it holds before Redis makes it bigger")
            }
        case .countMinSketch:
            section("Size", note: "It counts how often items come: sometimes too often, never too seldom.") {
                VStack(alignment: .leading, spacing: 8) {
                    FieldRow("Size by", width: 90) {
                        Picker("Size by", selection: $state.sketchSizing) {
                            Text("Width and Depth").tag(RedisNewKeyState.SketchSizing.dimensions)
                            Text("Error Rate").tag(RedisNewKeyState.SketchSizing.errorRate)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    switch state.sketchSizing {
                    case .dimensions:
                        numberRow("Width", text: $state.sketchWidth, placeholder: "2000", hint: "counters in each row")
                        numberRow("Depth", text: $state.sketchDepth, placeholder: "5", hint: "rows of counters; more make a wrong count rarer")
                    case .errorRate:
                        numberRow("Error rate", text: $state.sketchErrorRate, placeholder: "0.001", hint: "how far a count may overshoot, as a share of all counts")
                        numberRow("Probability", text: $state.sketchProbability, placeholder: "0.01", hint: "the chance a count overshoots by more")
                    }
                }
            }
        case .topK:
            section("Size", note: "Leave width, depth and decay empty for the server’s, or give all three.") {
                VStack(alignment: .leading, spacing: 8) {
                    numberRow("Items", text: $state.topKCount, placeholder: "10", hint: "how many of the most frequent items it keeps (k)")
                    numberRow("Width", text: $state.topKWidth, placeholder: "8", hint: "counters in each row")
                    numberRow("Depth", text: $state.topKDepth, placeholder: "7", hint: "rows of counters")
                    numberRow("Decay", text: $state.topKDecay, placeholder: "0.9", hint: "how fast old counts fade, more than 0 and at most 1")
                }
            }
        case .tDigest:
            section("Size", note: "It estimates percentiles of the values added to it.") {
                numberRow("Compression", text: $state.tDigestCompression, placeholder: "100",
                          hint: "more keeps more detail and takes more room; leave it empty for the server’s")
            }
        default:
            EmptyView()
        }
    }

    /// A type in the Type menu, with its color.
    private func typeItem(_ type: RedisKeyType) -> some View {
        Label {
            Text(type.displayName)
        } icon: {
            Image(nsImage: RedisTypeStyle.dot(type))
        }
        .tag(type)
    }

    /// A number's field, with what it means beside it.
    private func numberRow(_ label: String, text: Binding<String>, placeholder: String, hint explanation: String) -> some View {
        FieldRow(label, width: 90) {
            HStack(spacing: 8) {
                TextField(placeholder, text: text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 110)
                    .accessibilityLabel(label)
                hint(explanation)
            }
        }
    }

    /// A field's explanation, in small secondary text.
    private func hint(_ text: String) -> some View {
        Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
    }

    private func section<Content: View>(_ title: String, note: String, noteIsProblem: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary)
                Text(note).font(.db(11.5)).foregroundStyle(noteIsProblem ? Theme.danger : Theme.textSecondary).lineLimit(2)
            }
            content()
        }
    }
}
