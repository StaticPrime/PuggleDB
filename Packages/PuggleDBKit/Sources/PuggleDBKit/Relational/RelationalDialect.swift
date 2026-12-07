import Foundation

// MARK: Tokens and batches

/// What a stretch of SQL is, for coloring.
public enum RelationalTokenKind: String, Hashable, Sendable, CaseIterable {
    case keyword
    case identifier
    /// A quoted name: `"Order Lines"`, `[Order Lines]`.
    case quotedIdentifier
    case string
    case number
    case `operator`
    case punctuation
    case comment
    /// A built-in function’s name.
    case function
    /// A type’s name.
    case type
    /// A statement’s parameter: `$1`, `:name`, an undeclared `@name`.
    case parameter
    /// A variable: `@total`, `@@ROWCOUNT`.
    case variable
    /// A command for the client rather than the server: a `GO` line, `:setvar`.
    case directive
}

/// A stretch of SQL and what it is.
public struct RelationalToken: Hashable, Sendable {
    public var kind: RelationalTokenKind
    /// UTF-16 range in the text.
    public var range: NSRange

    public init(kind: RelationalTokenKind, range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

/// One batch of a script: what’s sent to the server at once. T-SQL scripts split on `GO` lines; a PostgreSQL script is
/// one batch.
public struct RelationalBatch: Hashable, Sendable {
    /// The batch’s text, without its `GO` line.
    public var text: String
    /// UTF-16 range of `text` in the script.
    public var range: NSRange
    /// The line of the script the batch starts on, from 1: a server’s line numbers count from the batch’s start, so
    /// adding `startLine - 1` gives the script’s line.
    public var startLine: Int
    /// How many times it runs in a row (`GO 5`); 1 normally.
    public var repeatCount: Int

    public init(text: String, range: NSRange, startLine: Int = 1, repeatCount: Int = 1) {
        self.text = text
        self.range = range
        self.startLine = startLine
        self.repeatCount = repeatCount
    }
}

// MARK: Syntax

/// How a kind’s SQL is written and read: quoting, literals, coloring, statements and batches, parameters, read-only
/// checks, formatting and completions.
public protocol RelationalSyntax: Sendable {
    /// A name quoted when it must be (or always, as the kind prefers): `"Order Lines"`, `[Order Lines]`.
    func quoteIdentifier(_ name: String) -> String

    /// An object’s name, schema-qualified and quoted as needed: `public.orders`, `[dbo].[Order Lines]`.
    func qualifiedName(_ object: RelationalObjectRef) -> String

    /// A string literal that’s always safe to put in a statement: `'it''s'`, `N'it''s'`.
    func stringLiteral(_ text: String) -> String

    /// A value written for SQL with its type: `'42'::integer`, `CAST(N'42' AS int)`, `NULL`.
    func typedLiteral(_ text: String?, type: RelationalColumnType) -> String

    /// The text’s tokens for coloring, in order. Text it can’t read (an unclosed quote) is colored as far as it goes.
    func tokens(in text: String) -> [RelationalToken]

    /// The statements of a script, in order, with their ranges and lines (empty ones left out).
    func statements(in script: String) -> [SQLStatement]

    /// The statement the cursor is in (or just after, at its end), for ⌘↩ without a selection; nil in white space
    /// between statements.
    func statement(at location: Int, in script: String) -> SQLStatement?

    /// The script’s batches, in order, for running it all (⇧⌘↩). Throws a sentence for a script that can’t be split:
    /// a `GO` count that isn’t a number, or a client command PuggleDB doesn’t run.
    func batches(in script: String) throws -> [RelationalBatch]

    /// The batch the cursor is in, for Run Batch; nil when the script has none there.
    func batch(at location: Int, in script: String) -> RelationalBatch?

    /// The parameters the SQL uses that it doesn’t declare, in order of first use: `$1`, `:name`, an undeclared `@id`.
    func parameterNames(in sql: String) -> [String]

    /// The SQL ready to send with the parameters' values (by name, nil for NULL): rewritten where the kind needs it, and
    /// the parameters in the order it sends them.
    func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter])

    /// Whether running the SQL may change data or structure: what "ask before changing data" asks about.
    func changesData(_ sql: String) -> Bool

