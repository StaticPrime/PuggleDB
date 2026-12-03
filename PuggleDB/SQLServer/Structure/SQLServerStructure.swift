import Foundation
import PuggleDBKit

/// SQL Server’s own parts of the structure area, as plain functions of the facts the catalog and scripting layers read
/// (`SQLServerDialect+Structure.swift` reads them from a server; the sample server hands over canned ones): the Storage
/// and Options sections’ facts and settings (system versioning, ledger, graph, memory-optimized and external tables,
/// lock escalation, compression, change tracking), index settings, statistics, trigger states, new sequences, synonyms,
/// types and statistics, templates for code objects, script targets and diagrams.
nonisolated enum SQLServerStructure {
    // MARK: T-SQL text

    /// `[name]`, with `]` doubled.
    static func quote(_ name: String) -> String {
        SQLServerDialect.bracketed(name)
    }

    /// `[schema].[name]`.
    static func qualified(_ ref: RelationalObjectRef) -> String {
        ref.schema.isEmpty ? quote(ref.name) : quote(ref.schema) + "." + quote(ref.name)
    }

    /// `[schema].[name]` for a name in a schema.
    static func qualified(_ schema: String, _ name: String) -> String {
        qualified(RelationalObjectRef(database: "", schema: schema, name: name))
    }

    /// "12.4 MB", as the Finder writes sizes.
    static func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: Changes

    /// Statements as SQL Server runs a change (`SQLServerScripting`’s notes): one batch each, in order, on a connection of
    /// their own, in one transaction with `SET XACT_ABORT ON` when they run together.
    static func change(_ statements: [String], together: Bool, database: String, dialect: any RelationalDialect) -> RelationalChange {
        let kept = statements.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var change = RelationalChange(statements: kept, mode: together ? .together : .eachOnItsOwn, database: database, dialect: dialect)
        change.batchSeparator = "GO"
        change.usesOwnConnection = true
        if change.runsInTransaction { change.setup = ["SET XACT_ABORT ON"] }
        return change
    }

    // MARK: Storage and options

    /// The Storage and Options sections of a table or view, from SQL Server’s facts about it.
    static func settings(from facts: SQLServerTableDetails, server: SQLServerServerInfo?) -> RelationalStructureSettings {
        let details = facts.details
        let object = details.object
        let table = qualified(object.ref)
        let traits = object.traits
        let isView = object.kind == .view
        let isMemoryOptimized = traits.contains(.memoryOptimized)
        let isExternal = traits.contains(.external) || object.kind == .externalTable
        var storage: [RelationalStructureFact] = []
        var options: [RelationalStructureFact] = []
        var settings: [RelationalStructureSetting] = []
        func fact(_ list: inout [RelationalStructureFact], _ group: String, _ title: String, _ value: String?, help: String? = nil) {
            guard let value, !value.isEmpty else { return }
            list.append(RelationalStructureFact(group: group, title: title, value: value, help: help))
        }

        // Where the rows are kept.
        fact(&storage, "Storage", "Filegroup", facts.filegroup)
        fact(&storage, "Storage", "Partition scheme", facts.partitionScheme.map { scheme in facts.partitionColumn.map { "\(scheme) (\($0))" } ?? scheme })
        if facts.partitionScheme != nil { fact(&storage, "Storage", "Partitions", facts.partitionCount.formatted()) }
        fact(&storage, "Storage", "Large values filegroup", facts.largeValueFilegroup, help: "Where values too big for a row (TEXTIMAGE_ON) are kept.")
        fact(&storage, "Storage", "FILESTREAM filegroup", facts.fileStreamFilegroup)
        let compression = (facts.compression ?? "NONE").uppercased()
        if !isView, !isMemoryOptimized, !isExternal, ["NONE", "ROW", "PAGE"].contains(compression) {
            settings.append(RelationalStructureSetting(
                id: "compression", place: .storage, group: "Storage", title: "Compression",
                help: "Row and page compression keep the rows in less space, for a little more processor time.", current: compression,
                choices: ["NONE", "ROW", "PAGE"].map { value in
                    .init(id: value, title: value == "NONE" ? "None" : value.capitalized,
                          statements: ["ALTER TABLE \(table) REBUILD PARTITION = ALL WITH (DATA_COMPRESSION = \(value));"])
                },
                note: "Changing it rebuilds the table’s storage, which takes a while for a big table and blocks writes to it meanwhile."))
        } else if compression != "NONE" {
            fact(&storage, "Storage", "Compression", compression.capitalized)
        }
        if isMemoryOptimized {
            fact(&storage, "Memory-Optimized", "Durability", facts.durability.map { $0 == "SCHEMA_ONLY" ? "Schema only (rows are lost on restart)" : "Schema and data" })
            if let memory = facts.memoryUsedKB {
                fact(&storage, "Memory-Optimized", "Memory used", size(Int64(memory + (facts.indexMemoryUsedKB ?? 0)) * 1024))
            }
        }
        // How big it is.
        if object.estimatedRows >= 0, !isView { fact(&storage, "Size", "Rows", "About \(object.estimatedRows.formatted())") }
        fact(&storage, "Size", "Data", details.tableSize.map(size))
        fact(&storage, "Size", "Indexes", details.indexesSize.map(size))
        fact(&storage, "Size", "Total", object.totalSize.map(size))

        // What it is.
        fact(&options, "General", "Owner", object.owner)
        fact(&options, "General", "Created", facts.created)
        fact(&options, "General", "Changed", facts.modified)
        if facts.isReplicated { fact(&options, "General", "Replicated", "Yes", help: "Published for replication: changes that drop and make it again fail.") }
        if facts.isTrackedByCDC { fact(&options, "General", "Change data capture", "On") }
        if isView {
            fact(&options, "View", "Schema bound", facts.isSchemaBound ? "Yes" : "No",
                 help: "A schema-bound view stops what it uses from being changed in ways that would break it.")
            fact(&options, "View", "Check option", facts.hasCheckOption ? "Yes" : "No",
                 help: "With CHECK OPTION, rows changed through the view must still be in it.")
            fact(&options, "View", "Indexed", facts.isIndexed ? "Yes" : "No")
        }
        // Locking.
        if !isView, !isMemoryOptimized, !isExternal {
            let current = (facts.lockEscalation ?? "TABLE").uppercased()
            settings.append(RelationalStructureSetting(
                id: "lockEscalation", group: "Locking", title: "Lock escalation",
                help: "When many row or page locks are taken, SQL Server can lock the whole table instead (Table), each partition (Partition), "
                    + "or never (Off).", current: current,
                choices: [("TABLE", "Table"), ("AUTO", "Partition"), ("DISABLE", "Off")].map { value, title in
                    .init(id: value, title: title, statements: ["ALTER TABLE \(table) SET (LOCK_ESCALATION = \(value));"])
                }))
        }
        // Change tracking.
        if !isView, !isMemoryOptimized, !isExternal, !traits.contains(.historyTable) {
            let current = facts.isChangeTracked ? (facts.tracksColumnsUpdated ? "COLUMNS" : "ON") : "OFF"
            let disable = "ALTER TABLE \(table) DISABLE CHANGE_TRACKING;"
            func enable(_ columns: Bool) -> String {
                "ALTER TABLE \(table) ENABLE CHANGE_TRACKING WITH (TRACK_COLUMNS_UPDATED = \(columns ? "ON" : "OFF"));"
            }
            settings.append(RelationalStructureSetting(
                id: "changeTracking", group: "Change Tracking", title: "Change tracking",
                help: "Keeps which rows changed (and, with columns, which of their columns), for syncing. The database must have change tracking "
                    + "turned on, and the table a primary key.", current: current,
                choices: [
                    .init(id: "OFF", title: "Off", statements: [disable]),
                    .init(id: "ON", title: "On", statements: current == "COLUMNS" ? [disable, enable(false)] : [enable(false)]),
                    .init(id: "COLUMNS", title: "On, with columns updated", statements: current == "ON" ? [disable, enable(true)] : [enable(true)]),
                ],
                note: current == "OFF" ? nil : "Turning it off, or changing what it tracks, forgets what it had tracked so far."))
        }
        // System versioning.
        if let start = facts.periodStart, let end = facts.periodEnd {
            fact(&options, "System Versioning", "Period", "\(start) – \(end)", help: "The columns SQL Server keeps each row’s period of validity in.")
        }
        fact(&options, "System Versioning", "History table", details.historyTable?.displayName, help: "Where SQL Server keeps rows as they were before each change.")
        fact(&options, "System Versioning", "History of", facts.historyOf?.displayName, help: "The table whose earlier rows this one keeps; SQL Server writes it.")
        if traits.contains(.temporal) {
            let current = retentionKey(facts.historyRetention)
            let canChange = server.map { $0.isAzureSQLDatabase || $0.engineEdition.isCloud || $0.majorVersion >= 14 } ?? true
            if canChange {
                var values = ["INFINITE", "1 MONTH", "3 MONTH", "6 MONTH", "1 YEAR", "2 YEAR", "5 YEAR"]
                if !values.contains(current) { values.append(current) }
                settings.append(RelationalStructureSetting(
                    id: "historyRetention", group: "System Versioning", title: "Keep history",
                    help: "How long SQL Server keeps rows in the history table before it removes them.", current: current,
                    choices: values.map { value in
                        .init(id: value, title: retentionTitle(value),
                              statements: ["ALTER TABLE \(table) SET (SYSTEM_VERSIONING = ON (HISTORY_RETENTION_PERIOD = \(retentionClause(value))));"])
                    },
                    note: "History older than this is removed in the background, while the database’s TEMPORAL_HISTORY_RETENTION option is on."))
            } else {
                fact(&options, "System Versioning", "Keep history", retentionTitle(current))
            }
        }
        // Ledger.
        if let ledger = facts.ledgerKind {
            fact(&options, "Ledger", "Kind", ledger == "APPEND_ONLY" ? "Append-only" : "Updatable",
                 help: "A ledger table keeps a tamper-evident record of its rows; an append-only one takes no updates or deletes.")
            fact(&options, "Ledger", "Ledger view", facts.ledgerView?.displayName)
            fact(&options, "Ledger", "Changes", "A ledger table can’t become an ordinary table again, nor be rebuilt.")
        }
        // Graph.
        if traits.contains(.graphNode) { fact(&options, "Graph", "Kind", "Node table", help: "Its rows are a graph’s nodes, each with a $node_id.") }
        if traits.contains(.graphEdge) {
            fact(&options, "Graph", "Kind", "Edge table", help: "Its rows are a graph’s edges, from one node ($from_id) to another ($to_id).")
            for constraint in facts.edgeConstraints {
                fact(&options, "Graph", constraint.name, constraint.definition + (constraint.isEnabled ? "" : " (disabled)"))
            }
        }
        // External data.
        fact(&options, "External", "Location", facts.externalLocation)
        fact(&options, "External", "Data source", facts.externalDataSource)
        fact(&options, "External", "File format", facts.externalFileFormat)
        if traits.contains(.fileTable) { fact(&options, "FileTable", "Kind", "A FileTable: its rows are files and folders in a share.") }
        return RelationalStructureSettings(storage: storage, options: options, settings: settings)
    }

    /// A retention period as one key: "INFINITE", or a number and a singular unit ("6 MONTH").
    static func retentionKey(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "INFINITE" }
        let parts = text.uppercased().split(separator: " ")
        guard parts.count == 2, let number = Int(parts[0]) else { return text.uppercased() == "INFINITE" ? "INFINITE" : text.uppercased() }
        var unit = String(parts[1])
        if unit.hasSuffix("S") { unit.removeLast() }
        return "\(number) \(unit)"
    }

    /// "6 months", "Always".
    static func retentionTitle(_ key: String) -> String {
        guard key != "INFINITE" else { return "Always" }
        let parts = key.split(separator: " ")
        guard parts.count == 2, let number = Int(parts[0]) else { return key.capitalized }
        let unit = parts[1].lowercased()
        return "\(number) \(unit)\(number == 1 ? "" : "s")"
    }

    /// The period as T-SQL writes it: "INFINITE", "6 MONTHS".
    static func retentionClause(_ key: String) -> String {
        guard key != "INFINITE" else { return "INFINITE" }
        let parts = key.split(separator: " ")
        guard parts.count == 2, let number = Int(parts[0]) else { return key }
        return "\(number) \(parts[1])\(number == 1 ? "" : "S")"
    }

    // MARK: Indexes

    /// The facts and settings of an index’s Properties sheet. `statisticKeptAsItIs` is whether the index’s own statistic
    /// is kept as it is (NORECOMPUTE), nil when that isn’t known.
    static func indexSettings(_ index: RelationalIndex, facts: SQLServerIndexFacts?, table details: SQLServerTableDetails,
                              server: SQLServerServerInfo?, statisticKeptAsItIs: Bool? = nil) -> RelationalStructureSettings {
        let tableRef = details.details.object.ref
        let table = qualified(tableRef)
        let name = quote(index.name)
        let type = facts?.type ?? (index.isClustered ? 1 : 2)
        let isRowstore = type == 1 || type == 2
        let isColumnstore = type == 5 || type == 6
        let isMemoryOptimized = details.details.object.traits.contains(.memoryOptimized)
        var storage: [RelationalStructureFact] = []
        var options: [RelationalStructureFact] = []
        var settings: [RelationalStructureSetting] = []
        func fact(_ list: inout [RelationalStructureFact], _ group: String, _ title: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            list.append(RelationalStructureFact(group: group, title: title, value: value))
        }
        func set(_ option: String) -> String { "ALTER INDEX \(name) ON \(table) SET (\(option));" }
        func rebuild(_ option: String) -> String { "ALTER INDEX \(name) ON \(table) REBUILD WITH (\(option));" }
        func onOff(_ id: String, _ title: String, current: Bool, on: String, off: String, help: String, option: String, rebuilds: Bool = false) {
            settings.append(RelationalStructureSetting(
                id: id, group: "Options", title: title, help: help, current: current ? "ON" : "OFF",
                choices: [.init(id: "ON", title: on, statements: [rebuilds ? rebuild("\(option) = ON") : set("\(option) = ON")]),
                          .init(id: "OFF", title: off, statements: [rebuilds ? rebuild("\(option) = OFF") : set("\(option) = OFF")])],
                note: rebuilds ? "Changing it rebuilds the index." : nil))
        }

        fact(&options, "Index", "Kind", index.method.isEmpty ? (index.isClustered ? "Clustered" : "Nonclustered") : index.method.capitalized)
        fact(&options, "Index", "Keys", index.keys.map { $0.column + ($0.isDescending ? " (descending)" : "") }.joined(separator: ", "))
        fact(&options, "Index", "Included columns", index.includedColumns.joined(separator: ", "))
        fact(&options, "Index", "Filter", index.predicate)
        if index.isUnique { fact(&options, "Index", "Unique", "Yes") }
        fact(&options, "Index", "Made for", index.constraint.map { "The \(index.isPrimary ? "primary key" : "unique constraint") “\($0)”" })
        fact(&options, "Index", "XML index", facts?.xmlSecondaryType.map { "Secondary (\($0.capitalized)), on \(facts?.primaryXMLIndex ?? "")" })
        fact(&options, "Index", "Tessellation", facts?.tessellationScheme)
        fact(&options, "Index", "Vector index", facts?.vectorIndexType.map { kind in facts?.distanceMetric.map { "\(kind), \($0)" } ?? kind })
        if let order = facts?.columnstoreOrder, !order.isEmpty { fact(&options, "Index", "Ordered by", order.joined(separator: ", ")) }
        fact(&storage, "Storage", facts?.isPartitioned == true ? "Partition scheme" : "Filegroup", facts?.dataSpace)
        fact(&storage, "Storage", "Size", index.size.map(size))
        fact(&storage, "Storage", "Reads", index.scans.map { "\($0.formatted()) since the server’s statistics were last reset" })
        if let delay = facts?.compressionDelay { fact(&storage, "Storage", "Compression delay", "\(delay) minutes") }

        if isMemoryOptimized {
            if type == 7, let buckets = facts?.bucketCount {
                let choices = Set([buckets, buckets * 2, buckets * 4, max(buckets / 2, 1)]).sorted()
                settings.append(RelationalStructureSetting(
                    id: "bucketCount", group: "Options", title: "Buckets", help: "A hash index works best with one to two buckets for each distinct key.",
                    current: String(buckets),
                    choices: choices.map { count in
                        .init(id: String(count), title: count.formatted(),
                              statements: ["ALTER TABLE \(table) ALTER INDEX \(name) REBUILD WITH (BUCKET_COUNT = \(count));"])
                    },
                    runsAlone: true, note: "SQL Server rounds the count up to a power of two, and rebuilds the table to change it."))
            }
            return RelationalStructureSettings(storage: storage, options: options, settings: settings)
        }
        guard isRowstore || isColumnstore else { return RelationalStructureSettings(storage: storage, options: options, settings: settings) }

        settings.append(RelationalStructureSetting(
            id: "state", group: "State", title: "State",
            help: "A disabled index isn’t kept up to date or used; enabling it rebuilds it.", current: index.isValid ? "ENABLED" : "DISABLED",
            choices: [.init(id: "ENABLED", title: "Enabled", statements: ["ALTER INDEX \(name) ON \(table) REBUILD;"]),
                      .init(id: "DISABLED", title: "Disabled", statements: ["ALTER INDEX \(name) ON \(table) DISABLE;"])],
            note: index.isClustered ? "Disabling the clustered index makes the table unreadable until the index is rebuilt." : nil))
        if isRowstore {
            let current = facts?.fillFactor ?? 0
            var values = [0, 100, 95, 90, 80, 70, 60, 50]
            if !values.contains(current) { values.append(current) }
            settings.append(RelationalStructureSetting(
                id: "fillFactor", group: "Options", title: "Fill factor",
                help: "How full each page is filled when the index is built; space left over takes new rows without splitting pages.",
                current: String(current),
                choices: values.map { value in
                    .init(id: String(value), title: value == 0 ? "Server default" : "\(value)%", statements: [rebuild("FILLFACTOR = \(value)")])
                },
                note: "Changing it rebuilds the index."))
            onOff("padIndex", "Pad index", current: facts?.isPadded ?? false, on: "On", off: "Off",
                  help: "Leaves the same space free in the index’s upper pages as the fill factor leaves in its leaf pages.", option: "PAD_INDEX",
                  rebuilds: true)
            onOff("rowLocks", "Row locks", current: facts?.allowsRowLocks ?? true, on: "Allowed", off: "Not allowed",
                  help: "Whether SQL Server may lock single rows of the index.", option: "ALLOW_ROW_LOCKS")
            onOff("pageLocks", "Page locks", current: facts?.allowsPageLocks ?? true, on: "Allowed", off: "Not allowed",
                  help: "Whether SQL Server may lock pages of the index; without them, reorganizing the index isn’t possible.", option: "ALLOW_PAGE_LOCKS")
            if index.isUnique {
                onOff("ignoreDuplicates", "Duplicate keys", current: facts?.ignoresDuplicateKeys ?? false, on: "Ignored with a warning",
                      off: "Refused with an error", help: "What an INSERT of a duplicate key does: fail, or leave that row out.", option: "IGNORE_DUP_KEY")
            }
            let sequential = server.map { $0.isAzureSQLDatabase || $0.engineEdition.isCloud || $0.majorVersion >= 15 } ?? true
            if sequential {
                onOff("sequentialKey", "Sequential key", current: facts?.optimizesForSequentialKey ?? false, on: "Optimized", off: "Not optimized",
                      help: "Helps an index whose new keys always come last (an identity, a date), when many sessions insert at once.",
                      option: "OPTIMIZE_FOR_SEQUENTIAL_KEY")
            }
            let compression = (facts?.compression ?? "NONE").uppercased()
            if ["NONE", "ROW", "PAGE"].contains(compression) {
                settings.append(RelationalStructureSetting(
                    id: "compression", group: "Storage", title: "Compression", current: compression,
                    choices: ["NONE", "ROW", "PAGE"].map { value in
                        .init(id: value, title: value == "NONE" ? "None" : value.capitalized, statements: [rebuild("DATA_COMPRESSION = \(value)")])
                    },
                    note: "Changing it rebuilds the index."))
            }
        } else {
            let compression = (facts?.compression ?? "COLUMNSTORE").uppercased()
            if ["COLUMNSTORE", "COLUMNSTORE_ARCHIVE"].contains(compression) {
                settings.append(RelationalStructureSetting(
                    id: "compression", group: "Storage", title: "Compression", help: "Archival compression saves more space, for slower reads.",
                    current: compression,
                    choices: [("COLUMNSTORE", "Columnstore"), ("COLUMNSTORE_ARCHIVE", "Archival")].map { value, title in
                        .init(id: value, title: title, statements: [rebuild("DATA_COMPRESSION = \(value)")])
                    },
                    note: "Changing it rebuilds the index."))
            }
        }
        if let keepsStatistics = statisticKeptAsItIs {
            // STATISTICS_NORECOMPUTE reads the other way round: on keeps them as they are.
            settings.append(RelationalStructureSetting(
                id: "recomputeStatistics", group: "Options", title: "Statistics",
                help: "Whether SQL Server updates the index’s statistics as its rows change.", current: keepsStatistics ? "KEPT" : "UPDATED",
                choices: [.init(id: "UPDATED", title: "Updated automatically", statements: [set("STATISTICS_NORECOMPUTE = OFF")]),
                          .init(id: "KEPT", title: "Kept as they are", statements: [set("STATISTICS_NORECOMPUTE = ON")])]))
        }
        return RelationalStructureSettings(storage: storage, options: options, settings: settings)
    }

    // MARK: Statistics

    /// A statistic as the structure tab lists it.
    static func statistic(_ statistic: SQLServerStatistic) -> RelationalStatisticInfo {
        let origin: RelationalStatisticInfo.Origin = switch statistic.origin {
        case .index: .index
        case .automatic: .automatic
        case .user: .user
        }
        return RelationalStatisticInfo(name: statistic.name, columns: statistic.columns, origin: origin, filter: statistic.filter,
                                       noRecompute: statistic.noRecompute, isIncremental: statistic.isIncremental, lastUpdated: statistic.lastUpdated,
                                       rows: statistic.rows, rowsSampled: statistic.rowsSampled, steps: statistic.steps, modifications: statistic.modifications)
    }

    /// A statistic with its histogram and density vector.
    static func details(_ details: SQLServerStatisticDetails) -> RelationalStatisticDetails {
        RelationalStatisticDetails(
            statistic: statistic(details.statistic),
            histogram: details.histogram.map {
                RelationalHistogramStep(rangeHighKey: $0.rangeHighKey, rangeRows: $0.rangeRows, equalRows: $0.equalRows,
                                        distinctRangeRows: $0.distinctRangeRows, averageRangeRows: $0.averageRangeRows)
            },
            density: (details.densityVector ?? []).map { RelationalStatisticDensity(columns: $0.columns, density: $0.allDensity, averageLength: $0.averageLength) },
            note: details.note)
    }

    /// CREATE STATISTICS (with how it reads the rows), UPDATE STATISTICS (the scripting layer’s) and DROP STATISTICS.
    static func statisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] {
        switch action {
        case .create(let draft):
            var sql = "CREATE STATISTICS \(quote(draft.name)) ON \(qualified(table)) (" + draft.columns.map(quote).joined(separator: ", ") + ")"
            let filter = draft.filter.trimmingCharacters(in: .whitespacesAndNewlines)
            if !filter.isEmpty { sql += "\nWHERE " + filter }
            var options: [String] = []
            switch draft.sampling {
            case .automatic: break
            case .fullScan: options.append("FULLSCAN")
            case .percent(let value): options.append("SAMPLE \(percentText(value)) PERCENT")
            }
            if draft.noRecompute { options.append("NORECOMPUTE") }
            if draft.isIncremental { options.append("INCREMENTAL = ON") }
            if !options.isEmpty { sql += "\nWITH " + options.joined(separator: ", ") }
            return [sql + ";"]
        case .update(let name, let sampling):
            let kind: SQLServerStatistics.Sampling = switch sampling {
            case .automatic: .automatic
            case .fullScan: .fullScan
            case .percent(let value): .percent(value)
            }
            return [SQLServerStatistics.updateStatement(name, on: table, sampling: kind) + ";"]
        case .drop(let name):
            return ["DROP STATISTICS \(qualified(table)).\(quote(name));"]
        }
    }

    /// A percentage without trailing zeros: "25", "12.5".
    static func percentText(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...4)).locale(Locale(identifier: "en_US_POSIX")))
    }

    // MARK: Triggers

    /// ENABLE or DISABLE TRIGGER for a table’s trigger (it’s in the table’s schema).
    static func triggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String] {
        ["\(enable ? "ENABLE" : "DISABLE") TRIGGER \(qualified(table.schema, trigger)) ON \(qualified(table));"]
    }

    // MARK: New objects

    /// The kinds of object New Object ▸ makes with SQL Server’s own sheets.
    static let newObjectKinds: Set<String> = ["sequence", "synonym", "type", "statistics"]

    /// CREATE SEQUENCE, CREATE SYNONYM or CREATE TYPE … FROM for a sheet’s draft, checked first.
    static func newObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        switch draft {
        case .sequence(let sequence):
            let name = try objectName(sequence.schema, sequence.name, kind: "sequence")
            let type = sequence.type.trimmingCharacters(in: .whitespaces)
            guard isSequenceType(type) else {
                throw RelationalStructureError("A sequence’s type is tinyint, smallint, int, bigint, or decimal or numeric with a scale of 0.")
            }
            var lines = ["CREATE SEQUENCE \(name)", "    AS \(type)"]
            let start = sequence.start.trimmingCharacters(in: .whitespaces)
            let increment = sequence.increment.trimmingCharacters(in: .whitespaces)
            if !start.isEmpty {
                guard isWholeNumber(start) else { throw RelationalStructureError("Enter the first number as a whole number, such as 1.") }
                lines.append("    START WITH \(start)")
            }
            guard isWholeNumber(increment), Int64(increment) != 0 else { throw RelationalStructureError("Enter the step as a whole number other than 0, such as 1.") }
            lines.append("    INCREMENT BY \(increment)")
            for (value, word) in [(sequence.minimum, "MINVALUE"), (sequence.maximum, "MAXVALUE")] {
                let text = value.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                guard isWholeNumber(text) else { throw RelationalStructureError("Enter the smallest and largest numbers as whole numbers, or leave them empty.") }
                lines.append("    \(word) \(text)")
            }
            lines.append(sequence.cycles ? "    CYCLE" : "    NO CYCLE")
            let cache = sequence.cache.trimmingCharacters(in: .whitespaces)
            if cache == "0" {
                lines.append("    NO CACHE")
            } else if !cache.isEmpty {
                guard let count = Int(cache), count > 0 else { throw RelationalStructureError("Enter how many numbers to keep ready as a whole number, or 0 for none.") }
                lines.append("    CACHE \(count)")
            }
            return [lines.joined(separator: "\n") + ";"]
        case .synonym(let synonym):
            let name = try objectName(synonym.schema, synonym.name, kind: "synonym")
            let parts = try targetParts(synonym.target)
            return ["CREATE SYNONYM \(name) FOR " + parts.map(quote).joined(separator: ".") + ";"]
        case .type(let type):
            let name = try objectName(type.schema, type.name, kind: "type")
            let base = type.baseType.trimmingCharacters(in: .whitespaces)
            guard !base.isEmpty, base.unicodeScalars.allSatisfy({ $0.properties.isAlphabetic || $0.properties.numericType != nil || " _(),".unicodeScalars.contains($0) }) else {
                throw RelationalStructureError("Enter the base type as SQL Server writes it, such as nvarchar(50) or decimal(10, 2).")
            }
            return ["CREATE TYPE \(name) FROM \(base) \(type.isNullable ? "NULL" : "NOT NULL");"]
        }
    }

    /// `[schema].[name]`, once the name is checked.
    private static func objectName(_ schema: String, _ name: String, kind: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw RelationalStructureError("Enter a name for the \(kind).") }
        guard trimmed.count <= 128 else { throw RelationalStructureError("SQL Server names are at most 128 characters long.") }
        guard !schema.isEmpty else { throw RelationalStructureError("Choose the schema the \(kind) goes in.") }
        return qualified(schema, trimmed)
    }

    /// The parts of a synonym’s target, brackets taken off: one to four of server, database, schema and object. It’s read
    /// scalar by scalar, as the server does: a mark joined to a bracket or a dot doesn’t hide it.
    static func targetParts(_ target: String) throws -> [String] {
        var parts: [String] = []
        var current = ""
        var inBrackets = false
        let scalars = Array(target.trimmingCharacters(in: .whitespaces).unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if inBrackets {
                if scalar == "]" {
                    if index + 1 < scalars.count, scalars[index + 1] == "]" {
                        current.unicodeScalars.append("]")
                        index += 2
                        continue
                    }
                    inBrackets = false
                } else {
                    current.unicodeScalars.append(scalar)
                }
            } else if scalar == "[" {
                inBrackets = true
            } else if scalar == "." {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.unicodeScalars.append(scalar)
            }
            index += 1
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        guard !inBrackets, (1...4).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }) else {
            throw RelationalStructureError("Enter the object the synonym names as schema.name, or with its database (and server) before it, such as archive.dbo.Orders.")
        }
        return parts
    }

    private static func isWholeNumber(_ text: String) -> Bool {
        let digits = text.hasPrefix("-") ? text.dropFirst() : Substring(text)
        return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
    }

    private static func isSequenceType(_ type: String) -> Bool {
        let lowered = type.lowercased().replacingOccurrences(of: " ", with: "")
        if ["tinyint", "smallint", "int", "bigint", "decimal", "numeric"].contains(lowered) { return true }
        for base in ["decimal(", "numeric("] where lowered.hasPrefix(base) && lowered.hasSuffix(")") {
            let inside = lowered.dropFirst(base.count).dropLast().split(separator: ",")
            if inside.count == 1, Int(inside[0]) != nil { return true }
            if inside.count == 2, Int(inside[0]) != nil, inside[1] == "0" { return true }
        }
        return false
    }

    // MARK: Templates

    /// The built-in template a kind of code object starts from, with the schema (and table) as its parameters’
    /// defaults, so Specify Values offers them.
    static func template(_ kind: String, schema: String, table: RelationalObjectRef?, server: SQLServerServerInfo?) -> String? {
        let id: String
        switch kind {
        case "procedure": id = "create-procedure"
        case "function": id = "create-scalar-function"
        case "trigger": id = "create-dml-trigger"
        case "view": id = "create-view"
        default: return nil
        }
        guard let template = SQLServerTemplates.builtIn.first(where: { $0.id == id }), template.isAvailable(on: server) else { return nil }
        var defaults = ["schema_name": schema]
        if let table { defaults["table_name"] = table.name }
        return withDefaults(defaults, in: template.text)
    }

    /// The text with the named parameters’ defaults changed: `<schema_name, sysname, dbo>` becomes
    /// `<schema_name, sysname, sales>`. A `<`, a `>` or a line break of a default is a space: it would end the parameter, or
    /// start a `GO` line.
    static func withDefaults(_ defaults: [String: String], in text: String) -> String {
        let defaults = defaults.mapValues { value in
            String(String.UnicodeScalarView(value.unicodeScalars.map { $0 == "<" || $0 == ">" || Character($0).isNewline ? " " : $0 }))
        }
        let replacements = SQLServerTemplates.parameters(in: text).filter { defaults[$0.name] != nil }
            .flatMap { parameter in parameter.ranges.map { (range: $0, text: "<\(parameter.name), \(parameter.type), \(defaults[parameter.name] ?? "")>") } }
            .sorted { $0.range.location > $1.range.location }
        let result = NSMutableString(string: text)
        for replacement in replacements { result.replaceCharacters(in: replacement.range, with: replacement.text) }
        return result as String
    }

    // MARK: Script targets

    /// The servers a DDL tab can script for: this one, then SQL Server 2025 down to 2016 and Azure SQL Database.
    static func scriptTargets(server: SQLServerServerInfo?) -> [RelationalScriptTarget] {
        let own = SQLServerScriptTarget(server: server)
        return [RelationalScriptTarget(version: nil, title: "This Server (\(own.displayName))")]
            + SQLServerScriptTarget.choices.map { RelationalScriptTarget(version: $0.majorVersion, title: $0.displayName) }
    }

    // MARK: Diagrams

    /// The shared diagram of SQL Server’s.
    static func diagram(_ diagram: SQLServerERDiagram, schema: String?) -> RelationalDiagramData {
        RelationalDiagramData(
            database: diagram.database, schema: schema,
            tables: diagram.tables.map { table in
                RelationalDiagramData.Table(
                    ref: table.ref, badges: RelationalDiagramData.badges(of: table.traits),
                    columns: table.columns.map {
                        RelationalDiagramData.Column(name: $0.name, typeName: $0.typeName, isNullable: $0.isNullable, isPrimaryKey: $0.isPrimaryKey,
                                                     isForeignKey: $0.isForeignKey, isIdentity: $0.isIdentity, isComputed: $0.isComputed)
                    },
                    estimatedRows: table.estimatedRows, comment: table.comment, isNeighbor: table.isNeighbor)
            },
            relationships: diagram.relationships.map { relationship in
                RelationalDiagramData.Relationship(
                    name: relationship.name, from: relationship.from, fromColumns: relationship.fromColumns, to: relationship.to,
                    toColumns: relationship.toColumns, fromIsMany: relationship.fromCardinality == .many,
                    toIsOptional: relationship.toCardinality == .zeroOrOne, isEnforced: relationship.isEnforced, onDelete: relationship.onDelete)
            })
    }
}
