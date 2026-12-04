import Foundation

/// How MySQL makes a table change (`ALGORITHM=`), from fastest to slowest.
public enum MySQLAlterAlgorithm: String, Hashable, Sendable, Codable, Comparable, CaseIterable {
    /// Only the table’s definition changes; it takes a moment whatever the table’s size.
    case instant = "INSTANT"
    /// The table is changed (maybe rebuilt) where it is, while reads and usually writes go on.
    case inplace = "INPLACE"
    /// The table is copied into a new one with the change; writes wait until it’s done.
    case copy = "COPY"

    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// What a table change lets others do while it runs (`LOCK=`).
public enum MySQLAlterLock: String, Hashable, Sendable, Codable {
    /// Reads and writes go on.
    case none = "NONE"
    /// Reads go on; writes wait.
    case shared = "SHARED"
}

/// The statements that make a table’s edits, how MySQL makes them, and what the person should know first.
public struct MySQLChangePlan: Hashable, Sendable {
    /// What runs, in order: usually one ALTER TABLE.
    public var statements: [String]
    /// The algorithm the ALTER TABLE names; nil when there’s none to run (no edits, or only refusals).
    public var algorithm: MySQLAlterAlgorithm?
    /// The lock the ALTER TABLE names (in-place changes); nil for instant and copying ones.
    public var lock: MySQLAlterLock?
    /// The table is rebuilt (in place, or by copying).
    public var rebuildsTable: Bool
    /// What the person should know, each in a sentence.
    public var notes: [String]

    public init(statements: [String] = [], algorithm: MySQLAlterAlgorithm? = nil, lock: MySQLAlterLock? = nil, rebuildsTable: Bool = false,
                notes: [String] = []) {
        self.statements = statements
        self.algorithm = algorithm
        self.lock = lock
        self.rebuildsTable = rebuildsTable
        self.notes = notes
    }

    /// The table is copied into a new one (ALGORITHM=COPY).
    public var requiresRebuild: Bool { algorithm == .copy }

    /// The plan as the shared structure tab takes it. MySQL commits structure changes as they run, so it never runs in
    /// a transaction.
    public var relationalPlan: RelationalChangePlan {
        RelationalChangePlan(statements: statements, requiresRebuild: requiresRebuild, notes: notes, runsInTransaction: false)
    }
}

/// Combines a table’s edits into one `ALTER TABLE` with the fastest algorithm MySQL allows for all of them together:
/// `ALGORITHM=INSTANT` where it can (adding and dropping columns anywhere from 8.0.29, last only from 8.0.12; renames;
/// defaults; comments; ENUM members added at the end; CHECK drops), else `ALGORITHM=INPLACE` with `LOCK=NONE` (or
/// `LOCK=SHARED` for FULLTEXT and SPATIAL indexes and new AUTO_INCREMENT columns), else `ALGORITHM=COPY`. A table with
/// a FULLTEXT index can’t take instant column changes or be rebuilt in place; a table that has had 64 instant changes
/// since its last rebuild is rebuilt; other engines than InnoDB copy for anything but renames and defaults. The rules
/// were checked against MySQL 8.0 and 8.4.
enum MySQLAlterPlanner {
    typealias Text = MySQLCatalogText

    /// What a change costs, from cheapest.
    enum Cost: Int, Comparable {
        case instant, inplace, rebuild, copy

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// One clause of the ALTER TABLE and what it costs.
    struct Clause {
        var sql: String
        var cost: Cost
        var needsSharedLock = false
    }

    /// What the planner knows of the table, from its details (MySQL’s facts travel in `properties`).
    struct Table {
        var ref: RelationalObjectRef
        var columns: [RelationalColumnInfo]
        var constraints: [RelationalConstraint]
        var indexes: [RelationalIndex]
        var engine: String
        var rowFormat: String
        var rowVersions: Int?
        var isView: Bool
        /// A MariaDB system-versioned table, which MariaDB alters only with its history kept as it is.
        var isSystemVersioned: Bool

        init(_ details: RelationalTableDetails) {
            ref = details.object.ref
            columns = details.columns
            constraints = details.constraints
            indexes = details.indexes
            engine = details.properties["Engine"] ?? "InnoDB"
            rowFormat = (details.properties["Row format"] ?? "").uppercased()
            rowVersions = details.properties["Instant changes"].flatMap { Int($0.prefix(while: \.isNumber)) }
            isView = details.object.kind == .view
            isSystemVersioned = details.object.traits.contains(.temporal)
        }