    /// The sentence shown when a read-only connection refuses the SQL ("This connection is read-only, so it can’t run
    /// UPDATE."); nil when the SQL may run.
    func readOnlyRefusal(_ sql: String) -> String?

    /// The SQL laid out: keywords in capitals, clauses on lines of their own, comments and literals kept.
    func format(_ sql: String) -> String

    /// Why a filter bar’s WHERE or ORDER BY text can’t be sent as it is (an unbalanced parenthesis or quote, a
    /// semicolon that would end the statement), with its range; nil when it may be sent.
    func clauseProblem(in text: String) -> (message: String, range: NSRange)?

    /// Completions for the text before `cursor` (UTF-16 offset), and the objects whose columns it would need but the
    /// catalog hasn’t read yet (the caller reads them and asks again).
    func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef])
}

// MARK: Query writing

/// The SQL a table tab, the query builder and row editing run.
public protocol RelationalQueryWriting: Sendable {
    /// The operators the builder offers for this kind, in menu order.
    var conditionOperators: [RelationalConditionOperator] { get }

    /// The SELECT for one page. `identity` (the row identity columns) is selected too, so edited rows can be found again,
    /// and ends a sorted page’s ORDER BY where the sort doesn’t name it, so pages don’t overlap. An unsorted page is
    /// ordered by `identity` alone, or comes in the server’s order without one; PostgreSQL’s unsorted page always comes
    /// in the server’s order.
    func pageSQL(_ query: RelationalTableQuery, offset: Int, limit: Int, identity: [String]) -> String

    /// The SELECT that counts the query’s rows.
    func countSQL(_ query: RelationalTableQuery) -> String

    /// The whole SELECT without paging, for exports, Query Code and "Open in Console".
    func selectSQL(_ query: RelationalTableQuery) -> String

    /// The WHERE condition a builder’s rows make, without the word ("" for none); `types` are the columns' types.
    func whereClause(_ root: RelationalConditionGroup, types: [String: RelationalColumnType]) -> String

    /// The same, with the columns’ types told apart scalar by scalar, so of two columns whose names differ only in how an
    /// accent is written each writes by its own type. A kind that keys its types by `String` writes by
    /// `types.keyedByText` (the default).
    func whereClause(_ root: RelationalConditionGroup, types: RelationalColumnTypes) -> String

    /// The ORDER BY list a builder’s sort columns make, without the words ("" for none).
    func orderByClause(_ sort: [RelationalSortColumn]) -> String

    /// The builder’s columns to show, quoted, each once (empty for all).
    func selectList(_ columns: [RelationalSelectColumn]) -> [String]

    /// The builder rows a WHERE clause reads as; what it can’t read becomes custom rows, as written.
    func readConditions(_ whereClause: String) -> RelationalConditionGroup

    /// The sort columns an ORDER BY list reads as; what it can’t read becomes expressions, as written.
    func readSort(_ orderBy: String) -> [RelationalSortColumn]

    /// The statements that make a tab’s row changes, in order, with their parameters (or literals in their place, for
    /// a preview). Throws when the table has no row identity and rows were changed or deleted.
    func rowChangeStatements(_ changes: RelationalRowChanges, table: RelationalTableDetails, literals: Bool) throws
        -> [(sql: String, parameters: [RelationalParameter])]

    /// INSERT statements for rows, at most `rowsPerStatement` rows each.
    func insertStatements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String]

    /// The statements that begin, commit and roll back a transaction.
    var transactionVerbs: (begin: String, commit: String, rollback: String) { get }
}

extension RelationalQueryWriting {
    public func whereClause(_ root: RelationalConditionGroup, types: RelationalColumnTypes) -> String {
        whereClause(root, types: types.keyedByText)
    }
}

// MARK: Values

/// How a kind’s values are shown, compared, checked and edited, all from their canonical text.
public protocol RelationalValueSemantics: Sendable {
    /// The text a cell shows: long text cut at `limit` characters with "…", newlines as "⏎", binary in hex (0 shows
    /// everything). NULL is the caller’s to show.
    func display(_ text: String, type: RelationalColumnType, limit: Int) -> String

    /// Orders two values the way the server would (numbers numerically, dates by instant…), NULLs last: for sorting a
    /// page that’s already fetched.
    func compare(_ lhs: String?, _ rhs: String?, type: RelationalColumnType) -> ComparisonResult

