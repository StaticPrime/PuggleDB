import Foundation

extension RedisExportJob {
    /// Runs the export; `fileNameSuffix` goes before the file’s extension in a folder: a task’s date and time
    /// (“ 2026-11-28 03.00”).
    func run(session: any RedisSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
             fileNameSuffix: String) async throws -> TransferReport {
        var runner = RedisExportRunner(job: self, session: session, stop: stop, progress: progress, fileNameSuffix: fileNameSuffix)
        return try await runner.run()
    }
}

extension RedisExportFormat: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, includesStreamGroups, replacesKeys, csv, includesMemory
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "jsonLines":
            self = .jsonLines(includesStreamGroups: try container.decode(Bool.self, forKey: .includesStreamGroups))
        case "commands":
            self = .commands(replacesKeys: try container.decode(Bool.self, forKey: .replacesKeys),
                             includesStreamGroups: try container.decode(Bool.self, forKey: .includesStreamGroups))
        case "keyList":
            self = .keyList(try container.decode(CSVExportOptions.self, forKey: .csv), includesMemory: try container.decode(Bool.self, forKey: .includesMemory))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "An export format this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .jsonLines(let includesStreamGroups):
            try container.encode("jsonLines", forKey: .kind)
            try container.encode(includesStreamGroups, forKey: .includesStreamGroups)
        case .commands(let replacesKeys, let includesStreamGroups):
            try container.encode("commands", forKey: .kind)
            try container.encode(replacesKeys, forKey: .replacesKeys)
            try container.encode(includesStreamGroups, forKey: .includesStreamGroups)
        case .keyList(let options, let includesMemory):
            try container.encode("keyList", forKey: .kind)
            try container.encode(options, forKey: .csv)
            try container.encode(includesMemory, forKey: .includesMemory)
        }
    }
}

// MARK: Planning

enum RedisExportPlanning {
    static func problem(_ job: RedisExportJob) -> String? {
        if job.filter.database < 0 { return "Choose a database numbered 0 or more." }
        if case .keyList(let options, _) = job.format {
            if options.delimiter.isEmpty { return "The CSV delimiter can’t be empty." }
            if options.delimiter.contains(where: { $0 == "\"" || $0.isNewline }) { return "The CSV delimiter can’t hold a quote or a line break." }
            if let unknown = options.fields.first(where: { !RedisExportFormat.keyListColumns.contains($0) }) {
                return "\(TransferText.quoted(unknown)) isn’t a column a key list has. Choose from key, type, ttl, memory and length."
            }
        }
        return nil
    }

    /// The file’s name in a folder: the connection’s name (or its host) and the database, “Pug Cache db0”.
    static func fileName(_ profile: RedisProfile, database: Int) -> String {
        let name = profile.name.isEmpty ? profile.hosts.first?.host ?? "Redis" : profile.name
        return TransferFileNames.plainName(name + " " + RedisTransferText.database(database))
    }

    /// The message for a database other than 0 in a cluster.
    static let clusterDatabase = "A cluster has only database 0."
}

// MARK: Running

/// Runs one export.
struct RedisExportRunner {
    let job: RedisExportJob
    let session: any RedisSession
    let stop: TransferStopSignal
    let fileNameSuffix: String
    var reporter: ProgressReporter
    var report = TransferReport()

    init(job: RedisExportJob, session: any RedisSession, stop: TransferStopSignal, progress: @escaping @Sendable (TransferProgress) -> Void,
         fileNameSuffix: String) {
        self.job = job
        self.session = session
        self.stop = stop
        self.fileNameSuffix = fileNameSuffix
        reporter = ProgressReporter(send: progress)
    }

    mutating func run() async throws -> TransferReport {
        if let problem = RedisExportPlanning.problem(job) { throw TransferError(problem) }
        if job.filter.database != 0, await RedisTransferTopology.isCluster(session) { throw TransferError(RedisExportPlanning.clusterDatabase) }
        let clock = ContinuousClock()
        let start = clock.now
        reporter.progress.expectedDocuments = try await RedisTransferCounts.expected(job.filter, session: session)
        reporter.reportNow()
        let sink: ExportSink
        switch job.destination {
        case .file(let url):
            sink = try ExportSink.file(url)
        case .folder(let folder):
            try ExportFolders.make(folder)
            let name = RedisExportPlanning.fileName(session.profile, database: job.filter.database) + fileNameSuffix + "." + job.format.fileExtension
            sink = try ExportSink.file(folder.appendingPathComponent(name, isDirectory: false))
        case .text:
            sink = ExportSink.text()
        }
        do {
            try await write(into: sink)
        } catch {
            sink.discard()
            throw error
        }
        if report.wasStopped {
            sink.discard()
        } else {
            let text = try sink.finish()
            switch job.destination {
            case .file(let url): report.output = url
            case .folder(let folder): report.output = folder
            case .text: report.text = text
            }
        }
        report.duration = start.duration(to: clock.now)
        reporter.reportNow()
        return report
    }

    private var includesStreamGroups: Bool {
        switch job.format {
        case .jsonLines(let groups), .commands(_, let groups): groups
        case .keyList: false
        }
    }