        var isInnoDB: Bool { engine.caseInsensitiveCompare("InnoDB") == .orderedSame }
        var hasFullText: Bool { indexes.contains { $0.method.uppercased() == "FULLTEXT" } }

        func column(_ name: String) -> RelationalColumnInfo? {
            columns.first { MySQLQuoting.isSameName($0.name, name) }
        }

        func constraintKind(_ name: String) -> RelationalConstraint.Kind? {
            constraints.first { MySQLQuoting.isSameName($0.name, name) }?.kind
                ?? (indexes.first { MySQLQuoting.isSameName($0.name, name) }.map { $0.isPrimary ? .primaryKey : .unique })
        }

        /// Whether a column is a key part of any index (prefix and expression parts that name it included).
        func isIndexed(_ name: String) -> Bool {
            indexes.contains { index in
                index.keys.contains { key in
                    key.isExpression ? key.column.range(of: Text.quote(name), options: .caseInsensitive) != nil
                        : MySQLQuoting.isSameName(key.column, name)
                }
            }
        }
    }

    /// A column as the edits leave it.
    struct ColumnState {
        /// Its name before the edits; nil for a new column.
        var original: String?
        var draft: RelationalColumnDraft
        var isInvisible: Bool
        var isMoved = false
        var renamedOnly = false
    }

    // MARK: Planning

