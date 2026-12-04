import Foundation

extension RelationalImportJob {
    /// It empties or makes its table first (Truncate First, a new table).
    public var preparesTarget: Bool { createsTable || truncatesFirst }

    /// The same import into a table another file of the import has already made or emptied: it only adds to it. The
    /// mapping stays, so a new table's columns are filled as this file's would have been.
    public func addingToPreparedTarget() -> RelationalImportJob {
        var job = self
        job.createsTable = false
        job.createColumns = []
        job.truncatesFirst = false
        return job
    }

    /// For each of the tables several files go into, the others among them its rows refer to (MySQL's foreign keys), whose
    /// files `run(_:session:)` imports first. Empty for kinds that don't say, and when it can't be read.
    public static func precedents(of targets: [RelationalObjectRef], session: any RelationalSession) async -> [RelationalObjectRef: Set<RelationalObjectRef>] {
        guard let kind = session.dialect as? any RelationalKindImporting else { return [:] }
        return await kind.importPrecedents(of: targets, session: session)
    }

    /// Why rows that go into a table stay when its import fails after them (its storage engine has no transactions, in MySQL),
    /// in a clause; nil when the import’s transaction undoes them, or it can’t be told.
    public static func rowsStayBecause(in table: RelationalObjectRef, session: any RelationalSession) async -> String? {
        await (session.dialect as? any RelationalKindImporting)?.importRowsStay(in: table, session: session)
    }

    /// For each of `targets` (the tables an import of several files empties first) that another of them refers to or is
    /// referred to by (`precedents`): all of those so linked, in the order they can be emptied, those that refer to others
    /// before them. The first file of the last one, which refers to none of the rest, empties them all in its
    /// transaction, so it waits for none of their files. Tables that refer to one another in a circle have no such order:
    /// they come in some order.
    public static func emptiedTogether(_ targets: [RelationalObjectRef], precedents: [RelationalObjectRef: Set<RelationalObjectRef>])
        -> [RelationalObjectRef: [RelationalObjectRef]] {
        let emptied = Set(targets)
        var links: [RelationalObjectRef: Set<RelationalObjectRef>] = [:]
        for (table, others) in precedents where emptied.contains(table) {
            for other in others where emptied.contains(other) {
                links[table, default: []].insert(other)
                links[other, default: []].insert(table)
            }
        }
        guard !links.isEmpty else { return [:] }
        // Every table after those it refers to, whether they're emptied or not.
        var ordered: [RelationalObjectRef] = []
        var seen = Set<RelationalObjectRef>()
        func add(_ table: RelationalObjectRef) {
            guard seen.insert(table).inserted else { return }
            for other in (precedents[table] ?? []).sorted(by: { $0.importTargetName < $1.importTargetName }) { add(other) }
            ordered.append(table)
        }
        for table in targets { add(table) }
        var result: [RelationalObjectRef: [RelationalObjectRef]] = [:]
        for table in links.keys where result[table] == nil {
            var together: Set<RelationalObjectRef> = [table]
            var next = [table]
            while let current = next.popLast() {
                for other in links[current] ?? [] where together.insert(other).inserted { next.append(other) }
            }
            let order = Array(ordered.filter(together.contains).reversed())
            for member in together { result[member] = order }
        }
        return result
    }

