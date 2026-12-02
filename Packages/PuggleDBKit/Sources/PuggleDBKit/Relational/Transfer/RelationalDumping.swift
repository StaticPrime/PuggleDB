import Foundation

/// A kind’s own dump, which a dump hands its whole job to: MySQL’s, with its consistent snapshot, settings header and
/// DELIMITER blocks. Optional: without it, a dump is the kind’s Generate Scripts. A Generate Scripts job
/// (`RelationalDumpJob.usesGenerateScripts`) never goes to it.
protocol RelationalKindDumping: Sendable {
    func dump(_ job: RelationalDumpJob, session: any RelationalSession, stop: TransferStopSignal,
              progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> TransferReport

    /// What a Generate Scripts job scripts for a scope, as the kind’s Generate Scripts sheet lists it (MySQL’s triggers
    /// and events besides its tables, views and routines); nil to take the catalog’s.
    func generateScriptsTargets(for scope: RelationalDumpScope, session: any RelationalSession) async throws -> [RelationalDefinitionTarget]?
}

extension RelationalKindDumping {
    /// The catalog’s.
    func generateScriptsTargets(for scope: RelationalDumpScope, session: any RelationalSession) async throws -> [RelationalDefinitionTarget]? { nil }
}

/// Writes one dump.
struct RelationalDumpRunner {
    let job: RelationalDumpJob
    let session: any RelationalSession
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void

    /// How often a dump looks for a stop while the dialect scripts.
    static let stopCheck = Duration.milliseconds(100)

    func run() async throws -> TransferReport {
        if !job.usesGenerateScripts, let kind = session.dialect as? any RelationalKindDumping {
            return try await kind.dump(job, session: session, stop: stop, progress: progress)
        }
        guard let scripting = session.dialect as? any RelationalScripting else {
            throw TransferError("PuggleDB can’t script \(session.kind.displayName) databases yet.")
        }
        let clock = ContinuousClock()
        let start = clock.now
        progress(TransferProgress())
        let targets = try await targets()
        guard !targets.isEmpty else { throw TransferError("There’s nothing to script: \(Self.describe(job.scope)) holds no schemas, tables, views or routines.") }
        var report = TransferReport()
        let last = LockedValue(TransferProgress(expectedDocuments: targets.count))
        let progress = progress
        let stop = stop
        let options = job.options
        let session = session
        // The dialect hands the script over a piece at a time, each written to the file as it comes, so a big dump is
        // never held whole; a stop cancels it, and the file is left out.
        let file = try RelationalDumpFile(job.file)
        let completed: Bool
        do {
            completed = try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    try await scripting.scriptObjects(targets, options: options, session: session, progress: { found in
                        last.set(found)
                        progress(found)
                    }, write: { piece in
                        try Task.checkCancellation()
                        try file.write(piece)
                    })
                    return true
                }
                group.addTask {
                    while !stop.isStopped { try await Task.sleep(for: Self.stopCheck) }
                    return false
                }
                defer { group.cancelAll() }
                return try await group.next() ?? false
            }
            if completed { try file.finish() } else { file.discard() }
        } catch {
            file.discard()
            throw error
        }
        guard completed else {
            report.wasStopped = true
            report.duration = start.duration(to: clock.now)
            return report
        }
        var finished = last.value
        finished.item = nil
        progress(finished)
        report.documents = max(finished.documents, targets.count)
        report.output = job.file
        report.duration = start.duration(to: clock.now)
        return report
    }

    /// What the scope holds, as the dialect scripts it: each schema the catalog lists that isn’t the system’s, with
    /// its tables, views, sequences, synonyms and routines (a temporal table’s history table comes with it); or the
    /// objects chosen, each as the kind it is. A Generate Scripts job takes what the kind’s sheet lists, where the kind
    /// says (`RelationalKindDumping.generateScriptsTargets`).
    func targets() async throws -> [RelationalDefinitionTarget] {
        if job.usesGenerateScripts, let kind = session.dialect as? any RelationalKindDumping,
           let listed = try await kind.generateScriptsTargets(for: job.scope, session: session) {
            return listed
        }
        let catalog = session.dialect.catalog
        switch job.scope {
        case .database(let database):
            let schemas = try await catalog.schemas(in: database, session: session).filter { !$0.isSystem }.map(\.name)
            return try await targets(in: database, schemas: schemas)
        case .schemas(let database, let schemas):
            return try await targets(in: database, schemas: schemas)
        case .objects(let refs):
            var kinds: [String: [String: RelationalObjectKind]] = [:]
            var targets: [RelationalDefinitionTarget] = []
            for ref in refs.reduce(into: [RelationalObjectRef](), { list, ref in if !list.contains(ref) { list.append(ref) } }) {
                let key = ref.database + "\u{0}" + ref.schema
                if kinds[key] == nil {
                    let objects = try await catalog.objects(in: ref.schema, database: ref.database, session: session)
                    kinds[key] = Dictionary(objects.map { ($0.ref.name, $0.kind) }, uniquingKeysWith: { first, _ in first })
                }
                targets.append(.object(ref, kinds[key]?[ref.name] ?? .table))
            }
            return targets
        }
    }

    private func targets(in database: String, schemas: [String]) async throws -> [RelationalDefinitionTarget] {
        let catalog = session.dialect.catalog
        let schemaNames = session.dialect.capabilities.contains(.schemas) ? schemas : [""]
        var targets: [RelationalDefinitionTarget] = []
        for schema in schemaNames {
            if !schema.isEmpty { targets.append(.schema(database: database, name: schema)) }
            let objects = try await catalog.objects(in: schema, database: database, session: session)
            targets += objects.filter { !$0.traits.contains(.system) && !$0.traits.contains(.historyTable) }.map { .object($0.ref, $0.kind) }
            targets += try await catalog.routines(in: schema, database: database, session: session).map { .routine($0) }
        }
        return targets
    }

    /// "shop", "dbo of shop", "3 tables".
    static func describe(_ scope: RelationalDumpScope) -> String {
        switch scope {
        case .database(let database): database
        case .schemas(let database, let schemas): schemas.count == 1 ? schemas[0] + " of " + database : TransferText.number(schemas.count) + " schemas of " + database
        case .objects(let refs): refs.count == 1 ? RelationalTransferNames.display(refs[0]) : TransferText.number(refs.count) + " tables"
        }
    }
}

/// A dump’s file as the script arrives: written somewhere temporary a megabyte at a time and put in place when the
/// script is whole, ending with a line break; a stopped or failed dump leaves none.
final class RelationalDumpFile: @unchecked Sendable {
    // Unchecked: `sink` and `lastByte` are only touched under `lock`.
    private let lock = NSLock()
    private let sink: ExportSink
    private var lastByte: UInt8?

    /// A dump to write to `url`, which is replaced when it finishes.
    init(_ url: URL) throws {
        sink = try ExportSink.file(url)
    }

    /// Adds a piece of the script.
    func write(_ text: String) throws {
        try lock.withLock {
            let bytes = Array(text.utf8)
            try sink.append(bytes)
            if let byte = bytes.last { lastByte = byte }
        }
    }

    /// Ends the script with a line break when it has none, and puts the file in place.
    func finish() throws {
        try lock.withLock {
            if let lastByte, lastByte != UInt8(ascii: "\n") { try sink.append([UInt8(ascii: "\n")]) }
            _ = try sink.finish()
        }
    }

    /// Leaves nothing behind.
    func discard() {
        lock.withLock { sink.discard() }
    }
}
