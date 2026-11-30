import Foundation

/// Writes one dump.
struct RelationalDumpRunner {
    let job: RelationalDumpJob
    let session: any RelationalSession
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void

    /// How often a dump looks for a stop while the dialect scripts.
    static let stopCheck = Duration.milliseconds(100)

    func run() async throws -> TransferReport {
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
        // The dialect gives the script whole; a stop cancels it, and nothing is written.
        let script: String? = try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask {
                try await scripting.scriptObjects(targets, options: options, session: session) { found in
                    last.set(found)
                    progress(found)
                }
            }
            group.addTask {
                while !stop.isStopped { try await Task.sleep(for: Self.stopCheck) }
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            return first
        }
        guard let script else {
            report.wasStopped = true
            report.duration = start.duration(to: clock.now)
            return report
        }
        let sink = try ExportSink.file(job.file)
        do {
            try sink.append(Array(script.utf8))
            if !script.isEmpty, !script.hasSuffix("\n") { try sink.append([UInt8(ascii: "\n")]) }
            _ = try sink.finish()
        } catch {
            sink.discard()
            throw error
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
    /// objects chosen, each as the kind it is.
    func targets() async throws -> [RelationalDefinitionTarget] {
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