    /// Why `text` can’t be a value of `type`, checked before an edit is sent; nil when it may be (the server has the
    /// last word).
    func problem(with text: String, for type: RelationalColumnType) -> String?

    /// The text an editor starts from: JSON and XML laid out, everything else as it is ("" for NULL).
    func editingText(_ text: String?, type: RelationalColumnType) -> String

    /// The bytes of a binary value’s text (`0x…`, `\x…`); nil for text that isn’t one.
    func bytes(of text: String, type: RelationalColumnType) -> Data?

    /// The canonical text of bytes for a binary column.
    func text(ofBytes data: Data, type: RelationalColumnType) -> String
}

/// A dialect whose server rounds some numbers in the rows it sends unless a run asks for every digit
/// (`RelationalExecuteOptions.exactNumbers`): MySQL writes FLOAT values with 6 significant digits. Optional: kinds whose
/// servers send every number whole don’t have it.
public protocol RelationalExactNumberReading: Sendable {
    /// Whether the server would round numbers in columns of one of these types.
    func roundsNumbers(of types: [RelationalColumnType]) -> Bool
}

// MARK: Plans

/// How a kind asks for a plan, and reads the plan it gets.
public protocol RelationalExplaining: Sendable {
    /// What to run, in order, to get the plan of `sql`: `["EXPLAIN (FORMAT JSON) …"]`, or
    /// `["SET SHOWPLAN_XML ON", sql, "SET SHOWPLAN_XML OFF"]`. With `analyze` the statement runs (an actual plan); the
    /// caller wraps statements that change data in a transaction it rolls back.
    func explainScript(for sql: String, analyze: Bool) -> [String]

    /// The plan in the results of running the script, with every statement it holds.
    func plan(from results: [RelationalResult], analyze: Bool) throws -> RelationalPlan
}

// MARK: Structure changes

/// A column as the structure tab or a create form describes it.
public struct RelationalColumnDraft: Hashable, Sendable, Codable {
    /// How the server numbers an identity column’s values.
    public struct Identity: Hashable, Sendable, Codable {
        /// The first value and the step, as text ("1").
        public var seed: String
        public var increment: String
        /// PostgreSQL’s GENERATED ALWAYS (otherwise BY DEFAULT); SQL Server’s IDENTITY doesn’t take it.
        public var isAlways: Bool

        public init(seed: String = "1", increment: String = "1", isAlways: Bool = false) {
            self.seed = seed
            self.increment = increment
            self.isAlways = isAlways
        }
    }

    public var name: String
    /// The type as SQL writes it: "nvarchar(40)", "decimal(10,2)".
    public var type: String
    public var isNullable: Bool
    public var defaultExpression: String?
    /// The name for the default’s constraint (SQL Server); nil lets the server name it.
    public var defaultConstraintName: String?
    public var identity: Identity?
    /// A computed column’s expression.
    public var computedExpression: String?
    /// A computed column’s values are stored (PERSISTED, STORED).
    public var isPersisted: Bool
    public var collation: String?
    public var comment: String?

    public init(name: String, type: String, isNullable: Bool = true, defaultExpression: String? = nil, defaultConstraintName: String? = nil,
                identity: Identity? = nil, computedExpression: String? = nil, isPersisted: Bool = false, collation: String? = nil, comment: String? = nil) {
        self.name = name
        self.type = type
        self.isNullable = isNullable
        self.defaultExpression = defaultExpression
        self.defaultConstraintName = defaultConstraintName
        self.identity = identity
        self.computedExpression = computedExpression
        self.isPersisted = isPersisted
        self.collation = collation
        self.comment = comment
    }
}

/// An index as a create form describes it.
public struct RelationalIndexDraft: Hashable, Sendable, Codable {
    public var name: String
    public var keys: [RelationalIndexKey]
    /// Columns carried at the leaf level without being keys (INCLUDE).
    public var includedColumns: [String]
    public var isUnique: Bool
    /// The table’s rows are stored in this index’s order (SQL Server).
    public var isClustered: Bool
    /// How it’s built, in the kind’s words ("btree", "gin", "nonclustered columnstore"); empty for the default.
    public var method: String
    /// A filtered or partial index’s WHERE, without the word.
    public var predicate: String?
    /// Built without blocking writes: PostgreSQL’s CONCURRENTLY, SQL Server’s ONLINE = ON.
    public var isOnline: Bool
    /// Options in the kind’s words, by name: "FILLFACTOR": "90", "DATA_COMPRESSION": "PAGE".
    public var options: [String: String]
    public var comment: String?

