import Foundation

/// A whole table as a MySQL New Table form describes it, written as one CREATE TABLE: its columns (with which are
/// invisible), primary key, indexes, unique keys, foreign keys and checks, its options and its partitioning. Columns
/// carry MySQL’s attributes as the shared drafts do (AUTO_INCREMENT as `identity`, `SRID n` in the type,
/// `… ON UPDATE …` in the default).
public struct MySQLTableDraft: Hashable, Sendable {
    public var table: RelationalObjectRef
    public var columns: [RelationalColumnDraft]
    /// The columns left out of `SELECT *` (8.0.23), by name.
    public var invisibleColumns: Set<String>
    /// The primary key’s columns, in order; empty for none.
    public var primaryKey: [String]
    public var indexes: [RelationalIndexDraft]
    /// Unique keys, foreign keys and checks.
    public var constraints: [RelationalConstraintDraft]
    public var options: MySQLTableOptions
    /// The `PARTITION BY …` clause as written; empty for none.
    public var partitioning: String
    /// CREATE TABLE IF NOT EXISTS.
    public var ifNotExists: Bool

    public init(table: RelationalObjectRef, columns: [RelationalColumnDraft], invisibleColumns: Set<String> = [], primaryKey: [String] = [],
                indexes: [RelationalIndexDraft] = [], constraints: [RelationalConstraintDraft] = [], options: MySQLTableOptions = MySQLTableOptions(),
                partitioning: String = "", ifNotExists: Bool = false) {
        self.table = table
        self.columns = columns
        self.invisibleColumns = invisibleColumns
        self.primaryKey = primaryKey
        self.indexes = indexes
        self.constraints = constraints
        self.options = options
        self.partitioning = partitioning
        self.ifNotExists = ifNotExists
    }

    /// The names the statement gives.
    var names: [String] {
        [table.name] + columns.map(\.name) + indexes.map(\.name) + constraints.map(\.name)
    }

    /// The comments the statement gives: the table’s, its columns’ and indexes’, and its partitions’ (as written, quotes
    /// and all).
    var comments: [String?] {
        [options.comment] + columns.map(\.comment) + indexes.map(\.comment) + Self.commentLiterals(in: partitioning)
    }

