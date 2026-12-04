import Foundation

// MARK: Live data

/// What one reading of a session’s events found.
public struct SQLServerXEReading: Hashable, Sendable {
    /// The events new since the last reading, oldest first.
    public var events: [SQLServerXEEvent]
    /// The ring buffer’s XML reached the server’s 4 MB limit, so its oldest events were left out of it.
    public var isTruncated: Bool
    /// Events the session dropped since it started, because its buffers were full; nil when the server doesn’t say.
    public var droppedEvents: Int?
    /// The session runs. A stopped session’s ring buffer is gone; its event files stay readable.
    public var isRunning: Bool

    public init(events: [SQLServerXEEvent] = [], isTruncated: Bool = false, droppedEvents: Int? = nil, isRunning: Bool = true) {
        self.events = events
        self.isTruncated = isTruncated
        self.droppedEvents = droppedEvents
        self.isRunning = isRunning
    }
}

/// Watches a session’s events live by polling its target, as there’s no stream of them a Mac client can read: a ring
/// buffer is read whole each time and only events not seen before are kept (by the session’s `event_sequence` when
/// events carry it, else by their contents); event files are read on from where the last reading stopped. Read every
/// second or two.
public final class SQLServerXELiveReader: Sendable {
    /// Where the events are read from.
    public enum Source: Hashable, Sendable {
        case ringBuffer
        /// Event files matching a pattern: `/var/opt/mssql/log/slow*.xel`, or a blob URL’s in Azure.
        case eventFile(pattern: String)
    }

    /// The session watched.
    public let sessionName: String
    /// Where the session lives.
    public let scope: SQLServerXEScope
    /// The database a database’s session belongs to (Azure SQL Database), whose connections read it; nil for the
    /// session’s own database, and for the server’s sessions.
    public let database: String?
    /// Where its events are read from.
    public let source: Source
    /// The first reading of event files keeps at most this many of the newest events.
    public let initialLimit: Int
    private let state = LockedValue(State())

    private struct State {
        var lastSequence: Int64?
        var lastKeys: [String: Int] = [:]
        var lastFile: String?
        var lastOffset: Int64?
        var counter = 0
    }

    public init(sessionName: String, scope: SQLServerXEScope = .server, database: String? = nil, source: Source = .ringBuffer, initialLimit: Int = 1000) {
        self.sessionName = sessionName
        self.scope = scope
        self.database = database
        self.source = source
        self.initialLimit = max(initialLimit, 1)
    }

    /// The events since the last reading (on the first, what the target holds), read on a pooled connection to the
    /// session’s database (`SQLServerXESessions.place`).
    public func read(session: any SQLServerSession) async throws -> SQLServerXEReading {
        let database = SQLServerXESessions.place(scope, database, session: session)
        return try await AdminDataFailure.explaining("read the session’s events", permission: "allowed VIEW SERVER STATE") {
            try await reading { sql in
                try await session.execute(sql, parameters: [], in: database, options: RelationalExecuteOptions(timeout: .seconds(60)))
            }
        }
    }

    /// The events since the last reading, read on a connection the caller keeps (the Query Profiler leaves its own
    /// connection’s statements out of what it collects).
    public func read(on connection: any RelationalConnection) async throws -> SQLServerXEReading {
        try await reading { sql in
            try await connection.execute(sql, parameters: [], options: RelationalExecuteOptions(timeout: .seconds(60)))
        }
    }

    /// One reading through `execute`. An event file read on from a file that has rolled over since is read again from
    /// its newest events.
    private func reading(_ execute: (String) async throws -> [RelationalResult]) async throws -> SQLServerXEReading {
        do {
            return take(try await execute(readingSQL()))
        } catch let error as any RelationalServerError where !error.isTimeout && state.value.lastFile != nil {
            state.withLock { $0.lastFile = nil; $0.lastOffset = nil }
            return take(try await execute(readingSQL()))
        }
    }

    /// Forgets what was read, so the next reading starts over.
    public func reset() {
        state.set(State())
    }

    /// The pattern that matches all of an event file target’s files, from its file name (`…/slow.xel`) or a file the
    /// server wrote (`…/slow_0_134404567938790000.xel`): `…/slow*.xel`.
    public static func filePattern(fromFileName name: String) -> String {
        var base = name
        if base.lowercased().hasSuffix(".xel") { base.removeLast(4) }
        let parts = base.split(separator: "_", omittingEmptySubsequences: false)
        if parts.count >= 3, parts[parts.count - 1].allSatisfy(\.isNumber), parts[parts.count - 2].allSatisfy(\.isNumber),
           !parts[parts.count - 1].isEmpty, !parts[parts.count - 2].isEmpty {
            base = parts.dropLast(2).joined(separator: "_")
        }
        return base + "*.xel"
    }

