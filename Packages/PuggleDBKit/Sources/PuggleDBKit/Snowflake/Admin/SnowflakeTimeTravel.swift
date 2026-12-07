import Foundation

/// What Time Travel works on: a table, a schema or a database, by name.
public struct SnowflakeTimeTravelTarget: Hashable, Sendable, Identifiable {
    public enum Kind: String, CaseIterable, Hashable, Sendable {
        case table = "TABLE", schema = "SCHEMA", database = "DATABASE"

        public var title: String {
            switch self {
            case .table: "Table"
            case .schema: "Schema"
            case .database: "Database"
            }
        }
    }

    public var kind: Kind
    /// The database it is, or is in.
    public var database: String
    /// A table's schema; empty for a schema or a database.
    public var schema: String
    /// The table's, the schema's or the database's own name.
    public var name: String
    /// A table's kind as the explorer gives it (`Permanent`, `Transient`, `Dynamic`…); nil when it isn't known.
    public var tableKind: String?

    public static func table(_ ref: RelationalObjectRef, tableKind: String? = nil) -> Self {
        Self(kind: .table, database: ref.database, schema: ref.schema, name: ref.name, tableKind: tableKind)
    }

    public static func schema(_ name: String, in database: String) -> Self {
        Self(kind: .schema, database: database, schema: "", name: name)
    }

    public static func database(_ name: String) -> Self {
        Self(kind: .database, database: name, schema: "", name: name)
    }

    public var id: String { kind.rawValue + "\u{0}" + parts.joined(separator: "\u{0}") }

    /// [database, schema, table], [database, schema] or [database].
    var parts: [String] {
        switch kind {
        case .table: [database, schema, name]
        case .schema: [database, name]
        case .database: [name]
        }
    }

    /// As SQL names it: `SHOP.PUBLIC.ORDERS`, `SHOP.PUBLIC`, `SHOP`.
    public var qualifiedName: String { SnowflakeNames.qualified(parts) }

    /// As the explorer shows it: "SHOP.PUBLIC.ORDERS".
    public var displayName: String { parts.joined(separator: ".") }

    /// The same kind of thing beside it, with another name.
    public func renamed(_ newName: String) -> Self {
        var copy = self
        copy.name = newName
        if kind == .database { copy.database = newName }
        return copy
    }

    /// The words DDL names it with: "TABLE", "DYNAMIC TABLE", "SCHEMA", "DATABASE".
    var ddlWords: String {
        guard kind == .table else { return kind.rawValue }
        switch tableKind.flatMap(SnowflakeTableKind.init(rawValue:)) {
        case .dynamic?: return "DYNAMIC TABLE"
        case .iceberg?: return "ICEBERG TABLE"
        default: return "TABLE"
        }
    }

    var lowercasedKind: String { ddlWords.lowercased() }
}

/// A point in an object's past, as Time Travel's AT and BEFORE take it: a time, so long ago, or a statement (by its query
/// ID).
public struct SnowflakeTimeTravelPoint: Hashable, Sendable {
    public enum Anchor: String, CaseIterable, Hashable, Sendable {
        /// As it was at the point (a statement's changes included).
        case at = "AT"
        /// As it was just before it (a statement's changes left out).
        case before = "BEFORE"
    }

    public enum Reference: Hashable, Sendable {
        case timestamp(Date)
        /// So many seconds ago.
        case secondsAgo(Int)
        /// A statement's query ID.
        case statement(String)
    }

    public var anchor: Anchor
    public var reference: Reference

    public init(_ anchor: Anchor = .at, _ reference: Reference) {
        self.anchor = anchor
        self.reference = reference
    }

    /// `AT(TIMESTAMP => TO_TIMESTAMP_TZ('2026-12-06 09:30:00.000 -08:00', …))`, `AT(OFFSET => -3600)`,
    /// `BEFORE(STATEMENT => '01b…')`; the time written in `timeZone`.
    public func clause(timeZone: TimeZone = .current) -> String {
        let argument = switch reference {
        case .timestamp(let date): "TIMESTAMP => " + SnowflakeQueryHistory.timestamp(date, in: timeZone, as: "TIMESTAMP_TZ")
        case .secondsAgo(let seconds): "OFFSET => -\(max(seconds, 0))"
        case .statement(let id): "STATEMENT => " + SnowflakeNames.literal(id.trimmingCharacters(in: .whitespaces))
        }
        return anchor.rawValue + "(" + argument + ")"
    }

