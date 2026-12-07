import PuggleDBKit

/// What the structure area's forms say and ask where the kinds differ: SQL Server's way, or MySQL's
/// (`RelationalStructureFormWords.mySQL`, in its folder).
struct RelationalStructureFormWords {
    /// Examples of a column's type and of its default.
    var type: String
    var defaultValue: String
    /// What a column whose values come from an expression is, what keeping its values is, and what its form asks for.
    var computed: String
    var stored: String
    var expressionMissing: String
    /// Such a column's words in a list of changes, its values kept or not, and those of one the server numbers.
    var computedColumn: String
    var storedColumn: String
    var numberedColumn: String
    /// Such a column has a type, NULL or NOT NULL and a collation of its own, rather than its expression's.
    var computedColumnsHaveTypes: Bool
    /// A new column that can't be NULL needs a default, for the rows already there.
    var needsDefault: Bool
    /// The kinds of constraint that can be added without checking the rows already there, and what that leaves.
    var uncheckedKinds: Set<RelationalConstraint.Kind>
    var unchecked: String
    var uncheckedKey: String
    /// A foreign key's action can set its columns to their defaults.
    var setsDefaults: Bool
    /// The name the server gives every primary key, which Add Primary Key shows and can't change (MySQL's PRIMARY); nil
    /// where a key is named in its form.
    var primaryKeyName: String? = nil
    /// Why the server can't keep a comment (a description) as it's typed, in a sentence; nil when it can. MySQL's turn
    /// characters past U+FFFF into question marks.
    var commentProblem: @Sendable (String) -> String? = { _ in nil }

    /// A kind's words (an Azure SQL Database connection's are SQL Server's, an Amazon Aurora MySQL one's MySQL's, a
    /// MariaDB one's MySQL's naming MariaDB, SQLite's its own).
    static func words(for kind: DatabaseKind) -> RelationalStructureFormWords {
        if kind == .mariaDB { return .mariaDB }
        if kind.windowKind == .sqlite { return .sqlite }
        if kind.windowKind == .snowflake { return .snowflake }
        if kind.windowKind == .redshift { return .redshift }
        return kind.windowKind == .mySQL ? .mySQL : .sqlServer
    }

    static let sqlServer = RelationalStructureFormWords(
        type: "nvarchar(50)", defaultValue: "An expression, such as 0, N'new' or SYSUTCDATETIME()", computed: "Computed from an expression",
        stored: "Store its values (persisted)", expressionMissing: "Enter the expression the column is computed from.", computedColumn: "computed",
        storedColumn: "computed, persisted", numberedColumn: "identity", computedColumnsHaveTypes: false, needsDefault: true,
        uncheckedKinds: [.unique, .check, .foreignKey], unchecked: "Without it the constraint is added untrusted, and only new rows are checked.",
        uncheckedKey: "Without it the key is added untrusted, and only new rows are checked.", setsDefaults: true)
}

extension RelationalStructureModel {
    /// The words of the connection's kind, connected or not.
    var formWords: RelationalStructureFormWords { RelationalStructureFormWords.words(for: connection.kind) }
}