    /// The plan for `edits` on a table, as MySQL makes them on `server` (nil: a current server).
    static func plan(_ edits: [RelationalTableEdit], for details: RelationalTableDetails, server: MySQLServerInfo?) -> MySQLChangePlan {
        let table = Table(details)
        guard !edits.isEmpty else { return MySQLChangePlan() }
        guard !table.isView else {
            return MySQLChangePlan(statements: [MySQLDDLStatements.refusal("A view’s columns come from its query: change the view with CREATE OR REPLACE VIEW.")])
        }
        var refusals: [String] = []
        var notes: [String] = []
        var preStatements: [String] = []
        var postStatements: [String] = []

        // The columns as the edits leave them, in their final order.
        var states: [ColumnState] = table.columns.map {
            ColumnState(original: $0.name, draft: MySQLDDLStatements.draft(of: $0), isInvisible: $0.isHidden)
        }
        var dropped: [String] = []
        var changed: Set<String> = []
        var tableComment: String?
        var droppedConstraints: [(String, RelationalConstraint.Kind?)] = []
        var addedConstraints: [RelationalConstraintDraft] = []
        var droppedIndexes: [String] = []
        var addedIndexes: [RelationalIndexDraft] = []
        // MariaDB keeps a CHECK written on a column in the column’s definition.
        let columnChecks = isMariaDBServer(server) ? MariaDBDDL.columnChecks(table.constraints, columns: table.columns) : [:]
        var droppedColumnChecks: Set<String> = []

        func index(of name: String) -> Int? {
            states.firstIndex { MySQLQuoting.isSameName($0.draft.name, name) }
                ?? states.firstIndex { MySQLQuoting.isSameName($0.original ?? "", name) }
        }

        for edit in edits {
            switch edit {
            case .addColumn(let draft), .alterColumn(_, let draft):
                if let problem = MySQLQuoting.nameProblem(draft.name, server: server) ?? draft.comment.flatMap({ MySQLQuoting.commentProblem($0, server: server) }) {
                    refusals.append(problem)
                }
            case .renameColumn(_, let newName):
                if let problem = MySQLQuoting.nameProblem(newName, server: server) { refusals.append(problem) }
            case .setComment(_, let text):
                if let problem = MySQLQuoting.commentProblem(text, server: server) { refusals.append(problem) }
            default:
                break
            }
            switch edit {
            case .addColumn(let draft):
                states.append(ColumnState(original: nil, draft: draft, isInvisible: false))
            case .alterColumn(let name, let draft):
                guard let position = index(of: name) else {
                    refusals.append("The column “\(name)” isn’t in the table any more.")
                    continue
                }
                states[position].draft = draft
                states[position].renamedOnly = false
                if let original = states[position].original { changed.insert(original.lowercased()) }
            case .dropColumn(let name):
                guard let position = index(of: name) else { continue }
                if let original = states[position].original { dropped.append(original) }
                states.remove(at: position)
            case .renameColumn(let name, let newName):
                guard let position = index(of: name) else {
                    refusals.append("The column “\(name)” isn’t in the table any more.")
                    continue
                }
                states[position].draft.name = newName
                if let original = states[position].original, !changed.contains(original.lowercased()) { states[position].renamedOnly = true }
            case .moveColumn(let name, let target):
                guard let position = index(of: name) else { continue }
                var state = states.remove(at: position)
                state.isMoved = true
                state.renamedOnly = false
                states.insert(state, at: max(0, min(target, states.count)))
            case .addConstraint(let draft):
                if let problem = MySQLDDLStatements.constraintProblem(draft, server: server) {
                    refusals.append(problem)
                } else {
                    addedConstraints.append(draft)
                }
            case .dropConstraint(let name):
                if columnChecks[name.lowercased()] != nil {
                    // Its column is written again without it.
                    droppedColumnChecks.insert(name.lowercased())
                    if let position = states.firstIndex(where: { MySQLQuoting.isSameName($0.original ?? "", name) }) {
                        states[position].renamedOnly = false
                        changed.insert(name.lowercased())
                    }
                    continue
                }
                droppedConstraints.append((name, table.constraintKind(name)))
            case .addIndex(let draft):
                if let problem = MySQLDDLStatements.indexProblem(draft, server: server) ?? MariaDBDDL.indexProblem(draft, server: server) {
                    refusals.append(problem)
                } else {
                    addedIndexes.append(draft)
                }
            case .dropIndex(let name):
                droppedIndexes.append(name)
            case .setComment(let column, let text):
                if let column {
                    guard let position = index(of: column) else { continue }
                    states[position].draft.comment = text.isEmpty ? nil : text
                    states[position].renamedOnly = false
                    if let original = states[position].original { changed.insert(original.lowercased()) }
                } else {
                    tableComment = text
                }
            }
        }

        let context = Context(table: table, server: server)
        var clauses: [Clause] = []

        // Drops first, so names can be reused by what’s added.
        for name in dropped {
            clauses.append(Clause(sql: "DROP COLUMN \(Text.quote(name))", cost: context.dropColumnCost(name)))
        }
        let addsPrimaryKey = addedConstraints.contains { $0.kind == .primaryKey }
        for (name, kind) in droppedConstraints {
            let clause = MySQLDDLStatements.dropConstraintClause(name, kind: kind, server: server)
            clauses.append(Clause(sql: clause, cost: context.dropConstraintCost(kind ?? (name == "PRIMARY" ? .primaryKey : nil), addsPrimaryKey: addsPrimaryKey)))
        }
        for name in droppedIndexes {
            if name == "PRIMARY" {
                clauses.append(Clause(sql: "DROP PRIMARY KEY", cost: context.dropConstraintCost(.primaryKey, addsPrimaryKey: addsPrimaryKey)))
            } else {
                clauses.append(Clause(sql: "DROP INDEX \(Text.quote(name))", cost: context.table.isInnoDB ? .inplace : .copy))
            }
        }

        // Columns in their final order, each with its position when the order of the table’s own columns changed, or
        // when it’s new and comes before one of them.
        let naturalOrder = table.columns.map { $0.name.lowercased() }.filter { name in !dropped.contains { $0.lowercased() == name } }
        let orderChanged = states.compactMap { $0.original?.lowercased() } != naturalOrder
        // From 8.0.29 an ALTER that adds or drops a stored column instantly can reorder columns instantly too (moving a
        // column by itself still rebuilds the table).
        let addsStoredColumn = states.contains { $0.original == nil && ($0.draft.computedExpression?.isEmpty ?? true) && $0.draft.identity == nil }
        let dropsStoredColumn = dropped.contains { name in table.column(name).map { $0.computedExpression == nil && !table.isIndexed(name) } ?? false }
        let movesInstantly = context.instantAnywhere && context.allowsInstantColumns && (addsStoredColumn || dropsStoredColumn)
        var autoIncrementKeys: [String] = []
        for (position, state) in states.enumerated() {
            let place = position == 0 ? " FIRST" : " AFTER " + Text.quote(states[position - 1].draft.name)
            guard let original = state.original else {
                if let problem = MySQLDDLStatements.lostTextProblem(state.draft, server: server) { refusals.append(problem) }
                let needsPlace = states[(position + 1)...].contains { $0.original != nil }
                var sql = "ADD COLUMN " + MySQLDDLStatements.columnDefinition(state.draft, server: server)
                if needsPlace { sql += place }
                let isAutoIncrement = state.draft.identity != nil && (state.draft.computedExpression?.isEmpty ?? true)
                clauses.append(Clause(sql: sql, cost: context.addColumnCost(state.draft, isLast: !needsPlace),
                                      needsSharedLock: isAutoIncrement && context.table.isInnoDB))
                if isAutoIncrement, !addedConstraints.contains(where: { [.primaryKey, .unique].contains($0.kind) && $0.columns.first == state.draft.name }) {
                    autoIncrementKeys.append(state.draft.name)
                }
                continue
            }
            guard let column = table.column(original) else { continue }
            let needsPlace = state.isMoved && orderChanged
            if state.renamedOnly, !needsPlace, state.draft.name != original {
                clauses.append(Clause(sql: "RENAME COLUMN \(Text.quote(original)) TO \(Text.quote(state.draft.name))", cost: context.renameCost))
                continue
            }
            let isChanged = changed.contains(original.lowercased()) || state.draft.name != original
            guard isChanged || needsPlace else { continue }
            // The whole definition is written again: what MySQL didn’t give back whole would be changed.
            if let problem = MySQLDDLStatements.lostTextProblem(state.draft, original: column, server: server) { refusals.append(problem) }
            var definition = MySQLDDLStatements.columnDefinition(state.draft, isInvisible: state.isInvisible, server: server)
            let columnCheck = columnChecks[original.lowercased()]
            if let columnCheck, !droppedColumnChecks.contains(original.lowercased()) {
                definition += MariaDBDDL.columnCheck(columnCheck, column: original, renamedTo: state.draft.name)
            }
            var sql = state.draft.name == original ? "MODIFY COLUMN " + definition
                : "CHANGE COLUMN \(Text.quote(original)) " + definition
            if needsPlace { sql += place }
            var cost = context.alterColumnCost(column, to: state.draft)
            if needsPlace { cost = max(cost, movesInstantly ? .instant : context.rebuildCost) }
            if columnCheck != nil { cost = .copy }
            clauses.append(Clause(sql: sql, cost: cost))
        }
        for name in autoIncrementKeys {
            clauses.append(Clause(sql: "ADD UNIQUE KEY \(Text.quote(name)) (\(Text.quote(name)))", cost: .inplace))
            notes.append("\(mySQLOrMariaDB(server)) needs a key on an AUTO_INCREMENT column, so “\(name)” gets a unique key.")
        }

        // Keys, indexes and constraints after the columns they use.
        for constraint in addedConstraints {
            let clause = MySQLDDLStatements.constraintClause(constraint, table: table.ref)
            if constraint.kind == .foreignKey, !constraint.checksExistingRows, context.table.isInnoDB {
                preStatements = ["SET FOREIGN_KEY_CHECKS = 0"]
                postStatements = ["SET FOREIGN_KEY_CHECKS = 1"]
                clauses.append(Clause(sql: clause, cost: .inplace))
                notes.append("Existing rows aren’t checked against the foreign key “\(constraint.name)”.")
            } else {
                clauses.append(Clause(sql: clause, cost: context.addConstraintCost(constraint)))
            }
        }
        for index in addedIndexes {
            let method = index.method.uppercased()
            // FULLTEXT and SPATIAL indexes, and indexes on expressions (which add a hidden column), block writes.
            let hasExpression = index.keys.contains { $0.isExpression && !MySQLDDLStatements.isPrefixPart($0.column) }
            let blocks = method == "FULLTEXT" || method == "SPATIAL" || hasExpression
            clauses.append(Clause(sql: MySQLDDLStatements.addIndexClause(index, server: server), cost: context.addIndexCost(index),
                                  needsSharedLock: blocks && context.table.isInnoDB))
        }
        if let tableComment {
            clauses.append(Clause(sql: "COMMENT = " + Text.scriptLiteral(tableComment, noBackslashEscapes: Text.noBackslashEscapes(server)),
                                  cost: context.table.isInnoDB ? .inplace : .instant))
        }

        let refusalStatements = refusals.map(MySQLDDLStatements.refusal)
        guard !clauses.isEmpty else { return MySQLChangePlan(statements: refusalStatements, notes: notes) }
        let cost = clauses.map(\.cost).max() ?? .instant
        let sharedLock = clauses.contains(where: \.needsSharedLock)
        var algorithm: MySQLAlterAlgorithm
        var lock: MySQLAlterLock?
        switch cost {
        case .instant: algorithm = .instant
        case .inplace, .rebuild:
            algorithm = .inplace
            lock = sharedLock ? .shared : MySQLAlterLock.none
        case .copy: algorithm = .copy
        }
        var tail = ", ALGORITHM=" + algorithm.rawValue
        if let lock { tail += ", LOCK=" + lock.rawValue }
        var alter = "ALTER TABLE \(Text.qualified(table.ref))\n  " + clauses.map(\.sql).joined(separator: ",\n  ") + tail
        if context.keepsHistory { alter = MariaDBDDL.keepingHistory(alter) }
        notes += context.notes(for: cost, sharedLock: sharedLock, clauses: clauses)
        return MySQLChangePlan(statements: refusalStatements + preStatements + [alter] + postStatements, algorithm: algorithm, lock: lock,
                               rebuildsTable: cost >= .rebuild, notes: notes)
    }