    /// Why the point can't be written, in a sentence; nil when it can.
    public func problem(now: Date = Date()) -> String? {
        switch reference {
        case .timestamp(let date) where date > now: "That time hasn't come yet: Time Travel looks back."
        case .secondsAgo(let seconds) where seconds <= 0: "Look back at least a second."
        case .statement(let id) where id.trimmingCharacters(in: .whitespaces).isEmpty: "Paste the statement's query ID (Query History shows it)."
        default: nil
        }
    }

    /// "at 9:30 on 6 Dec", "before statement 01b2…", "as of 1 h ago", for review titles.
    public func description(timeZone: TimeZone = .current) -> String {
        let anchorWord = anchor == .at ? "at" : "just before"
        switch reference {
        case .timestamp(let date): return anchorWord + " " + SnowflakeQueryHistory.text(of: date, in: timeZone)
        case .secondsAgo(let seconds): return (anchor == .at ? "" : "just before ") + SnowflakeWarehouses.durationText(seconds) + " ago"
        case .statement(let id): return anchorWord + " statement " + id
        }
    }
}

/// A table, schema or database that was dropped, as SHOW … HISTORY lists it, which UNDROP can bring back until its
/// retention has passed.
public struct SnowflakeDroppedObject: Hashable, Sendable, Identifiable {
    public var target: SnowflakeTimeTravelTarget
    public var droppedOn: Date?
    /// As SHOW gave it.
    public var droppedOnText: String
    public var createdOnText: String
    /// Days its data is kept after it's dropped; nil when SHOW didn't say.
    public var retentionDays: Int?
    public var owner: String
    public var comment: String
    /// A table's rows and bytes when it was dropped.
    public var rows: Int64?
    public var bytes: Int64?

    public init(target: SnowflakeTimeTravelTarget, droppedOn: Date?, droppedOnText: String = "", createdOnText: String = "", retentionDays: Int? = nil,
                owner: String = "", comment: String = "", rows: Int64? = nil, bytes: Int64? = nil) {
        self.target = target
        self.droppedOn = droppedOn
        self.droppedOnText = droppedOnText
        self.createdOnText = createdOnText
        self.retentionDays = retentionDays
        self.owner = owner
        self.comment = comment
        self.rows = rows
        self.bytes = bytes
    }

    /// Each version dropped is one: its kind, name and when it was dropped.
    public var id: String { target.id + "\u{0}" + droppedOnText }

    /// When its retention ends, and UNDROP can't bring it back.
    public var restorableUntil: Date? {
        guard let droppedOn, let retentionDays else { return nil }
        return droppedOn.addingTimeInterval(Double(retentionDays) * 86_400)
    }

    /// Whether UNDROP can still bring it back at `now`, as far as its retention says.
    public func isRestorable(now: Date = Date()) -> Bool {
        restorableUntil.map { $0 > now } ?? true
    }
}

/// What SHOW … HISTORY listed: the dropped versions, and the names in use now (an UNDROP can't take one).
public struct SnowflakeTimeTravelListing: Hashable, Sendable {
    public var dropped: [SnowflakeDroppedObject] = []
    /// The objects there now, by `SnowflakeTimeTravelTarget.id`.
    public var current: Set<String> = []
    /// A SHOW gave 10,000 rows (`pageSize`), the most it gives at once: there may be more.
    public var isCut = false
    /// The most rows a SHOW … HISTORY gives.
    public static var pageSize: Int { SnowflakeShowCommands.pageSize }

    public init(dropped: [SnowflakeDroppedObject] = [], current: Set<String> = [], isCut: Bool = false) {
        self.dropped = dropped
        self.current = current
        self.isCut = isCut
    }

    /// Another listing's too, the dropped versions kept newest first.
    public mutating func add(_ other: SnowflakeTimeTravelListing) {
        dropped += other.dropped
        dropped.sort { ($0.droppedOn ?? .distantPast) > ($1.droppedOn ?? .distantPast) }
        current.formUnion(other.current)
        isCut = isCut || other.isCut
    }

    /// Whether an object of the target's kind and name is there now.
    public func isTaken(_ target: SnowflakeTimeTravelTarget) -> Bool {
        current.contains(target.withoutTableKind.id)
    }

    /// A name for the object there now, to move it aside: `ORDERS_BEFORE_UNDROP`, then `…_2`… until one is free.
    public func freeName(for target: SnowflakeTimeTravelTarget) -> String {
        let base = target.name + "_BEFORE_UNDROP"
        var candidate = base
        var number = 2
        while isTaken(target.renamed(candidate)) {
            candidate = base + "_\(number)"
            number += 1
        }
        return candidate
    }
}