    public init(name: String, keys: [RelationalIndexKey], includedColumns: [String] = [], isUnique: Bool = false, isClustered: Bool = false,
                method: String = "", predicate: String? = nil, isOnline: Bool = false, options: [String: String] = [:], comment: String? = nil) {
        self.name = name
        self.keys = keys
        self.includedColumns = includedColumns
        self.isUnique = isUnique
        self.isClustered = isClustered
        self.method = method
        self.predicate = predicate
        self.isOnline = isOnline
        self.options = options
        self.comment = comment
    }
}

/// A constraint as a create form describes it.
public struct RelationalConstraintDraft: Hashable, Sendable, Codable {
    /// Its name; empty lets the server name it.
    public var name: String
    public var kind: RelationalConstraint.Kind
    public var columns: [String]
    /// A check’s condition, a default’s expression, or an exclusion’s definition.
    public var expression: String?
    public var foreignKey: RelationalForeignKeyTarget?
    public var onUpdate: RelationalConstraint.Action?
    public var onDelete: RelationalConstraint.Action?
    /// A primary key or unique constraint’s index stores the rows (SQL Server’s CLUSTERED); nil for the server’s choice.
    public var isClustered: Bool?
    /// PostgreSQL’s DEFERRABLE.
    public var isDeferrable: Bool
    /// Existing rows are checked when it’s added (SQL Server’s WITH CHECK, PostgreSQL without NOT VALID).
    public var checksExistingRows: Bool

    public init(name: String = "", kind: RelationalConstraint.Kind, columns: [String] = [], expression: String? = nil, foreignKey: RelationalForeignKeyTarget? = nil,
                onUpdate: RelationalConstraint.Action? = nil, onDelete: RelationalConstraint.Action? = nil, isClustered: Bool? = nil, isDeferrable: Bool = false,
                checksExistingRows: Bool = true) {
        self.name = name
        self.kind = kind
        self.columns = columns
        self.expression = expression
        self.foreignKey = foreignKey
        self.onUpdate = onUpdate
        self.onDelete = onDelete
        self.isClustered = isClustered
        self.isDeferrable = isDeferrable
        self.checksExistingRows = checksExistingRows
    }
}

/// Something to drop.
public enum RelationalDropTarget: Hashable, Sendable, Codable {
    case object(RelationalObjectRef, RelationalObjectKind)
    case routine(RelationalRoutine)
    case index(RelationalObjectRef, String)
    case constraint(RelationalObjectRef, String)
    case trigger(RelationalObjectRef, String)
    case schema(database: String, name: String)
    case database(String)
    /// Any other kind of object, as `RelationalDefinitionTarget.other` names it.
    case other(kind: String, database: String?, schema: String?, name: String, parent: RelationalObjectRef?)
}

/// What a kind’s structure forms offer.
public struct RelationalDDLOptions: Hashable, Sendable {
    /// The column types a form suggests, as SQL writes them.
    public var columnTypes: [String]
    /// The index methods a form offers ("btree", "nonclustered"…), the default first.
    public var indexMethods: [String]
    /// Drops can take what depends on the object with them (CASCADE).
    public var dropsCascade: Bool
    /// Indexes can be built without blocking writes (CONCURRENTLY, ONLINE = ON).
    public var buildsIndexesOnline: Bool
    /// The options TRUNCATE takes, in the kind’s words ("RESTART IDENTITY", "CASCADE").
    public var truncateOptions: [String]
    /// The longest name the kind takes, in characters.
    public var maxIdentifierLength: Int

    public init(columnTypes: [String] = [], indexMethods: [String] = [], dropsCascade: Bool = false, buildsIndexesOnline: Bool = false,
                truncateOptions: [String] = [], maxIdentifierLength: Int = 128) {
        self.columnTypes = columnTypes
        self.indexMethods = indexMethods
        self.dropsCascade = dropsCascade
        self.buildsIndexesOnline = buildsIndexesOnline
        self.truncateOptions = truncateOptions
        self.maxIdentifierLength = maxIdentifierLength
    }
}