    /// Imports several files side by side, as many at once as `concurrency` allows, as `ParallelImport.run` runs them;
    /// each opens a connection of its own. `name` names each in the report ("orders.csv"). Files going into the same
    /// table share it, as do files making new tables whose names the server takes for one (`sharingTables`): when it's
    /// made or emptied first, the first of them does that, and the others only add to it once it has. Files going into a
    /// table whose rows refer to another's (`precedents`) wait for that one's files, and tables emptied first whose rows
    /// refer to one another are emptied together, by one of their files (`emptiedTogether`), which the others wait for.
    public static func run(_ jobs: [(name: String, job: RelationalImportJob)], session: any RelationalSession, concurrency: ImportConcurrency = .relational(),
                           stopsAtFirstError: Bool = false, stop: TransferStopSignal = TransferStopSignal(),
                           progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws -> TransferReport {
        let files = sharingTables(jobs, kind: session.kind, dialect: session.dialect)
        let precedents = await precedents(of: files.map(\.job.target), session: session)
        // A table's first file is the one that empties it.
        var firsts: [RelationalObjectRef: RelationalImportJob] = [:]
        for (_, job) in files where firsts[job.target] == nil { firsts[job.target] = job }
        let together = emptiedTogether(files.map(\.job.target).filter { firsts[$0]?.truncatesFirst == true }, precedents: precedents)
        let items = scheduleItems(files, precedents: precedents, together: together)
        let jobs = files.map(\.job)
        let run = {
            try await ParallelImport.run(items, concurrency: concurrency, stopsAtFirstError: stopsAtFirstError, stop: stop, progress: progress) {
                index, isFirst, stop, progress in
                var job = isFirst ? jobs[index] : jobs[index].addingToPreparedTarget()
                if isFirst { job.emptiesTogether = together[job.target] ?? [] }
                return try await job.run(session: session, stop: stop, progress: progress)
            }
        }
        guard let kind = session.dialect as? any RelationalKindImporting else { return try await run() }
        return try await kind.importingSeveral(session: session, run: run)
    }

    /// The files with each that makes its table going into the one an earlier file making its table names, when the server
    /// takes the two names for one, by its rule for databases’ names (`RelationalDatabaseNames.areSame`), which MySQL’s
    /// `lower_case_table_names` sets for tables too: SQL Server’s usual collations take two ways of writing an accent, and
    /// capitals and small letters, for one; MySQL never folds the ways of writing an accent. The schedule, which tells
    /// names apart scalar by scalar, then sees one new table, made once. A file going into a table that’s there keeps it as
    /// named, as the catalog listed it: a SQL Server database’s tables follow its own collation, which can keep apart two
    /// names the server’s takes for one, and rows put into another table would be worse than a table not found.
    static func sharingTables(_ jobs: [(name: String, job: RelationalImportJob)], kind: DatabaseKind,
                              dialect: (any RelationalDialect)?) -> [(name: String, job: RelationalImportJob)] {
        func same(_ one: String, _ other: String) -> Bool { RelationalDatabaseNames.areSame(one, other, kind: kind, dialect: dialect) }
        var made: [RelationalObjectRef] = []
        return jobs.map { file in
            guard file.job.createsTable else { return file }
            let table = file.job.target
            guard let first = made.first(where: { same($0.database, table.database) && same($0.schema, table.schema) && same($0.name, table.name) }) else {
                made.append(table)
                return file
            }
            var shared = file
            shared.job.target = first
            return shared
        }
    }

    /// The files as `ParallelImport` schedules them: each goes into its table, after the files of the tables its rows refer
    /// to (`precedents`), named scalar by scalar as the tables are, and a table emptied with others waits for the file
    /// that empties them (`together`).
    static func scheduleItems(_ jobs: [(name: String, job: RelationalImportJob)], precedents: [RelationalObjectRef: Set<RelationalObjectRef>],
                              together: [RelationalObjectRef: [RelationalObjectRef]]) -> [ParallelImport.Item] {
        jobs.map {
            ParallelImport.Item(name: $0.name, bytes: ImportFileSize.of($0.job.file), target: $0.job.target.importTargetName, preparesTarget: $0.job.preparesTarget,
                                after: Set((precedents[$0.job.target] ?? []).map { ScalarName($0.importTargetName) }),
                                preparedBy: together[$0.job.target]?.last?.importTargetName)
        }
    }
}

extension RelationalObjectRef {
    /// "shop.dbo.orders": the table an import goes into, as a report names it. `ImportSchedule` tells names apart scalar
    /// by scalar, so two tables whose names differ only in how an accent is written are two to it, as they are to this
    /// file's dictionaries of tables (`RelationalObjectRef` compares scalars), unless they're new tables the server takes
    /// for one, when `sharingTables` has given their files one name first.
    var importTargetName: String { database + "." + displayName }
}