extension SnowflakeTimeTravelTarget {
    var withoutTableKind: Self {
        var copy = self
        copy.tableKind = nil
        return copy
    }
}

/// A Time Travel retention: how many days an object's changed and dropped data is kept, and where that's set.
public struct SnowflakeRetention: Hashable, Sendable {
    public var days: Int
    /// "TABLE", "SCHEMA", "DATABASE", "ACCOUNT", or empty for Snowflake's default.
    public var level: String
    public var defaultDays: Int?

    public init(days: Int, level: String = "", defaultDays: Int? = nil) {
        self.days = days
        self.level = level
        self.defaultDays = defaultDays
    }

    /// Whether the object itself sets it (rather than taking its schema's, database's or account's).
    public func isSetOn(_ kind: SnowflakeTimeTravelTarget.Kind) -> Bool { level.uppercased() == kind.rawValue }

    /// "1 day, from the account", "7 days, set on the table", "0 days (Time Travel off)".
    public func description(for kind: SnowflakeTimeTravelTarget.Kind) -> String {
        var text = days == 1 ? "1 day" : "\(days) days"
        if days == 0 { text += " (Time Travel off)" }
        let where_ = level.uppercased()
        if where_ == kind.rawValue {
            text += ", set on the \(kind.title.lowercased())"
        } else if !where_.isEmpty {
            text += ", from the " + where_.lowercased()
        } else {
            text += ", Snowflake's default"
        }
        return text
    }
}

/// Snowflake's Time Travel: dropped tables, schemas and databases (SHOW … HISTORY, which needs no warehouse) and UNDROP,
/// clones of them now or at a point in their past, a table's rows as they were (SELECT … AT, which needs one), and the
/// retention that says how far back each goes.
public enum SnowflakeTimeTravel {
    // MARK: Dropped objects

    /// SHOW … HISTORY: dropped databases in the account, a database's dropped schemas, or the dropped tables of a database
    /// (or one schema).
    public static func historySQL(_ kind: SnowflakeTimeTravelTarget.Kind, database: String = "", schema: String = "") -> String {
        switch kind {
        case .database: "SHOW DATABASES HISTORY LIMIT \(SnowflakeShowCommands.pageSize)"
        case .schema: "SHOW SCHEMAS HISTORY IN " + SnowflakeShowCommands.databaseScope(database) + " LIMIT \(SnowflakeShowCommands.pageSize)"
        case .table:
            "SHOW TABLES HISTORY IN " + (schema.isEmpty ? SnowflakeShowCommands.databaseScope(database) : SnowflakeShowCommands.schemaScope(database, schema))
                + " LIMIT \(SnowflakeShowCommands.pageSize)"
        }
    }

    /// The dropped versions and the objects there now in a SHOW … HISTORY result (`dropped_on` is empty for those).
    public static func listing(_ kind: SnowflakeTimeTravelTarget.Kind, from result: RelationalResult) -> SnowflakeTimeTravelListing {
        let columns = result.columns.map { $0.name.lowercased() }
        var listing = SnowflakeTimeTravelListing(isCut: result.rows.count >= SnowflakeShowCommands.pageSize)
        for row in result.rows.map({ SnowflakeShowRow(columns: columns, row: $0) }) where !row.name.isEmpty {
            let target: SnowflakeTimeTravelTarget = switch kind {
            case .database: .database(row.name)
            case .schema: .schema(row.name, in: row.text("database_name") ?? "")
            case .table:
                .table(RelationalObjectRef(database: row.text("database_name") ?? "", schema: row.text("schema_name") ?? "", name: row.name),
                       tableKind: SnowflakeTableKind(kind: row["kind"], flags: Dictionary(uniqueKeysWithValues: ["is_dynamic", "is_external", "is_iceberg",
                                                                                                                 "is_hybrid", "is_event"].map { ($0, row[$0]) })).rawValue)
            }
            guard let dropped = row.text("dropped_on"), dropped.lowercased() != "null" else {
                listing.current.insert(target.withoutTableKind.id)
                continue
            }
            listing.dropped.append(SnowflakeDroppedObject(
                target: target, droppedOn: SnowflakeQueryHistory.date(dropped), droppedOnText: dropped, createdOnText: row.text("created_on") ?? "",
                retentionDays: row.int64("retention_time").map(Int.init), owner: row.text("owner") ?? "", comment: row["comment"] ?? "",
                rows: kind == .table ? row.int64("rows") : nil, bytes: kind == .table ? row.int64("bytes") : nil))
        }
        listing.dropped.sort { ($0.droppedOn ?? .distantPast) > ($1.droppedOn ?? .distantPast) }
        return listing
    }