/// One change the structure tab makes to a table, among several applied together.
public enum RelationalTableEdit: Hashable, Sendable, Codable {
    case addColumn(RelationalColumnDraft)
    /// Changes the column named `name` into the draft (whose name may differ).
    case alterColumn(name: String, draft: RelationalColumnDraft)
    case dropColumn(name: String)
    case renameColumn(name: String, to: String)
    /// Moves a column to a position, from 0; a kind that can’t reorder columns rebuilds the table.
    case moveColumn(name: String, to: Int)
    case addConstraint(RelationalConstraintDraft)
    case dropConstraint(name: String)
    case addIndex(RelationalIndexDraft)
    case dropIndex(name: String)
    /// Sets a column’s comment, or the table’s when `column` is nil; an empty text removes it.
    case setComment(column: String?, text: String)
}

/// The statements that make a table’s edits, and what the person should know before they run.
public struct RelationalChangePlan: Hashable, Sendable {
    /// What runs, in order.
    public var statements: [String]
    /// The edits can’t be made in place, so the table is copied into a new one with the change, and the old one
    /// dropped.
    public var requiresRebuild: Bool
    /// What a rebuild re-creates or loses, each in a sentence ("The table’s permissions are granted again.").
    public var notes: [String]
    /// The statements run in one transaction, so a failure leaves the table as it was.
    public var runsInTransaction: Bool
    /// What the person ticks a box to accept before it runs, in a sentence: what the change can't keep because it can't
    /// see all of it (a Redshift rebuild by someone who isn't a superuser leaves out grants SHOW GRANTS doesn't list to
    /// them); nil when there's nothing to accept.
    public var acknowledgment: String?

    public init(statements: [String] = [], requiresRebuild: Bool = false, notes: [String] = [], runsInTransaction: Bool = true,
                acknowledgment: String? = nil) {
        self.statements = statements
        self.requiresRebuild = requiresRebuild
        self.notes = notes
        self.runsInTransaction = runsInTransaction
        self.acknowledgment = acknowledgment
    }
}

/// The SQL the structure tab and the create, alter and drop forms run.
public protocol RelationalDDLWriting: Sendable {
    /// What the forms offer: column types, index methods, cascading drops, online index builds.
    var ddlOptions: RelationalDDLOptions { get }

    /// Creates a table with its columns and comment (empty for none).
    func createTable(_ object: RelationalObjectRef, columns: [RelationalColumnDraft], comment: String) -> [String]

    /// Adds a column to a table.
    func addColumn(_ column: RelationalColumnDraft, to object: RelationalObjectRef) -> [String]

    /// Changes a column to the draft. Some kinds need several statements (SQL Server drops a named default first).
    func alterColumn(_ column: RelationalColumnInfo, to edit: RelationalColumnDraft, in details: RelationalTableDetails) -> [String]

    /// Drops a column, with what depends on it when `cascade` is set and the kind can.
    func dropColumn(_ name: String, from object: RelationalObjectRef, cascade: Bool) -> [String]

    /// Creates an index.
    func createIndex(_ index: RelationalIndexDraft, on object: RelationalObjectRef) -> [String]

    /// Adds a constraint to a table.
    func addConstraint(_ constraint: RelationalConstraintDraft, to object: RelationalObjectRef) -> [String]

    /// Drops an object, index, constraint, trigger, schema or database, with what depends on it when `cascade` is set
    /// and the kind can.
    func drop(_ item: RelationalDropTarget, cascade: Bool) -> [String]

    /// Renames an object: ALTER … RENAME, or SQL Server’s `sp_rename`.
    func rename(_ object: RelationalObjectRef, kind: RelationalObjectKind, to name: String) -> [String]

    /// Empties tables, with the options `ddlOptions.truncateOptions` lists.
    func truncate(_ objects: [RelationalObjectRef], options: Set<String>) -> [String]

    /// Sets a comment: COMMENT ON, or SQL Server’s `MS_Description` extended property; an empty text removes it.
    func setComment(_ text: String, on target: RelationalDefinitionTarget) -> [String]

    /// Creates a schema owned by `owner` (empty for the current user).
    func createSchema(_ name: String, owner: String) -> [String]

    /// Creates a database, with options in the kind’s words by name ("COLLATE": "Latin1_General_100_CI_AS_SC_UTF8").
    func createDatabase(_ name: String, options: [String: String]) -> [String]

