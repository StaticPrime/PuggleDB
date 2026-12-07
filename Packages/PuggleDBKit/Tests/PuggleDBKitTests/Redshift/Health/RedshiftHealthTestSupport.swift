import Foundation
@testable import PuggleDBKit

/// Results and sessions for Table Health's tests: system views' rows as Redshift sends them (text, padded CHAR values,
/// NULLs), and a scripted Redshift session.
enum RedshiftHealthTestRows {
    static let text = RelationalColumnType(name: "text", category: .text)

    /// A result with these columns, all text, and rows.
    static func result(_ columns: [String], _ rows: [[String?]]) -> RelationalResult {
        RelationalResult(columns: columns.map { RelationalColumn(name: $0, type: text) }, rows: rows, rowsAffected: rows.count,
                         summary: "SELECT \(rows.count)")
    }

    /// A result set's events, as a Redshift connection sends them.
    static func events(_ columns: [String], _ rows: [[String?]]) -> [RelationalEvent] {
        [.columns(columns.map { RelationalColumn(name: $0, type: text) }), .rows(RelationalRowBatch(rows: rows)),
         .resultEnded(rowCount: rows.count, summary: "SELECT \(rows.count)")]
    }

    /// A notice as Redshift sends one.
    static func info(_ text: String) -> RelationalMessage {
        RelationalMessage(severity: .info, code: "00000", message: text)
    }

    /// An error as Redshift sends one.
    static func error(_ text: String, code: String = "XX000") -> RelationalMessage {
        RelationalMessage(severity: .error, code: code, message: text)
    }

    /// A scripted Redshift session that answers with `respond`.
    static func session(isReadOnly: Bool = false, respond: @escaping ScriptedRelationalSession.Responder) -> ScriptedRelationalSession {
        ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), serverDescription: "Redshift 1.0.77467", serverVersion: "1.0.77467",
                                  user: "puggle_admin", isReadOnly: isReadOnly, defaultDatabase: "dev",
                                  databases: [RelationalDatabase(name: "dev")], respond: respond)
    }

    /// A table's name as Redshift's dialect writes it in a statement: `public.sales`, quoted where it needs it.
    static func name(_ schema: String, _ table: String) -> String {
        RedshiftDialect().qualifiedName(RelationalObjectRef(database: "", schema: schema, name: table))
    }

    /// A UTC date.
    static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)) ?? .distantPast
    }
}

/// Writes ALTER TABLE statements the simplest way, one change each, and keeps what it was asked: the stand-in for
/// Redshift's DDL area in these tests.
final class RedshiftHealthTestWriter: RedshiftHealthAlterWriting, @unchecked Sendable {
    // Unchecked: `asked` is only touched under `lock`.
    private let lock = NSLock()
    private var asked: [(RelationalObjectRef, [RedshiftHealthAlteration])] = []
    private let refuses: Bool

    init(refuses: Bool = false) {
        self.refuses = refuses
    }

    var requests: [(table: RelationalObjectRef, changes: [RedshiftHealthAlteration])] {
        lock.withLock { asked.map { (table: $0.0, changes: $0.1) } }
    }

    func statements(altering table: RelationalObjectRef, with changes: [RedshiftHealthAlteration]) -> [String] {
        lock.withLock { asked.append((table, changes)) }
        guard !refuses else { return [] }
        let name = RedshiftDialect().qualifiedName(RelationalObjectRef(database: "", schema: table.schema, name: table.name))
        return changes.map { change in
            switch change {
            case .encoding(let column, let encoding): "ALTER TABLE \(name) ALTER COLUMN \(column) ENCODE \(encoding)"
            case .distributionKey(let column): "ALTER TABLE \(name) ALTER DISTSTYLE KEY DISTKEY \(column)"
            case .distributionStyle(let style): "ALTER TABLE \(name) ALTER DISTSTYLE \(style?.rawValue ?? "AUTO")"
            case .sortKey(let columns, _): "ALTER TABLE \(name) ALTER SORTKEY (\(columns.joined(separator: ", ")))"
            case .sortKeyAuto: "ALTER TABLE \(name) ALTER SORTKEY AUTO"
            case .sortKeyNone: "ALTER TABLE \(name) ALTER SORTKEY NONE"
            case .encodeAuto: "ALTER TABLE \(name) ALTER ENCODE AUTO"
            }
        }
    }
}