    /// The string literals that follow `COMMENT` (or `COMMENT =`) in a clause, outside its other literals and names.
    static func commentLiterals(in clause: String) -> [String] {
        var literals: [String] = []
        let scalars = clause.unicodeScalars
        var index = scalars.startIndex
        var before = String.UnicodeScalarView()
        while index < scalars.endIndex {
            let scalar = scalars[index]
            guard scalar == "'" || scalar == "\"" || scalar == "`" else {
                before.append(scalar)
                index = scalars.index(after: index)
                continue
            }
            let end = MySQLCreateStatement.skipQuoted(clause, from: index)
            var lead = String(before).trimmingCharacters(in: .whitespacesAndNewlines)
            if lead.hasSuffix("=") { lead = String(lead.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
            let isWord = lead.uppercased().hasSuffix("COMMENT") && !(lead.dropLast(7).last.map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" } ?? false)
            if scalar != "`", isWord { literals.append(String(scalars[index..<end])) }
            before = String.UnicodeScalarView()
            index = end
        }
        return literals
    }

    /// Why MySQL can’t make the table as drafted, in a sentence; nil when it can.
    public var problem: String? { problem(server: nil) }

    /// `problem`, naming the server the sentence is about.
    public func problem(server: MySQLServerInfo?) -> String? {
        let name = mySQLOrMariaDB(server)
        if table.name.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the table’s name." }
        if table.name.count > 64 { return "\(name) names are at most 64 characters long." }
        if columns.isEmpty { return "Add a column." }
        if let problem = names.lazy.compactMap({ MySQLQuoting.nameProblem($0, server: server) }).first { return problem }
        if let problem = comments.lazy.compactMap({ $0.flatMap { MySQLQuoting.commentProblem($0, server: server) } }).first { return problem }
        let names = columns.map { $0.name.trimmingCharacters(in: .whitespaces).lowercased() }
        if names.contains(where: \.isEmpty) { return "Enter each column’s name." }
        if columns.contains(where: { $0.type.trimmingCharacters(in: .whitespaces).isEmpty }) { return "Enter each column’s type." }
        if Set(names).count != names.count { return "Two columns have the same name." }
        let autoIncrement = columns.filter { $0.identity != nil }
        if autoIncrement.count > 1 { return "A \(name) table has at most one AUTO_INCREMENT column." }
        if let column = autoIncrement.first {
            let name = column.name.lowercased()
            let isKeyed = primaryKey.first?.lowercased() == name
                || indexes.contains { $0.keys.first.map { !$0.isExpression && $0.column.lowercased() == name } ?? false }
                || constraints.contains { $0.kind == .unique && $0.columns.first?.lowercased() == name }
            if !isKeyed { return "An AUTO_INCREMENT column must be the first column of a key: make “\(column.name)” the primary key, or index it." }
        }
        for index in indexes {
            if let problem = MySQLDDLStatements.indexProblem(index, server: server) { return problem }
        }
        for constraint in constraints {
            if let problem = MySQLDDLStatements.constraintProblem(constraint, server: server) { return problem }
        }
        return nil
    }

    /// The CREATE TABLE statement, without a closing semicolon.
    public func createStatement(server: MySQLServerInfo?) -> String {
        let text = MySQLCatalogText.self
        let noBackslashEscapes = text.noBackslashEscapes(server)
        var lines = columns.map { column in
            MySQLDDLStatements.columnDefinition(column, isInvisible: invisibleColumns.contains(column.name), server: server)
        }
        if !primaryKey.isEmpty { lines.append("PRIMARY KEY (" + primaryKey.map(text.quote).joined(separator: ", ") + ")") }
        for constraint in constraints where constraint.kind == .unique {
            let name = MySQLDDLStatements.givenName(constraint)
            lines.append("UNIQUE KEY " + (name.isEmpty ? "" : text.quote(name) + " ") + "(" + constraint.columns.map(text.quote).joined(separator: ", ") + ")")
        }
        for index in indexes {
            var line = MySQLDDLStatements.indexKindWords(method: index.method, isUnique: index.isUnique) + "KEY \(text.quote(index.name)) ("
                + index.keys.map(MySQLDDLStatements.indexPart).joined(separator: ", ") + ")"
            let options = MySQLDDLStatements.indexOptions(index, server: server)
            if !options.isEmpty { line += " " + options }
            lines.append(line)
        }
        for constraint in constraints where constraint.kind == .foreignKey || constraint.kind == .check {
            // The ALTER TABLE clause without its ADD.
            lines.append(String(MySQLDDLStatements.constraintClause(constraint, table: table).dropFirst("ADD ".count)))
        }
        var statement = "CREATE TABLE " + (ifNotExists ? "IF NOT EXISTS " : "") + text.qualified(table) + " (\n  " + lines.joined(separator: ",\n  ") + "\n)"
        var tableOptions: [String] = []
        if let engine = options.engine { tableOptions.append("ENGINE=" + engine) }
        if let next = options.autoIncrement, next > 1 { tableOptions.append("AUTO_INCREMENT=\(next)") }
        if let characterSet = options.characterSet { tableOptions.append("DEFAULT CHARSET=" + characterSet) }
        if let collation = options.collation { tableOptions.append("COLLATE=" + collation) }
        if let rowFormat = options.rowFormat { tableOptions.append("ROW_FORMAT=" + rowFormat) }
        if let size = options.keyBlockSize { tableOptions.append("KEY_BLOCK_SIZE=\(size)") }
        if let value = options.statsPersistent { tableOptions.append("STATS_PERSISTENT=" + value) }
        if let value = options.statsAutoRecalc { tableOptions.append("STATS_AUTO_RECALC=" + value) }
        if let value = options.statsSamplePages { tableOptions.append("STATS_SAMPLE_PAGES=" + value) }
        if let compression = options.compression { tableOptions.append("COMPRESSION=" + text.literal(compression)) }
        if let encryption = options.encryption { tableOptions.append("ENCRYPTION=" + text.literal(encryption.uppercased())) }
        if let tablespace = options.tablespace { tableOptions.append("TABLESPACE " + text.quote(tablespace)) }
        for (key, value) in options.otherOptions.sorted(by: { $0.key < $1.key }) where !value.isEmpty { tableOptions.append(key + "=" + value) }
        if !options.comment.isEmpty { tableOptions.append("COMMENT=" + text.scriptLiteral(options.comment, noBackslashEscapes: noBackslashEscapes)) }
        if !tableOptions.isEmpty { statement += " " + tableOptions.joined(separator: " ") }
        let partitioning = partitioning.trimmingCharacters(in: .whitespacesAndNewlines)
        if !partitioning.isEmpty { statement += "\n" + partitioning }
        return statement
    }
}
