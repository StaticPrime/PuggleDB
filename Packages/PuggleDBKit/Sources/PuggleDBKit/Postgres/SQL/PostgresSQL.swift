import Foundation

/// PostgreSQL's SQL as the console and the editors handle it: tokens for coloring, the statements of a script, names
/// quoted when they must be, completions.
public enum PostgresSQL {
    // MARK: Names

    /// `name` as SQL refers to it: as it is when PostgreSQL would read it back unchanged (lower case letters, digits,
    /// `_` and `$`, not starting with a digit or `$`, and not a reserved word), otherwise in double quotes with any
    /// double quote doubled, whatever mark joins it: `orders`, `"Order Lines"`, `"user"`, `"Customers"`.
    public static func quoteIdentifier(_ name: String) -> String {
        if isPlainIdentifier(name) { return name }
        return "\"" + ScalarText.doubling("\"", in: name) + "\""
    }

    /// Whether `name` needs no quotes.
    public static func isPlainIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || ("a"..."z").contains(first) else { return false }
        let allowed = name.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || ("a"..."z").contains($0) || ("0"..."9").contains($0) }
        return allowed && !quotedKeywords.contains(name)
    }

    /// The keywords a name must be quoted to use: PostgreSQL's reserved, column-name and type-or-function-name
    /// keywords (every category but unreserved), as `quote_ident` treats them.
    public static let quotedKeywords: Set<String> = [
        "all", "analyse", "analyze", "and", "any", "array", "as", "asc", "asymmetric", "authorization", "between", "bigint", "binary", "bit",
        "boolean", "both", "case", "cast", "char", "character", "check", "coalesce", "collate", "collation", "column", "concurrently",
        "constraint", "create", "cross", "current_catalog", "current_date", "current_role", "current_schema", "current_time",
        "current_timestamp", "current_user", "dec", "decimal", "default", "deferrable", "desc", "distinct", "do", "else", "end", "except",
        "exists", "extract", "false", "fetch", "float", "for", "foreign", "freeze", "from", "full", "grant", "greatest", "group", "grouping",
        "having", "ilike", "in", "initially", "inner", "inout", "int", "integer", "intersect", "interval", "into", "is", "isnull", "join",
        "json", "json_array", "json_arrayagg", "json_exists", "json_object", "json_objectagg", "json_query", "json_scalar", "json_serialize",
        "json_table", "json_value", "lateral", "leading", "least", "left", "like", "limit", "localtime", "localtimestamp", "merge_action",
        "national", "natural", "nchar", "none", "normalize", "not", "notnull", "null", "nullif", "numeric", "offset", "on", "only", "or",
        "order", "out", "outer", "overlaps", "overlay", "placing", "position", "precision", "primary", "real", "references", "returning",
        "right", "row", "select", "session_user", "setof", "similar", "smallint", "some", "substring", "symmetric", "system_user", "table",
        "tablesample", "then", "time", "timestamp", "to", "trailing", "treat", "trim", "true", "union", "unique", "user", "using", "values",
        "varchar", "variadic", "verbose", "when", "where", "window", "with", "xmlattributes", "xmlconcat", "xmlelement", "xmlexists",
        "xmlforest", "xmlnamespaces", "xmlparse", "xmlpi", "xmlroot", "xmlserialize", "xmltable",
    ]

    // MARK: Tokens

    public enum TokenKind: Hashable, Sendable {
        case keyword
        case identifier
        /// "Quoted Name".
        case quotedIdentifier
        /// 'text', E'escaped', U&'unicode', B'1010', X'1F', $$dollar quoted$$, $tag$…$tag$, and the data lines after
        /// `COPY … FROM STDIN;`.
        case string
        case number
        case `operator`
        /// ( ) , ; [ ] . and anything PostgreSQL has no use for (a lone `$`, a backslash).
        case punctuation
        /// -- line and /* block */ (nested) comments.
        case comment
        /// A known function's name before its `(`.
        case function
        /// A type name: after `::`, in CAST(… AS type), before the string it types (`DATE '2024-03-01'`), and where a
        /// definition names one (a column's type in CREATE TABLE and ALTER TABLE, a function's arguments and RETURNS).
        case type
        /// $1, $2 (positional parameters) and :name / :'name' / :"name" (named ones, as the console asks for them).
        case parameter
    }

    public struct Token: Hashable, Sendable {
        public var kind: TokenKind
        /// UTF-16 range in the text.
        public var range: NSRange

        public init(kind: TokenKind, range: NSRange) {
            self.kind = kind
            self.range = range
        }
    }

    /// Tokens for coloring, comments included and whitespace left out. Any text gets tokens and never fails; an
    /// unfinished string or comment runs to the end. Reserved keywords are always keywords; an unreserved one (`name`,
    /// `type`, `data`, `value`…) is an identifier where it's used as a name (`SELECT name, type FROM data`).
    public static func tokens(in text: String) -> [Token] {
        PGTokenClassifier.tokens(in: text)
    }

    // MARK: Statements

    /// The statements of a script, split at semicolons that end them: not inside strings, quoted names, comments,
    /// dollar-quoted bodies, parentheses (a rule's actions), or the `BEGIN … END` body of a CREATE FUNCTION or CREATE
    /// PROCEDURE (`BEGIN ATOMIC`). Each range covers the statement and its `;`; blank and comment-only stretches aren't
    /// statements, and comments before a statement belong to none. A `COPY … FROM stdin;` statement's range takes in
    /// its data lines and the `\.` that ends them.
    public static func statements(in script: String) -> [SQLStatement] {
        PGStatements.statements(in: script)
    }

    /// The statement holding `location` (or the one just before it, when the cursor is past its `;`), for Run.
    public static func statement(at location: Int, in script: String) -> SQLStatement? {
        PGStatements.statement(at: location, in: script)
    }

    /// The parameters a statement uses: `$n` positions (the highest one counts) and `:name`, `:'name'` and `:"name"`
    /// names, in order of first use, outside strings and comments; `::` casts aren't parameters, nor is `:name` inside
    /// brackets, where it's an array slice's bound.
    public static func parameters(in statement: String) -> (positional: Int, named: [String]) {
        PGStatements.parameters(in: statement)
    }

    /// `statement` with each `:name` and `:'name'` replaced by `$n` (the same name, the same number), and the names in
    /// order, for sending with the extended protocol. The numbers follow the statement's own `$n` positions: with `$1`
    /// and `$2` in it, the first name is `$3`. `:"name"` stands for a name, not a value, so it's left for
    /// `substitutingIdentifierParameters` and isn't among the names.
    public static func numberingNamedParameters(_ statement: String) -> (sql: String, names: [String]) {
        PGStatements.numberingNamedParameters(statement)
    }

    /// `statement` with each `:"name"` replaced by its value in `values`, written as an identifier (quoted when it
    /// must be: `orders`, `"Order Lines"`); names without a value stay as they are. Run before
    /// `numberingNamedParameters`, which sends values but can't send names.
    public static func substitutingIdentifierParameters(_ statement: String, values: [String: String]) -> String {
        PGStatements.substitutingIdentifierParameters(statement, values: values)
    }

    /// Whether running the statement changes data or the schema (anything but SELECT, SHOW, EXPLAIN without ANALYZE,
    /// VALUES, TABLE, and WITH … SELECT): what read-only connections refuse and "Ask before changing data" asks about.
    /// A WITH whose queries write, `EXPLAIN ANALYZE` of a change, `SELECT … INTO`, and a SELECT calling a function that
    /// changes data (`nextval`, `setval`, `set_config`, `pg_terminate_backend`, an extension's `dblink`…) change data; so do
    /// `COPY … FROM` and `COPY … TO` a server file or program, but not `COPY … TO STDOUT`. Session and transaction statements
    /// (SET, RESET, BEGIN, COMMIT, ROLLBACK, SAVEPOINT, FETCH, CLOSE, LISTEN, PREPARE, LOCK, and DECLARE of a query that
    /// doesn't) don't, unless they make the session writable: `READ WRITE`, turning `default_transaction_read_only` off,
    /// `RESET ALL`; or strings read another way (`standard_conforming_strings` off); or they make, end or leave a prepared
    /// transaction. Text with several statements changes data when any of them does.
    public static func changesData(_ statement: String) -> Bool {
        PGStatements.changesData(statement)
    }

    /// The statement reformatted: keywords upper case, one clause per line, indented sub-queries; comments and
    /// literals kept as they are. Text that doesn't parse comes back as it was.
    public static func format(_ sql: String) -> String {
        PGFormatter.format(sql)
    }

    // MARK: Completions

    /// What the editor completes from: the database's objects as far as they're loaded.
    public struct CompletionCatalog: Sendable {
        public var schemas: [String]
        /// Schemas searched for unqualified names, in order (the connection's `search_path`).
        public var searchPath: [String]
        public var relations: [PGRelation]
        /// Columns by relation, as far as they're loaded; a relation missing here is asked for (`missingColumns`).
        public var columns: [PGRelationRef: [PGColumnInfo]]
        public var functions: [PGFunction]

        public init(schemas: [String] = [], searchPath: [String] = ["public"], relations: [PGRelation] = [],
                    columns: [PGRelationRef: [PGColumnInfo]] = [:], functions: [PGFunction] = []) {
            self.schemas = schemas
            self.searchPath = searchPath
            self.relations = relations
            self.columns = columns
            self.functions = functions
        }
    }

    /// Completions at `cursor` (UTF-16): keywords that fit where the cursor is, schemas, tables and views (after FROM,
    /// JOIN, INTO, UPDATE, TABLE), columns of the tables the statement names, by alias too (`o.` → the columns of
    /// `orders o`), functions with their arguments as `detail`, types after `::`. Lower case keywords for a lower
    /// case partial word. `missingColumns` lists relations the statement uses whose columns aren't in the catalog
    /// yet, for the caller to load.
    ///
    /// Tables and views the search path finds come bare, others after their schema; after `schema.`, that schema's
    /// tables, views and functions. Columns come with their type as `detail`, bare unless two of the statement's
    /// tables share the name, then after their alias. A WITH query is a table too, its columns from its column list
    /// or its SELECT. An INSERT's column list and UPDATE's SET offer the target's columns, CREATE TABLE's column list
    /// types after each column's name. Inside quotes, names come without quotes of their own; inside a string, a
    /// comment, a number or a parameter, nothing. Kinds: `.collection` for tables, views and WITH queries,
    /// `.database` for schemas, `.field` for columns, `.method` for functions, `.keyword` for keywords and types.
    public static func completions(in script: String, cursor: Int, catalog: CompletionCatalog) -> (completions: ShellCompletions, missingColumns: [PGRelationRef]) {
        PGCompleter(script: script, cursor: cursor, catalog: catalog).completions()
    }
}