    // MARK: Table options

    /// The plan for changing a table’s options (engine, row format, character set and collation, comment, the next
    /// AUTO_INCREMENT value, statistics, compression): one ALTER TABLE with the algorithm the costliest option needs.
    /// A new character set converts the columns too when `convertsColumns` (CONVERT TO CHARACTER SET, which copies the
    /// table); otherwise only the table’s default changes.
    static func planOptions(from old: MySQLTableOptions, to new: MySQLTableOptions, table: RelationalTableDetails, convertsColumns: Bool,
                            server: MySQLServerInfo?) -> MySQLChangePlan {
        if new.comment != old.comment, let problem = MySQLQuoting.commentProblem(new.comment, server: server) {
            return MySQLChangePlan(statements: [MySQLDDLStatements.refusal(problem)])
        }
        let context = Context(table: Table(table), server: server)
        var clauses: [Clause] = []
        let noBackslashEscapes = Text.noBackslashEscapes(server)
        func differs(_ lhs: String?, _ rhs: String?) -> Bool { (lhs ?? "").caseInsensitiveCompare(rhs ?? "") != .orderedSame }
        if let engine = new.engine, differs(old.engine, engine) { clauses.append(Clause(sql: "ENGINE = " + engine, cost: .copy)) }
        if differs(old.characterSet, new.characterSet) || differs(old.collation, new.collation) {
            var words = convertsColumns ? "CONVERT TO CHARACTER SET " : "DEFAULT CHARACTER SET "
            words += new.characterSet ?? MySQLCatalogTypeNames.characterSet(ofCollation: new.collation ?? "utf8mb4")
            if let collation = new.collation { words += " COLLATE " + collation }
            clauses.append(Clause(sql: words, cost: convertsColumns ? .copy : (context.table.isInnoDB ? .inplace : .copy)))
        }
        if let rowFormat = new.rowFormat, differs(old.rowFormat, rowFormat) { clauses.append(Clause(sql: "ROW_FORMAT = " + rowFormat, cost: context.rebuildCost)) }
        if let size = new.keyBlockSize, size != old.keyBlockSize { clauses.append(Clause(sql: "KEY_BLOCK_SIZE = \(size)", cost: context.rebuildCost)) }
        if new.comment != old.comment {
            clauses.append(Clause(sql: "COMMENT = " + Text.scriptLiteral(new.comment, noBackslashEscapes: noBackslashEscapes),
                                  cost: context.table.isInnoDB ? .inplace : .instant))
        }
        if let next = new.autoIncrement, next != old.autoIncrement { clauses.append(Clause(sql: "AUTO_INCREMENT = \(next)", cost: .inplace)) }
        for (name, oldValue, newValue) in [("STATS_PERSISTENT", old.statsPersistent, new.statsPersistent),
                                           ("STATS_AUTO_RECALC", old.statsAutoRecalc, new.statsAutoRecalc),
                                           ("STATS_SAMPLE_PAGES", old.statsSamplePages, new.statsSamplePages)] {
            if let newValue, differs(oldValue, newValue) { clauses.append(Clause(sql: name + " = " + newValue, cost: .inplace)) }
        }
        if let compression = new.compression, differs(old.compression, compression) {
            clauses.append(Clause(sql: "COMPRESSION = " + Text.literal(compression), cost: .inplace))
        }
        if let encryption = new.encryption, differs(old.encryption, encryption) {
            clauses.append(Clause(sql: "ENCRYPTION = " + Text.literal(encryption.uppercased()), cost: .copy))
        }
        guard !clauses.isEmpty else { return MySQLChangePlan() }
        // Other engines than InnoDB copy the table for anything but a comment.
        let cost = context.table.isInnoDB || clauses.allSatisfy({ $0.cost == .instant }) ? clauses.map(\.cost).max() ?? .inplace : .copy
        let algorithm: MySQLAlterAlgorithm = cost == .copy ? .copy : cost == .instant ? .instant : .inplace
        let lock: MySQLAlterLock? = algorithm == .inplace ? MySQLAlterLock.none : nil
        var statement = "ALTER TABLE \(Text.qualified(table.object.ref)) " + clauses.map(\.sql).joined(separator: ", ") + ", ALGORITHM=" + algorithm.rawValue
        if let lock { statement += ", LOCK=" + lock.rawValue }
        if context.keepsHistory { statement = MariaDBDDL.keepingHistory(statement) }
        return MySQLChangePlan(statements: [statement], algorithm: algorithm, lock: lock, rebuildsTable: cost >= .rebuild,
                               notes: context.notes(for: cost, sharedLock: false, clauses: clauses))
    }