    /// The dropped objects in reach: the account's databases, and with a database its schemas and tables (one schema's
    /// tables with `schema`).
    public static func dropped(database: String?, schema: String = "", on session: any RelationalSession) async throws -> SnowflakeTimeTravelListing {
        var listing = listing(.database, from: try await session.query(historySQL(.database), in: ""))
        if let database, !database.isEmpty {
            if schema.isEmpty { listing.add(Self.listing(.schema, from: try await session.query(historySQL(.schema, database: database), in: ""))) }
            listing.add(Self.listing(.table, from: try await session.query(historySQL(.table, database: database, schema: schema), in: "")))
        }
        return listing
    }

    /// UNDROP, after renaming the object there now to `renamingCurrentTo` when it's given.
    public static func undrop(_ target: SnowflakeTimeTravelTarget, renamingCurrentTo newName: String? = nil) -> [String] {
        var statements: [String] = []
        if let newName = newName?.trimmingCharacters(in: .whitespaces), !newName.isEmpty { statements.append(rename(target, to: newName)) }
        statements.append("UNDROP \(target.ddlWords) \(target.qualifiedName)")
        return statements
    }

    /// ALTER … RENAME TO, the new name in the same schema (or database).
    public static func rename(_ target: SnowflakeTimeTravelTarget, to newName: String) -> String {
        "ALTER \(target.ddlWords) \(target.qualifiedName) RENAME TO \(target.renamed(newName).qualifiedName)"
    }

    /// What to know before UNDROP runs.
    public static func undropNotes(_ object: SnowflakeDroppedObject, listing: SnowflakeTimeTravelListing, renamesCurrent: Bool) -> [String] {
        var notes: [String] = []
        let target = object.target
        let versions = listing.dropped.filter { $0.target.withoutTableKind == target.withoutTableKind }
        if versions.count > 1, let newest = versions.max(by: { ($0.droppedOn ?? .distantPast) < ($1.droppedOn ?? .distantPast) }), newest != object {
            notes.append("UNDROP brings back the \(target.kind.title.lowercased()) dropped last of the \(versions.count) named \(target.name): to reach an older one, "
                + "restore the newer ones and rename them first.")
        }
        if renamesCurrent {
            notes.append("The \(target.kind.title.lowercased()) named \(target.name) now is renamed first, as UNDROP can't take a name in use.")
        } else if listing.isTaken(target) {
            notes.append("A \(target.kind.title.lowercased()) named \(target.name) is there now: UNDROP fails unless it's renamed first.")
        }
        switch target.kind {
        case .database: notes.append("Its schemas and tables come back with it.")
        case .schema: notes.append("Its tables and other objects come back with it.")
        case .table: notes.append("Its rows, and the grants it had, come back with it.")
        }
        notes.append("Restoring needs no warehouse, and uses no credits.")
        return notes
    }

    // MARK: Clones

    /// CREATE … CLONE, of the object now or at a point in its past. A table clone can copy the table's grants; a schema's
    /// or database's can leave out tables whose retention doesn't reach back to the point.
    public static func clone(_ source: SnowflakeTimeTravelTarget, as name: String, at point: SnowflakeTimeTravelPoint? = nil, copyGrants: Bool = false,
                             ignoreTablesWithInsufficientRetention: Bool = false, timeZone: TimeZone = .current) -> String {
        let target = source.renamed(name.trimmingCharacters(in: .whitespaces))
        var sql = "CREATE \(source.ddlWords) \(target.qualifiedName) CLONE \(source.qualifiedName)"
        if let point { sql += " " + point.clause(timeZone: timeZone) }
        if source.kind == .table, copyGrants { sql += " COPY GRANTS" }
        if source.kind != .table, point != nil, ignoreTablesWithInsufficientRetention { sql += " IGNORE TABLES WITH INSUFFICIENT DATA RETENTION" }
        return sql
    }

    /// What to know before a clone is made.
    public static func cloneNotes(_ source: SnowflakeTimeTravelTarget, at point: SnowflakeTimeTravelPoint?) -> [String] {
        var notes = ["A clone shares its source's storage until one of them changes: it costs nothing more until then, and making it needs no warehouse."]
        if point != nil {
            notes.append("The point must be within the source's Time Travel retention" + (source.kind == .table ? "." : " (each table's, for the tables in it)."))
        }
        switch source.kind {
        case .table: notes.append("The clone has the table's rows, columns and clustering, but not its grants unless they're copied.")
        case .schema, .database:
            notes.append("Its objects are cloned with it, with their grants; the \(source.kind.title.lowercased())'s own grants aren't.")
        }
        return notes
    }