    private mutating func write(into sink: ExportSink) async throws {
        var scanner = RedisTransferScanner(session: session, filter: job.filter)
        let reader = RedisTransferReader(session: session, database: job.filter.database, includesStreamGroups: includesStreamGroups)
        var csv: PGCSVRowWriter?
        var includesMemory = false
        if case .keyList(let options, let memory) = job.format {
            let columns = RedisExportFormat.keyListColumns.map { PGColumn(name: $0, typeOID: PGTypeOID.text, typeName: "text") }
            csv = try PGCSVRowWriter(options: options, columns: columns)
            csv?.writeHeader(into: &sink.buffer)
            includesMemory = memory
        }
        let runner = session.runner(database: job.filter.database)
        let wanted = RedisTransferFactFinder.Wanted(lengths: true, jsonLengths: csv != nil, memory: includesMemory)
        while let keys = try await scanner.next() {
            if stop.isStopped {
                report.wasStopped = true
                return
            }
            let facts = try await RedisTransferFactFinder.facts(for: keys, runner: runner, server: session.server, types: job.filter.types, wanted: wanted,
                                                                now: RedisTransferClock.now())
            if let csv {
                for fact in facts {
                    csv.writeRow(Self.row(fact), into: &sink.buffer)
                }
                try sink.flushIfNeeded()
                report.documents += facts.count
                reporter.progress.documents = report.documents
                reporter.report()
                continue
            }
            for run in RedisTransferBatches.runs(facts) {
                switch run {
                case .whole(let group):
                    let reads = try await reader.readWhole(group)
                    for (fact, read) in zip(group, reads) {
                        switch read {
                        case .parts(let parts):
                            var key = RedisExportKeyWriter(fact: fact, format: job.format, server: session.server)
                            do {
                                try key.write(parts, into: sink)
                                try key.finish(into: sink)
                                report.documents += 1
                            } catch let error as TransferError {
                                record(fact, error.message)
                            }
                        case .failed(let message):
                            record(fact, message)
                        case .gone, .finished, .abandoned:
                            break
                        }
                    }
                case .inParts(let fact):
                    guard try await writeInParts(fact, reader: reader, into: sink) else {
                        report.wasStopped = true
                        return
                    }
                }
                reporter.progress.documents = report.documents
                reporter.report()
            }
        }
    }

    /// Writes a large key as it’s read. False when the export was stopped part-way through it.
    private mutating func writeInParts(_ fact: RedisTransferFacts, reader: RedisTransferReader, into sink: ExportSink) async throws -> Bool {
        var writer = RedisExportKeyWriter(fact: fact, format: job.format, server: session.server)
        var failure: String?
        let stop = stop
        let read = try await reader.readInParts(fact) { parts in
            if stop.isStopped { return false }
            do {
                try writer.write(parts, into: sink)
                return true
            } catch let error as TransferError {
                failure = error.message
                return false
            }
        }
        if let failure {
            record(fact, failure)
            return true
        }
        switch read {
        case .finished:
            try writer.finish(into: sink)
            report.documents += 1
        case .failed(let message):
            let written = writer.partsWritten > 0 ? " Only the part read before it was written." : ""
            record(fact, message + written)
        case .abandoned:
            return false
        case .gone, .parts:
            break
        }
        return true
    }

    private mutating func record(_ fact: RedisTransferFacts, _ message: String) {
        report.failed += 1
        report.record(TransferIssue(location: RedisTransferText.key(fact.key), message: message))
    }

    /// A key list’s row: key, type, ttl, memory, length.
    private static func row(_ fact: RedisTransferFacts) -> PGRow {
        [RedisTransferText.printable(fact.key), fact.type.rawValue, fact.ttl.map { String($0) }, fact.memory.map { String($0) },
         fact.length.map { String($0) }]
    }
}

/// Writes one key to an export, a part at a time: lines of a key file, or commands.
struct RedisExportKeyWriter {
    let fact: RedisTransferFacts
    let format: RedisExportFormat
    private var commands: RedisTransferWriter
    private var isDump = false
    private(set) var partsWritten = 0

    init(fact: RedisTransferFacts, format: RedisExportFormat, server: RedisServerInfo) {
        self.fact = fact
        self.format = format
        commands = RedisTransferWriter(key: fact.key.bytes, server: server)
    }

    mutating func write(_ parts: [RedisTransferPart], into sink: ExportSink) throws {
        defer { partsWritten += 1 }
        switch format {
        case .jsonLines:
            try RedisDumpFileWriter.line(key: fact.key, type: fact.type, part: partsWritten + 1, ttl: fact.ttl, parts: parts, into: &sink.buffer)
        case .commands(let replacesKeys, _):
            var lines: [RedisCommand] = []
            for part in parts {
                if case .dump(let payload, _) = part {
                    isDump = true
                    lines.append(commands.restore(payload: payload, ttl: fact.ttl, replacing: replacesKeys))
                } else {
                    if partsWritten == 0, lines.isEmpty, replacesKeys { lines.append(commands.delete()) }
                    lines += commands.commands(for: [part])
                }
            }
            for line in lines {
                sink.buffer += Array(RedisCommandLine.line(line.arguments).utf8)
                sink.buffer.append(UInt8(ascii: "\n"))
            }
        case .keyList:
            break
        }
        try sink.flushIfNeeded()
    }

    /// What follows the key’s last part: `PEXPIRE` in a commands file.
    mutating func finish(into sink: ExportSink) throws {
        guard case .commands = format, !isDump, let ttl = fact.ttl else { return }
        sink.buffer += Array(RedisCommandLine.line(commands.expire(milliseconds: ttl).arguments).utf8)
        sink.buffer.append(UInt8(ascii: "\n"))
        try sink.flushIfNeeded()
    }
}

// MARK: Shared

/// Whether a session is a cluster’s.
enum RedisTransferTopology {
    static func isCluster(_ session: any RedisSession) async -> Bool {
        if session.server.mode == .cluster { return true }
        return await session.topology.isCluster
    }
}

/// The time, in milliseconds since 1970, for working out when keys expire.
enum RedisTransferClock {
    static func now() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}