    // MARK: Costs

    /// The rules, for one table on one server.
    struct Context {
        let table: Table
        let server: MySQLServerInfo?

        /// MariaDB, whose every supported version (10.11 and later) adds, drops and renames columns instantly.
        var isMariaDB: Bool { isMariaDBServer(server) }
        /// Instant ADD COLUMN anywhere and instant DROP COLUMN (8.0.29; MariaDB 10.4).
        var instantAnywhere: Bool { isMariaDB || (server?.supportsInstantAddDropAnywhere ?? true) }
        /// Instant ADD COLUMN as the last column (8.0.12; MariaDB 10.3).
        var instantLast: Bool { isMariaDB || (server?.isAtLeast(8, 0, 12) ?? true) }
        /// Instant RENAME COLUMN (8.0.28; MariaDB 10.5).
        var instantRename: Bool { isMariaDB || (server?.isAtLeast(8, 0, 28) ?? true) }
        /// The statement runs with a MariaDB system-versioned table’s history kept as it is.
        var keepsHistory: Bool { isMariaDB && table.isSystemVersioned }
        /// Whether the table can take an instant column change at all: InnoDB, no FULLTEXT index, not COMPRESSED, and
        /// fewer than 64 instant changes since its last rebuild.
        var allowsInstantColumns: Bool {
            table.isInnoDB && !table.hasFullText && table.rowFormat != "COMPRESSED" && !rowVersionsAreUsedUp
        }
        var rowVersionsAreUsedUp: Bool { instantAnywhere && (table.rowVersions ?? 0) >= MySQLTableDetails.maximumRowVersions }
        /// A rebuild: in place, but copying for a table with a FULLTEXT index (MySQL can’t rebuild one in place) or
        /// another engine.
        var rebuildCost: Cost { table.isInnoDB && !table.hasFullText ? .rebuild : .copy }