    /// The statements that make several edits to a table at once: in place where the kind can, else a rebuild that
    /// keeps the rows, with notes on what it re-creates or loses.
    func plan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails) -> RelationalChangePlan
}

// MARK: Scripting

/// The kinds of script a scripting dialect writes for an object.
public enum RelationalScriptKind: String, Hashable, Sendable, Codable, CaseIterable {
    case create
    case alter
    case createOrAlter
    case drop
    case dropAndCreate
    case select
    case insert
    case update
    case delete
    case execute

    /// The menu’s words: "CREATE", "DROP and CREATE", "EXECUTE".
    public var displayName: String {
        switch self {
        case .create: "CREATE"
        case .alter: "ALTER"
        case .createOrAlter: "CREATE OR ALTER"
        case .drop: "DROP"
        case .dropAndCreate: "DROP and CREATE"
        case .select: "SELECT"
        case .insert: "INSERT"
        case .update: "UPDATE"
        case .delete: "DELETE"
        case .execute: "EXECUTE"
        }
    }
}

/// What a script holds besides the objects' definitions. Saved with tasks and presets; options added later read as
/// their defaults.
public struct RelationalScriptOptions: Hashable, Sendable, Codable {
    /// What a script holds of the objects' rows.
    public enum DataScope: String, Hashable, Sendable, Codable, CaseIterable {
        /// Definitions only.
        case none
        /// Rows only, as INSERTs.
        case dataOnly
        case schemaAndData
    }

    /// Starts with `USE <database>`.
    public var includeUse: Bool
    /// Each CREATE runs only when the object isn’t there, each DROP only when it is, so the script runs again.
    public var checkExistence: Bool
    /// Comments and other extended properties.
    public var includeExtendedProperties: Bool
    public var includePermissions: Bool
    /// A table’s indexes, triggers and statistics with it.
    public var includeIndexes: Bool
    public var includeTriggers: Bool
    public var includeStatistics: Bool
    /// Columns' collations, even the database’s default one.
    public var includeCollation: Bool
    /// Objects' owners (AUTHORIZATION, OWNER TO).
    public var includeOwner: Bool
    /// The server version the script must run on, as its major version (15 for SQL Server 2019); nil for the
    /// connected server’s own.
    public var targetVersion: Int?
    public var data: DataScope
    /// Rows per INSERT when the script holds data.
    public var rowsPerInsert: Int

    public init(includeUse: Bool = false, checkExistence: Bool = false, includeExtendedProperties: Bool = true, includePermissions: Bool = false,
                includeIndexes: Bool = true, includeTriggers: Bool = true, includeStatistics: Bool = false, includeCollation: Bool = false,
                includeOwner: Bool = false, targetVersion: Int? = nil, data: DataScope = .none, rowsPerInsert: Int = 1000) {
        self.includeUse = includeUse
        self.checkExistence = checkExistence
        self.includeExtendedProperties = includeExtendedProperties
        self.includePermissions = includePermissions
        self.includeIndexes = includeIndexes
        self.includeTriggers = includeTriggers
        self.includeStatistics = includeStatistics
        self.includeCollation = includeCollation
        self.includeOwner = includeOwner
        self.targetVersion = targetVersion
        self.data = data
        self.rowsPerInsert = rowsPerInsert
    }

    private enum CodingKeys: String, CodingKey {
        case includeUse, checkExistence, includeExtendedProperties, includePermissions, includeIndexes, includeTriggers, includeStatistics
        case includeCollation, includeOwner, targetVersion, data, rowsPerInsert
    }