    // MARK: Pieces

    func readingSQL() -> String {
        let views = SQLServerXESessions.Views(scope)
        let name = AdminDataSQL.literal(sessionName)
        switch source {
        case .ringBuffer:
            return """
                SELECT CONVERT(nvarchar(max), t.target_data) AS target_data, s.dropped_event_count
                FROM \(views.running) AS s JOIN \(views.runningTargets) AS t ON t.event_session_address = s.address
                WHERE s.name = \(name) AND t.target_name = N'ring_buffer';
                """
        case .eventFile(let pattern):
            let position = state.value
            let read: String
            if let file = position.lastFile, let offset = position.lastOffset {
                read = "SELECT object_name, CONVERT(nvarchar(max), event_data) AS event_data, file_name, file_offset\n"
                    + "FROM sys.fn_xe_file_target_read_file(\(AdminDataSQL.literal(pattern)), NULL, \(AdminDataSQL.literal(file)), \(offset));"
            } else {
                read = "SELECT TOP (\(initialLimit)) object_name, CONVERT(nvarchar(max), event_data) AS event_data, file_name, file_offset\n"
                    + "FROM sys.fn_xe_file_target_read_file(\(AdminDataSQL.literal(pattern)), NULL, NULL, NULL)\nORDER BY file_name DESC, file_offset DESC;"
            }
            return "SELECT COUNT(*) AS running, MAX(dropped_event_count) AS dropped_event_count FROM \(views.running) WHERE name = \(name);\n" + read
        }
    }

    private func take(_ results: [RelationalResult]) -> SQLServerXEReading {
        switch source {
        case .ringBuffer:
            guard let row = results.last.flatMap({ AdminDataRows($0).all.first }), let xml = row.text("target_data") else {
                return SQLServerXEReading(isRunning: false)
            }
            let parsed = SQLServerXEParsing.parse(xml)
            return SQLServerXEReading(events: fresh(parsed.events), isTruncated: parsed.isTruncated, droppedEvents: row.int("dropped_event_count") ?? parsed.dropped,
                                      isRunning: true)
        case .eventFile:
            guard results.count >= 2 else { return SQLServerXEReading(isRunning: false) }
            let status = AdminDataRows(results[0]).all.first
            var rows = AdminDataRows(results[1]).all
            if state.value.lastFile == nil { rows.reverse() }
            var events: [SQLServerXEEvent] = []
            for row in rows {
                guard let xml = row.text("event_data") else { continue }
                let file = row.string("file_name")
                let offset = row.int64("file_offset") ?? 0
                for (index, var event) in SQLServerXEParsing.parse(xml).events.enumerated() {
                    event.id = event.sequence.map { "seq:\($0)" } ?? "\(file)#\(offset)#\(index)"
                    events.append(event)
                }
                state.withLock { $0.lastFile = file; $0.lastOffset = offset }
            }
            return SQLServerXEReading(events: events, droppedEvents: status?.int("dropped_event_count"), isRunning: (status?.int("running") ?? 0) > 0)
        }
    }

    /// The ring buffer’s events not seen in earlier readings.
    private func fresh(_ events: [SQLServerXEEvent]) -> [SQLServerXEEvent] {
        if !events.isEmpty, events.allSatisfy({ $0.sequence != nil }) {
            return state.withLock { state in
                let newest = events.compactMap(\.sequence).max() ?? 0
                // A sequence that went backwards means the session started again.
                let after = state.lastSequence.map { newest < $0 ? Int64.min : $0 } ?? Int64.min
                state.lastSequence = newest
                return events.filter { $0.sequence! > after }.map { event in
                    var event = event
                    event.id = "seq:\(event.sequence!)"
                    return event
                }
            }
        }
        return state.withLock { state in
            var previous = state.lastKeys
            var current: [String: Int] = [:]
            var kept: [SQLServerXEEvent] = []
            for event in events {
                let key = Self.fingerprint(event)
                current[key, default: 0] += 1
                if let count = previous[key], count > 0 {
                    previous[key] = count - 1
                } else {
                    var event = event
                    state.counter += 1
                    event.id = "event:\(state.counter)"
                    kept.append(event)
                }
            }
            state.lastKeys = current
            return kept
        }
    }