        func addColumnCost(_ draft: RelationalColumnDraft, isLast: Bool) -> Cost {
            guard table.isInnoDB else { return .copy }
            if let expression = draft.computedExpression, !expression.isEmpty {
                return draft.isPersisted ? .copy : .instant
            }
            if draft.identity != nil { return rebuildCost }
            if allowsInstantColumns && (instantAnywhere || (instantLast && isLast)) { return .instant }
            return rebuildCost
        }

        func dropColumnCost(_ name: String) -> Cost {
            guard table.isInnoDB else { return .copy }
            if table.isIndexed(name) { return rebuildCost }
            let column = table.column(name)
            if column?.computedExpression != nil, column?.isPersisted == false { return instantAnywhere ? .instant : .inplace }
            if allowsInstantColumns && instantAnywhere { return .instant }
            return rebuildCost
        }

        var renameCost: Cost { instantRename || !table.isInnoDB ? .instant : .inplace }

        func alterColumnCost(_ column: RelationalColumnInfo, to draft: RelationalColumnDraft) -> Cost {
            var cost = Cost.instant
            let oldType = MySQLAlterPlanner.normalizedType(column.type.name)
            let newType = MySQLAlterPlanner.normalizedType(draft.type)
            let oldCollation = column.collation?.lowercased() ?? ""
            let newCollation = draft.collation?.lowercased() ?? oldCollation
            let computedChanged = (column.computedExpression ?? "") != (draft.computedExpression ?? "") || column.isPersisted != draft.isPersisted
            let identityChanged = (column.identity != .none) != (draft.identity != nil)
            if computedChanged || identityChanged { return .copy }
            if oldType != newType || oldCollation != newCollation {
                guard oldCollation == newCollation else { return .copy }
                if MySQLAlterPlanner.isEnumAppend(from: oldType, to: newType) {
                    cost = max(cost, table.isInnoDB ? .instant : .copy)
                } else if MySQLAlterPlanner.isLengthGrowthInPlace(from: oldType, to: newType, collation: oldCollation) {
                    cost = max(cost, table.isInnoDB ? .inplace : .copy)
                } else {
                    return .copy
                }
            }
            if column.isNullable != draft.isNullable { cost = max(cost, rebuildCost) }
            if draft.name != column.name { cost = max(cost, renameCost) }
            if !table.isInnoDB, cost > .instant { return .copy }
            return cost
        }