    // MARK: A table as it was

    /// `SELECT * FROM … AT(…)`: a table's rows as they were (read-only), at most `limit`. It runs on the session's
    /// warehouse.
    public static func selectSQL(of table: RelationalObjectRef, at point: SnowflakeTimeTravelPoint, limit: Int = 1000, timeZone: TimeZone = .current) -> String {
        "SELECT * FROM \(SnowflakeNames.qualified(table)) \(point.clause(timeZone: timeZone)) LIMIT \(max(limit, 1))"
    }

    // MARK: Retention

    public static let retentionParameter = "DATA_RETENTION_TIME_IN_DAYS"

    /// SHOW PARAMETERS for the object's retention, with where it's set (no warehouse needed).
    public static func retentionSQL(_ target: SnowflakeTimeTravelTarget) -> String {
        "SHOW PARAMETERS LIKE '\(retentionParameter)' IN \(target.kind.rawValue) \(target.qualifiedName)"
    }

    public static func retention(from result: RelationalResult) -> SnowflakeRetention? {
        let columns = result.columns.map { $0.name.lowercased() }
        for row in result.rows.map({ SnowflakeShowRow(columns: columns, row: $0) }) where (row["key"] ?? "").uppercased() == retentionParameter {
            guard let days = row.int64("value") else { continue }
            return SnowflakeRetention(days: Int(days), level: row.text("level") ?? "", defaultDays: row.int64("default").map(Int.init))
        }
        return nil
    }

    public static func retention(of target: SnowflakeTimeTravelTarget, on session: any RelationalSession) async throws -> SnowflakeRetention? {
        retention(from: try await session.query(retentionSQL(target), in: ""))
    }

    /// ALTER … SET DATA_RETENTION_TIME_IN_DAYS, or UNSET with nil (the object then takes its schema's, database's or
    /// account's).
    public static func setRetention(_ target: SnowflakeTimeTravelTarget, days: Int?) -> String {
        let head = "ALTER \(target.ddlWords) \(target.qualifiedName) "
        return days.map { head + "SET \(retentionParameter) = \($0)" } ?? head + "UNSET \(retentionParameter)"
    }

    /// Why a retention can't be set, in a sentence; nil when it can (Snowflake still refuses more than its edition allows).
    public static func retentionProblem(_ target: SnowflakeTimeTravelTarget, days: Int?) -> String? {
        let kind = target.tableKind.flatMap(SnowflakeTableKind.init(rawValue:))
        if kind == .external { return "External tables keep no Time Travel." }
        guard let days else { return nil }
        if days < 0 || days > 90 { return "Retention is from 0 to 90 days." }
        if days > 1, kind == .transient || kind == .temporary { return "Transient and temporary tables keep at most 1 day." }
        return nil
    }

    /// What to know before a retention changes.
    public static func retentionNotes(_ target: SnowflakeTimeTravelTarget, from old: SnowflakeRetention?, to days: Int?) -> [String] {
        var notes: [String] = []
        let what = target.kind == .table ? "the table" : "the \(target.kind.title.lowercased()) and what's in it"
        if let days {
            if days == 0 {
                notes.append("0 days turns Time Travel off for \(what): changed rows can't be read as they were, and once dropped it can't be restored.")
            } else if let old, days < old.days {
                notes.append("Data older than \(days == 1 ? "1 day" : "\(days) days") leaves Time Travel: it can't be read or restored after that.")
            } else {
                notes.append("Snowflake keeps changed and dropped data \(days == 1 ? "1 day" : "\(days) days"), stored (and billed as storage) meanwhile.")
            }
            if days > 1 { notes.append("More than 1 day needs Enterprise Edition or above.") }
        } else {
            notes.append("UNSET: it takes its " + (target.kind == .table ? "schema's" : target.kind == .schema ? "database's" : "account's") + " retention again.")
        }
        if target.kind != .table { notes.append("Objects in it that set their own retention keep theirs.") }
        let kind = target.tableKind.flatMap(SnowflakeTableKind.init(rawValue:))
        if kind != .transient, kind != .temporary {
            notes.append("After it, Fail-safe keeps permanent tables' data 7 more days, which only Snowflake Support can recover.")
        }
        return notes
    }
}