    static func fingerprint(_ event: SQLServerXEEvent) -> String {
        let values = (event.fields + event.actions).map { "\($0.name)=\($0.value)" }.joined(separator: "\u{1F}")
        return event.package + "." + event.name + "@" + String(event.timestamp?.timeIntervalSince1970 ?? 0) + "\u{1E}" + values
    }
}

// MARK: Parsing

/// Event XML as the server writes it, in ring buffers, event files and other targets’ data.
enum SQLServerXEParsing {
    /// Events in `xml`, with the root’s `truncated` and `droppedCount`.
    static func parse(_ xml: String) -> (events: [SQLServerXEEvent], isTruncated: Bool, dropped: Int) {
        let reader = Reader()
        reader.run(xml)
        return (reader.events, reader.rootAttributes["truncated"] == "1", Int(reader.rootAttributes["droppedCount"] ?? "") ?? 0)
    }

    /// A target’s data as what it holds.
    static func targetData(_ xml: String) -> SQLServerXETargetData {
        let reader = Reader()
        reader.run(xml)
        switch reader.rootName {
        case "RingBufferTarget", "PairingTarget":
            return .events(reader.events, isTruncated: reader.rootAttributes["truncated"] == "1",
                           dropped: Int(reader.rootAttributes["droppedCount"] ?? reader.rootAttributes["orphanCount"] ?? "") ?? 0)
        case "HistogramTarget":
            return .histogram(reader.slots)
        case "CounterTarget":
            return .counts(reader.counts)
        case "EventFileTarget":
            return .file(path: reader.fileName, buffersLogged: reader.buffersLogged, buffersDropped: reader.buffersDropped)
        default:
            return .raw(xml)
        }
    }

    /// A one-off XML reader for event data.
    private final class Reader: NSObject, XMLParserDelegate {
        var rootName: String?
        var rootAttributes: [String: String] = [:]
        var events: [SQLServerXEEvent] = []
        var slots: [SQLServerXEHistogramSlot] = []
        var counts: [SQLServerXEEventCount] = []
        var fileName: String?
        var buffersLogged = 0
        var buffersDropped = 0

        private var event: SQLServerXEEvent?
        private var owner: (isAction: Bool, name: String, package: String?)?
        private var value: String?
        private var text: String?
        private var slotCount: Int64?
        private var counterPackage = ""
        private var collecting: String?
        private var characters = ""

        func run(_ xml: String) {
            let parser = XMLParser(data: Data(xml.utf8))
            parser.delegate = self
            parser.parse()
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            if rootName == nil {
                rootName = name
                rootAttributes = attributes
            }
            switch name {
            case "event":
                let timestamp = attributes["timestamp"].flatMap { AdminDataTime.date(local: $0, offsetSeconds: 0) }
                event = SQLServerXEEvent(id: String(events.count), name: attributes["name"] ?? "", package: attributes["package"] ?? "", timestamp: timestamp)
            case "data":
                owner = (false, attributes["name"] ?? "", nil)
                value = nil
                text = nil
            case "action":
                owner = (true, attributes["name"] ?? "", attributes["package"])
                value = nil
                text = nil
            case "value", "text":
                collecting = name
                characters = ""
            case "Slot":
                slotCount = attributes["count"].flatMap { Int64($0) }
                value = nil
            case "Package":
                counterPackage = attributes["name"] ?? ""
            case "Event" where rootName == "CounterTarget":
                counts.append(SQLServerXEEventCount(package: counterPackage, event: attributes["name"] ?? "", count: attributes["count"].flatMap { Int64($0) } ?? 0))
            case "Buffers":
                buffersLogged = Int(attributes["logged"] ?? "") ?? 0
                buffersDropped = Int(attributes["dropped"] ?? "") ?? 0
            case "File":
                fileName = attributes["name"]
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if collecting != nil { characters += string }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if collecting != nil { characters += String(decoding: CDATABlock, as: UTF8.self) }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "value":
                value = characters
                collecting = nil
            case "text":
                text = characters
                collecting = nil
            case "data", "action":
                if let owner, event != nil {
                    let item = SQLServerXEValue(name: owner.name, package: owner.package, value: value ?? "", text: text)
                    if owner.isAction { event!.actions.append(item) } else { event!.fields.append(item) }
                }
                owner = nil
            case "event":
                if let event { events.append(event) }
                event = nil
            case "Slot":
                if let slotCount { slots.append(SQLServerXEHistogramSlot(value: value ?? "", count: slotCount)) }
                slotCount = nil
            default:
                break
            }
        }
    }
}