    /// Options missing from what was saved read as their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RelationalScriptOptions()
        includeUse = try container.decodeIfPresent(Bool.self, forKey: .includeUse) ?? defaults.includeUse
        checkExistence = try container.decodeIfPresent(Bool.self, forKey: .checkExistence) ?? defaults.checkExistence
        includeExtendedProperties = try container.decodeIfPresent(Bool.self, forKey: .includeExtendedProperties) ?? defaults.includeExtendedProperties
        includePermissions = try container.decodeIfPresent(Bool.self, forKey: .includePermissions) ?? defaults.includePermissions
        includeIndexes = try container.decodeIfPresent(Bool.self, forKey: .includeIndexes) ?? defaults.includeIndexes
        includeTriggers = try container.decodeIfPresent(Bool.self, forKey: .includeTriggers) ?? defaults.includeTriggers
        includeStatistics = try container.decodeIfPresent(Bool.self, forKey: .includeStatistics) ?? defaults.includeStatistics
        includeCollation = try container.decodeIfPresent(Bool.self, forKey: .includeCollation) ?? defaults.includeCollation
        includeOwner = try container.decodeIfPresent(Bool.self, forKey: .includeOwner) ?? defaults.includeOwner
        targetVersion = try container.decodeIfPresent(Int.self, forKey: .targetVersion)
        data = try container.decodeIfPresent(DataScope.self, forKey: .data) ?? defaults.data
        rowsPerInsert = try container.decodeIfPresent(Int.self, forKey: .rowsPerInsert) ?? defaults.rowsPerInsert
    }
}

/// What an object uses, and what uses it.
public struct RelationalDependencies: Hashable, Sendable {
    /// The objects it refers to.
    public var uses: [RelationalDefinitionTarget]
    /// The objects that refer to it.
    public var usedBy: [RelationalDefinitionTarget]
    /// What the lists can’t show, in a sentence ("References made in dynamic SQL aren’t found.").
    public var note: String?

    public init(uses: [RelationalDefinitionTarget] = [], usedBy: [RelationalDefinitionTarget] = [], note: String? = nil) {
        self.uses = uses
        self.usedBy = usedBy
        self.note = note
    }
}

/// Scripts objects: Script As, Generate Scripts and dependencies. Optional: a dialect that has it is found with
/// `session.dialect as? any RelationalScripting`.
public protocol RelationalScripting: Sendable {
    /// The kinds of script that make sense for a target, in menu order.
    func scriptKinds(for target: RelationalDefinitionTarget) -> [RelationalScriptKind]

    /// A script of one kind for one target, read from the server as it is now.
    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget, options: RelationalScriptOptions,
                session: any RelationalSession) async throws -> String

    /// One script for many objects, in dependency order (what’s used comes before what uses it), with their rows when
    /// the options say so. Progress counts objects (`documents`) and names the current one (`item`).
    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                       progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> String

    /// The same script, handed to `write` a piece at a time as it’s written, so a big one (a dump with rows) never sits
    /// in memory whole. The pieces, joined in order, are what `scriptObjects` returns. A default implementation hands
    /// over `scriptObjects`’s script at once.
    func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                       progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws

    /// What a target uses and what uses it.
    func dependencies(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> RelationalDependencies
}

extension RelationalScripting {
    public func scriptObjects(_ targets: [RelationalDefinitionTarget], options: RelationalScriptOptions, session: any RelationalSession,
                              progress: @escaping @Sendable (TransferProgress) -> Void, write: @escaping @Sendable (String) async throws -> Void) async throws {
        let script = try await scriptObjects(targets, options: options, session: session, progress: progress)
        if !script.isEmpty { try await write(script) }
    }
}

// MARK: The dialect