        func addConstraintCost(_ constraint: RelationalConstraintDraft) -> Cost {
            guard table.isInnoDB else { return constraint.kind == .default ? .instant : .copy }
            switch constraint.kind {
            case .primaryKey: return rebuildCost
            case .unique: return .inplace
            case .foreignKey, .check: return .copy
            case .default: return .instant
            case .exclusion, .notNull: return .copy
            }
        }

        func dropConstraintCost(_ kind: RelationalConstraint.Kind?, addsPrimaryKey: Bool) -> Cost {
            guard table.isInnoDB else { return .copy }
            switch kind {
            case .primaryKey?: return addsPrimaryKey ? rebuildCost : .copy
            case .check?: return .instant
            default: return .inplace
            }
        }

        func addIndexCost(_ index: RelationalIndexDraft) -> Cost {
            guard table.isInnoDB else { return .copy }
            // The first FULLTEXT index rebuilds the table, to add the hidden column full-text search needs.
            if index.method.uppercased() == "FULLTEXT" && !table.hasFullText { return .rebuild }
            return .inplace
        }

        /// The sentences that say what a plan of this cost does.
        func notes(for cost: Cost, sharedLock: Bool, clauses: [Clause]) -> [String] {
            var notes: [String] = []
            let name = mySQLOrMariaDB(isMariaDB: isMariaDB)
            switch cost {
            case .instant:
                notes.append("\(name) makes this change instantly: only the table’s definition changes.")
            case .inplace:
                notes.append(sharedLock ? "\(name) makes this change in place." : "\(name) makes this change in place; reads and writes go on while it runs.")
            case .rebuild:
                notes.append(sharedLock ? "\(name) rebuilds the table in place, which takes time and free space for a big table."
                             : "\(name) rebuilds the table in place: reads and writes go on, but it takes time and free space for a big table.")
            case .copy:
                notes.append("\(name) copies the table to make this change: writes wait until it’s done, and it needs free space about the size of the table.")
                if !table.isInnoDB {
                    notes.append("The table’s engine is \(table.engine), which copies the table for most changes.")
                } else if table.hasFullText && clauses.contains(where: { $0.cost == .copy }) {
                    notes.append("The table has a FULLTEXT index, so \(name) can’t rebuild it in place.")
                }
            }
            if sharedLock, cost != .copy { notes.append("Writes to the table wait until the change is done; reads go on.") }
            if rowVersionsAreUsedUp, table.isInnoDB, cost >= .rebuild {
                notes.append("The table has had \(MySQLTableDetails.maximumRowVersions) instant changes since it was last rebuilt, so this change rebuilds it.")
            }
            return notes
        }
    }

    // MARK: Types

    /// A type name compared for changes: lower case, single spaces, no space before a parenthesis, integer display
    /// widths dropped (MySQL ignores them, but for ZEROFILL), and common synonyms made one.
    static func normalizedType(_ name: String) -> String {
        var text = name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        text = text.replacingOccurrences(of: " (", with: "(").replacingOccurrences(of: ", ", with: ",")
        for (synonym, type) in [("integer", "int"), ("boolean", "tinyint(1)"), ("bool", "tinyint(1)"), ("dec", "decimal"), ("numeric", "decimal"),
                                ("character varying", "varchar"), ("character", "char")] where text == synonym || text.hasPrefix(synonym + "(")
            || text.hasPrefix(synonym + " ") {
            text = type + text.dropFirst(synonym.count)
        }
        let base = MySQLCatalogTypeNames.baseType(text)
        if ["tinyint", "smallint", "mediumint", "int", "bigint"].contains(base), !text.contains("zerofill"), text != "tinyint(1)",
           let open = text.firstIndex(of: "("), let close = text.firstIndex(of: ")"), open < close {
            text.removeSubrange(open...close)
        }
        return text
    }

    /// Whether a type change only adds labels at the end of an ENUM or SET without changing how many bytes a value
    /// takes: an instant change.
    static func isEnumAppend(from old: String, to new: String) -> Bool {
        let oldBase = MySQLCatalogTypeNames.baseType(old)
        guard oldBase == "enum" || oldBase == "set", MySQLCatalogTypeNames.baseType(new) == oldBase else { return false }
        let oldLabels = MySQLCatalogTypeNames.labels(in: old)
        let newLabels = MySQLCatalogTypeNames.labels(in: new)
        guard newLabels.count > oldLabels.count, Array(newLabels.prefix(oldLabels.count)) == oldLabels else { return false }
        func storage(_ count: Int) -> Int {
            if oldBase == "enum" { return count <= 255 ? 1 : 2 }
            let bytes = (count + 7) / 8
            return bytes > 4 ? 8 : bytes
        }
        return storage(oldLabels.count) == storage(newLabels.count)
    }

    /// Whether a type change only makes a VARCHAR or VARBINARY longer without needing a second length byte (both up to
    /// 255 bytes, or both 256 and more): MySQL does that in place without a rebuild.
    static func isLengthGrowthInPlace(from old: String, to new: String, collation: String) -> Bool {
        let oldBase = MySQLCatalogTypeNames.baseType(old)
        guard oldBase == "varchar" || oldBase == "varbinary", MySQLCatalogTypeNames.baseType(new) == oldBase,
              let oldLength = length(old), let newLength = length(new), newLength >= oldLength else { return false }
        guard old.drop(while: { $0 != ")" }) == new.drop(while: { $0 != ")" }) else { return false }
        let perCharacter = oldBase == "varbinary" ? 1 : bytesPerCharacter(collation)
        return (oldLength * perCharacter <= 255) == (newLength * perCharacter <= 255)
    }

    /// A type’s length: 40 for "varchar(40)".
    static func length(_ type: String) -> Int? {
        guard let open = type.firstIndex(of: "("), let close = type.firstIndex(of: ")"), open < close else { return nil }
        return Int(type[type.index(after: open)..<close])
    }

    /// The most bytes a character takes in a collation’s character set (4 when unknown, the safe guess).
    static func bytesPerCharacter(_ collation: String) -> Int {
        switch MySQLCatalogTypeNames.characterSet(ofCollation: collation) {
        case "latin1", "latin2", "latin5", "latin7", "ascii", "binary", "cp1250", "cp1251", "cp1256", "cp1257", "cp850", "cp852", "cp866", "dec8",
             "greek", "hebrew", "hp8", "keybcs2", "koi8r", "koi8u", "macce", "macroman", "swe7", "tis620", "armscii8", "geostd8": 1
        case "ucs2", "gbk", "big5", "sjis", "cp932", "euckr", "gb2312": 2
        case "utf8", "utf8mb3", "ujis", "eucjpms": 3
        default: 4
        }
    }
}