/// What a kind’s SQL and server can do, so shared code offers only what works. A dialect is built from the server’s
/// facts, so its capabilities can depend on the version and edition.
public struct RelationalCapabilities: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    /// Objects live in schemas.
    public static let schemas = RelationalCapabilities(rawValue: 1 << 0)
    public static let sequences = RelationalCapabilities(rawValue: 1 << 1)
    public static let materializedViews = RelationalCapabilities(rawValue: 1 << 2)
    /// Roles and users can be managed.
    public static let roles = RelationalCapabilities(rawValue: 1 << 3)
    /// Actual plans: the statement runs and the plan shows what happened.
    public static let explainAnalyze = RelationalCapabilities(rawValue: 1 << 4)
    /// Structure changes run in a transaction, and roll back with it.
    public static let transactionalDDL = RelationalCapabilities(rawValue: 1 << 5)
    /// Rows load faster than INSERTs (`RelationalBulkLoading`).
    public static let bulkLoad = RelationalCapabilities(rawValue: 1 << 6)
    /// A statement may name objects in other databases.
    public static let crossDatabaseQueries = RelationalCapabilities(rawValue: 1 << 7)
    /// A batch can return several result sets.
    public static let multipleResultSets = RelationalCapabilities(rawValue: 1 << 8)
    /// Scripts run as batches (T-SQL’s `GO`), not statement by statement.
    public static let batches = RelationalCapabilities(rawValue: 1 << 9)
    /// Procedures return a status.
    public static let returnStatus = RelationalCapabilities(rawValue: 1 << 10)
    public static let identityColumns = RelationalCapabilities(rawValue: 1 << 11)
    public static let computedColumns = RelationalCapabilities(rawValue: 1 << 12)
    /// Indexes can have a WHERE.
    public static let filteredIndexes = RelationalCapabilities(rawValue: 1 << 13)
    /// Indexes can include columns that aren’t keys.
    public static let includedColumns = RelationalCapabilities(rawValue: 1 << 14)
    public static let clusteredIndexes = RelationalCapabilities(rawValue: 1 << 15)
    /// Row version columns, for optimistic edits.
    public static let rowVersion = RelationalCapabilities(rawValue: 1 << 16)
    public static let temporalTables = RelationalCapabilities(rawValue: 1 << 17)
    public static let graphTables = RelationalCapabilities(rawValue: 1 << 18)
    public static let ledgerTables = RelationalCapabilities(rawValue: 1 << 19)
    public static let memoryOptimizedTables = RelationalCapabilities(rawValue: 1 << 20)
    /// Comments are extended properties (SQL Server’s `MS_Description`).
    public static let extendedProperties = RelationalCapabilities(rawValue: 1 << 21)
    /// A running query’s plan can be watched as it runs.
    public static let liveQueryStatistics = RelationalCapabilities(rawValue: 1 << 22)
    /// A connection can switch databases (`USE`); without it, each database needs its own connection (Azure SQL
    /// Database).
    public static let switchesDatabases = RelationalCapabilities(rawValue: 1 << 23)
    public static let synonyms = RelationalCapabilities(rawValue: 1 << 24)
    /// Columns number new rows themselves with a flag on the column (MySQL’s AUTO_INCREMENT), rather than an identity’s
    /// seed and increment.
    public static let autoIncrementColumns = RelationalCapabilities(rawValue: 1 << 25)
    /// Columns can be left out of `SELECT *` (MySQL’s INVISIBLE).
    public static let invisibleColumns = RelationalCapabilities(rawValue: 1 << 26)
    /// Indexes can be on expressions, not only columns.
    public static let functionalIndexes = RelationalCapabilities(rawValue: 1 << 27)
    /// The index form can make full-text indexes (MySQL’s FULLTEXT).
    public static let fullTextIndexes = RelationalCapabilities(rawValue: 1 << 28)
    /// The index form can make spatial indexes (MySQL’s SPATIAL).
    public static let spatialIndexes = RelationalCapabilities(rawValue: 1 << 29)
    /// Scheduled events (MySQL’s event scheduler), shown as `.other(kind: "event", …)` targets.
    public static let events = RelationalCapabilities(rawValue: 1 << 30)
    /// Integer and decimal types can be UNSIGNED.
    public static let unsignedIntegers = RelationalCapabilities(rawValue: 1 << 31)
    /// Columns can hold one label (ENUM) or several (SET) from a list written in the column’s type.
    public static let enumTypes = RelationalCapabilities(rawValue: 1 << 32)
}

/// Everything shared code needs to know about a kind’s SQL and server, built from the server’s facts once connected.
public protocol RelationalDialect: RelationalSyntax, RelationalQueryWriting, RelationalExplaining, RelationalDDLWriting {
    var kind: DatabaseKind { get }
    /// How values are shown, compared, checked and edited.
    var values: any RelationalValueSemantics { get }
    /// The catalog reader.
    var catalog: any RelationalCatalogReader { get }
    /// The explorer’s tree.
    var explorer: any RelationalExplorerTree { get }
    var capabilities: RelationalCapabilities { get }
}

extension RelationalDialect {
    /// Whether a run should ask for every digit of its numbers (`RelationalExecuteOptions.exactNumbers`): never for a
    /// kind whose server sends them all; for the others (`RelationalExactNumberReading`), when a column’s type is one
    /// the server would round, or when the columns aren’t known yet (nil).
    public func asksForExactNumbers(_ types: [RelationalColumnType]? = nil) -> Bool {
        guard let rounding = self as? any RelationalExactNumberReading else { return false }
        return types.map { rounding.roundsNumbers(of: $0) } ?? true
    }
}
