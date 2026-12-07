import AppKit
import PuggleDBKit
import SwiftUI

// MARK: What a kind adds to the explorer

/// What a kind's window adds to the shared explorer: its own items in the explorer's context menus (commands only its
/// window answers, for the nodes only its tree has), and its own properties and sections in the inspector's Details
/// pane. SQL Server's window has it (`SQLServer/Explorer/`), and MySQL's (`MySQL/Explorer/`). The shared explorer asks
/// for it with `windowController as? any RelationalExplorerKindSupport`.
@MainActor
protocol RelationalExplorerKindSupport: AnyObject {
    /// Adds the kind's items for what a context menu is for (the row clicked, or the rows selected) to the menu, each in
    /// its group.
    func addExplorerItems(for selection: RelationalTreeSelection, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu)

    /// The kind's own sections of the Details pane for a selection, after the shared ones; nil for none.
    func explorerDetailsSections(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> AnyView?

    /// Whether the kind's sections show and edit descriptions themselves (SQL Server's extended properties), so the
    /// shared Description section stays out.
    var explorerEditsDescriptions: Bool { get }

    /// The rows of the Details pane's Properties section for a selection, in the kind's own words and order, in place of
    /// the shared ones; nil for the shared ones. Nil unless the kind says otherwise.
    func explorerProperties(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> [(String, String)]?

    /// Reads what the kind's rows and sections show for a selection, as it's selected and again after a change. For a
    /// node in a table or view it may return the details it read with them, which the pane then doesn't read again; nil
    /// has the pane read the dialect's catalog's. Reads nothing unless the kind says otherwise.
    func readExplorerDetails(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) async throws -> RelationalTableDetails?

    /// Opens a node the kind opens with a tool of its own (double-click or Return: one of Query Store's reports, the
    /// job activity list, a log); true when it did.
    func openExplorerNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool
}

extension RelationalExplorerKindSupport {
    func explorerProperties(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) -> [(String, String)]? { nil }

    func readExplorerDetails(for selection: RelationalTreeSelection, connection: RelationalOpenConnection) async throws -> RelationalTableDetails? { nil }
}

/// What a kind's dialect plans itself for the explorer, reading what it needs from the server: renames that keep stored
/// code right, drops that know what depends on what's dropped, and stamps that show when a database's catalog changed.
/// SQL Server's dialect has it (`SQLServer/Explorer/`). Without it, the explorer writes renames and drops with the
/// dialect's `RelationalDDLWriting`, finds dependents through `RelationalScripting`, runs server-wide statements in the
/// session's default database, and refreshes only when it's asked to or makes a change itself.
nonisolated protocol RelationalExplorerPlanning: Sendable {
    /// The database statements about the whole server run in: creating and dropping databases (`master`).
    var explorerServerDatabase: String { get }

    /// The statements that rename what a target names, with notes on what still uses the old name.
    func explorerRenamePlan(_ target: RelationalDefinitionTarget, to name: String, session: any RelationalSession) async throws -> RelationalChangePlan

    /// The statements that drop the targets in a safe order, what else depends on them, and the foreign keys elsewhere that
    /// point at them.
    func explorerDropPlan(_ targets: [RelationalDefinitionTarget], options: RelationalExplorerDropOptions, session: any RelationalSession) async throws
        -> RelationalExplorerDropPlan

    /// A short text for each database that changes whenever its catalog does (objects made, altered or dropped), to tell
    /// when the explorer shows something stale, by the database's name as written (`RelationalCatalogStamps`). A database
    /// missing from the answer isn't checked.
    func explorerStamps(of databases: [String], session: any RelationalSession) async throws -> [ScalarName: String]

    /// The statements that let rows copied into `table` keep their identity values, and the ones that put it back; empty
    /// when the kind needs none.
    func explorerIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String])

    /// The SELECT of a table's or view's first rows (all of them for nil), every column named, as Select Top Rows
    /// opens it.
    func explorerSelectTopSQL(_ object: RelationalObjectRef, isView: Bool, rows: Int?, session: any RelationalSession) async throws -> String

    /// Runs a change's statements the kind's way (SQL Server: one batch each, on a connection of its own, in one
    /// transaction with `SET XACT_ABORT ON` when they run together), throwing `RelationalExplorerChangeFailure` for the
    /// statement that failed.
    func explorerRun(_ change: RelationalChange, session: any RelationalSession) async throws
}

/// Why a change failed: the server's message, which statement it was, and what was applied before it ("applied so
/// far"), so the review sheet can say what state things are in.
nonisolated struct RelationalExplorerChangeFailure: LocalizedError, Sendable {
    let message: String
    /// The statement that failed, from 0, of how many.
    let statement: Int
    let count: Int
    /// The statements ran in one transaction, so none of them was applied.
    let wasTogether: Bool
    /// The error the statement threw, when it's known.
    let cause: (any Error)?

    init(_ error: any Error, statement: Int, of count: Int, together: Bool) {
        self.init(message: (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription, statement: statement, of: count, together: together,
                  cause: error)
    }

    init(message: String, statement: Int, of count: Int, together: Bool, cause: (any Error)? = nil) {
        self.message = message
        self.statement = statement
        self.count = count
        wasTogether = together
        self.cause = cause
    }

    /// The failure with the kind's advice, when a lock kept its statement from running.
    func advised(by syntax: any RelationalSyntax) -> Self {
        Self(message: RelationalChange.advised(message, cause, by: syntax), statement: statement, of: count, together: wasTogether, cause: cause)
    }

    var errorDescription: String? {
        if cause is CancellationError {
            return RelationalChange.Failure.stopped(at: statement + 1, of: count, applied: statement, rolledBack: wasTogether)
        }
        guard count > 1 else { return message }
        let number = statement + 1
        if wasTogether { return "Statement \(number) of \(count) failed, so none of them was applied. " + message }
        if number == 1 { return "Statement 1 of \(count) failed, so nothing was applied. " + message }
        let applied = number == 2 ? "Statement 1 was applied" : "Statements 1–\(number - 1) were applied"
        return "\(applied); statement \(number) of \(count) failed, and the rest weren’t run. " + message
    }
}

/// Choices for a drop.
nonisolated struct RelationalExplorerDropOptions: Hashable, Sendable {
    /// Drops the foreign keys in other tables that point at a table being dropped (otherwise they stop it).
    var dropsReferencingForeignKeys = false
    /// Closes other connections to a database being dropped first.
    var closesConnections = false
    /// Drops what depends on the objects with them, for kinds that can (CASCADE).
    var cascade = false
}

/// What a drop runs, and what the drop sheet shows before it does.
nonisolated struct RelationalExplorerDropPlan: Sendable {
    /// The statements, in order (without their closing semicolons).
    var statements: [String]
    /// What the person should know: what stops working, what stops the drop.
    var notes: [String] = []
    /// What else uses what's dropped.
    var dependents: [RelationalDefinitionTarget] = []
    /// Foreign keys in other tables that point at a table being dropped.
    var referencingForeignKeys: [RelationalConstraintReference] = []
    /// The statements run in one transaction (not a database's drop).
    var runsInTransaction = true
    /// What the review says about how the statements run, in place of the words for its mode (`RelationalChange.runNote`):
    /// why each DROP runs on its own, when the dialect says (`RelationalStatementIsolation.dropOneAtATimeNote`). Nil for
    /// those words.
    var runNote: String?
}

/// A kind that empties several tables together even when foreign keys point at some of them from others among them
/// (Truncate… with several tables selected): SQLite, whose deletes check those keys when the transaction commits, and
/// MySQL, with its foreign key checks off on the change's own connection. Without it, as on SQL Server, TRUNCATE refuses a
/// table a foreign key points at, even from a table emptied with it.
nonisolated protocol RelationalLinkedTruncating: Sendable {
    /// The statements that empty `tables` when foreign keys point at some of them from others among them, and what the
    /// review says about them; nil when they can't be emptied that way. `pointedAtFromElsewhere`: foreign keys in tables
    /// left alone point at them too.
    func truncateLinked(_ tables: [RelationalObjectRef], options: Set<String>, pointedAtFromElsewhere: Bool) -> (statements: [String], note: String?)?

    /// The review's sentence when foreign keys from tables left alone stop the tables being emptied (`keys`: those keys,
    /// listed as "orders (fk_orders_customer)"; `one`: a single table), or nil for the server's TRUNCATE refusing them.
    func truncateStoppedSentence(listing keys: String, one: Bool) -> String?
}

nonisolated extension RelationalLinkedTruncating {
    func truncateStoppedSentence(listing keys: String, one: Bool) -> String? { nil }
}

/// What the shared Drop and Truncate reviews and the Dump sheet say of a kind, where that isn't what's true of most kinds:
/// whether its tables have indexes and triggers (Redshift's have neither, nor do Snowflake's as PuggleDB lists them: no
/// triggers, and indexes only on hybrid tables), what comes with tables in a dump, whether a dropped table can come back
/// (Snowflake's UNDROP TABLE), and whether a dump can start with USE (Redshift has none). Without it, the sheets say what's
/// true of most kinds (`RelationalSheetWords`).
nonisolated protocol RelationalSheetFacts: Sendable {
    /// Whether the kind's tables have indexes and triggers: the Drop review says they go with a table, the Truncate
    /// review that a table's indexes stay, and the Dump sheet that they come with the tables it dumps, with a choice to
    /// leave them out.
    var tablesHaveIndexesAndTriggers: Bool { get }

    /// What the Dump sheet says comes with the tables it dumps by name, in a sentence or two.
    var dumpedTablesNote: String { get }

    /// What the Drop review says of getting `tables` dropped tables back, in a sentence: that it can't be done, unless
    /// the dialect says otherwise.
    func tableDropUndoSentence(tables: Int) -> String

    /// Whether a dump can start with a USE that names its database, which the Dump sheet offers: it can, unless the
    /// dialect says otherwise.
    var dumpsStartWithUse: Bool { get }
}

nonisolated extension RelationalSheetFacts {
    func tableDropUndoSentence(tables: Int) -> String { "This can’t be undone." }

    var dumpsStartWithUse: Bool { true }
}

/// The Drop and Truncate reviews' and the Dump sheet's words for a kind, from its dialect (`RelationalSheetFacts`), or
/// what's true of most kinds.
enum RelationalSheetWords {
    /// What the Dump sheet says comes with the tables it dumps by name, unless the dialect says otherwise.
    static let dumpedTablesNote = "Their keys, indexes and triggers come with them; foreign keys to tables left out are left out too."

    /// Whether a kind's tables have indexes and triggers: they do, unless its dialect says otherwise.
    static func haveIndexesAndTriggers(_ dialect: any RelationalDialect) -> Bool {
        (dialect as? any RelationalSheetFacts)?.tablesHaveIndexesAndTriggers ?? true
    }

    /// The Dump sheet's note on the tables it dumps by name, in the dialect's words.
    static func dumpedTablesNote(_ dialect: any RelationalDialect) -> String {
        (dialect as? any RelationalSheetFacts)?.dumpedTablesNote ?? dumpedTablesNote
    }

    /// What the Drop review says of getting `tables` dropped tables back, in the dialect's words.
    static func tableDropUndoSentence(_ dialect: any RelationalDialect, tables: Int) -> String {
        (dialect as? any RelationalSheetFacts)?.tableDropUndoSentence(tables: tables) ?? "This can’t be undone."
    }

    /// Whether the Dump sheet offers to start the dump with USE.
    static func dumpsStartWithUse(_ dialect: any RelationalDialect) -> Bool {
        (dialect as? any RelationalSheetFacts)?.dumpsStartWithUse ?? true
    }
}

// MARK: Context menus

/// The groups of an explorer row's context menu, in the order they're laid out; a separator goes between groups that
/// have items. The shared explorer and the kind put their items in the group they belong to, so they read as one menu.
enum RelationalExplorerMenuGroup: Int, CaseIterable, Comparable {
    /// Revealing a search result where it is.
    case reveal
    /// Opening what the row is: Open Table, Structure, Show DDL, Modify in Console.
    case open
    /// Making something new: New Console, New Database…, New Schema…, New ▸.
    case create
    /// Running something: Select Top Rows, Execute Procedure….
    case run
    /// Looking closer: Script As ▸, Show Dependencies, Show Diagram.
    case inspect
    /// Moving data: Import…, Export…, Copy Table, Paste Tables…, Duplicate Table…, dumps and scripts.
    case transfer
    /// The kind's tools for it: properties, backups, maintenance, the server's tools.
    case manage
    /// Copy Name, Copy Qualified Name.
    case copy
    /// Rename…, Truncate….
    case change
    /// Drop….
    case remove
    /// Refresh, Edit Connection…, Disconnect.
    case refresh

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// An explorer context menu as it's put together: items go into groups (`RelationalExplorerMenuGroup`), and `fill`
/// lays the groups out in order. The window's commands go to the window the explorer is in (`window`), even when
/// another window is key, since a right-click doesn't make a window key; they act on the explorer's selection, which
/// the row clicked joins first, and are enabled as the window says.
@MainActor
final class RelationalExplorerMenu {
    /// The window whose commands the menu's items send.
    let window: RelationalWindowController?
    private var groups: [RelationalExplorerMenuGroup: [NSMenuItem]] = [:]

    init(window: RelationalWindowController?) {
        self.window = window
    }

    /// A window command: `action` sent to the window, with an optional represented object or tag.
    func command(_ title: String, _ action: Selector, symbol: String? = nil, in group: RelationalExplorerMenuGroup, representedObject: Any? = nil,
                 tag: Int = 0) {
        let item = Self.item(title, action, symbol)
        item.target = window
        item.representedObject = representedObject
        item.tag = tag
        add(item, in: group)
    }

    /// An item another object acts on (the explorer's own: Copy Name, Refresh).
    func local(_ title: String, _ action: Selector, target: AnyObject, symbol: String? = nil, in group: RelationalExplorerMenuGroup,
               representedObject: Any? = nil) {
        let item = Self.item(title, action, symbol)
        item.target = target
        item.representedObject = representedObject
        add(item, in: group)
    }

    /// A submenu of items.
    func submenu(_ title: String, symbol: String? = nil, in group: RelationalExplorerMenuGroup, items: [NSMenuItem]) {
        guard !items.isEmpty else { return }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        let menu = NSMenu(title: title)
        for child in items { menu.addItem(child) }
        item.submenu = menu
        add(item, in: group)
    }

    /// Adds an item to a group, unless it sends a shared command the window's kind has no use for
    /// (`RelationalWindowController.unusedSharedCommands`: New Schema… in a MySQL window).
    func add(_ item: NSMenuItem, in group: RelationalExplorerMenuGroup) {
        if let action = item.action, let window, type(of: window).unusedSharedCommands.contains(action) { return }
        groups[group, default: []].append(item)
    }

    /// Whether the menu has an item sending `action` (the kind leaves out what the shared explorer added).
    func contains(_ action: Selector) -> Bool {
        groups.values.contains { $0.contains { $0.action == action || $0.submenu?.items.contains { $0.action == action } == true } }
    }

    /// Every item, group by group.
    var items: [NSMenuItem] {
        RelationalExplorerMenuGroup.allCases.flatMap { groups[$0] ?? [] }
    }

    /// Puts the items in a menu, the groups in order with a separator between them.
    func fill(_ menu: NSMenu) {
        for group in RelationalExplorerMenuGroup.allCases {
            guard let items = groups[group], !items.isEmpty else { continue }
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            for item in items { menu.addItem(item) }
        }
    }

    /// A menu item for a window command, with an SF Symbol.
    static func item(_ title: String, _ action: Selector?, _ symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }
}

// MARK: Running changes

/// Runs the explorer's changes (and the inspector's) on a connection, for the shared review sheet
/// (`RelationalChangeState`): on the connection's session, with the dialect it had when the review opened. A failure that
/// means the connection was lost marks it so (`RelationalOpenConnection.noteFailure`).
final class RelationalExplorerChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax

    /// Nil when the connection isn't connected.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.session != nil }
    var changeSyntax: any RelationalSyntax { syntax }
    var stopsChanges: Bool { syntax is any RelationalChangeLocking }

    /// Runs the change the kind's way when its dialect has one (`RelationalExplorerPlanning.explorerRun`), else as
    /// `RelationalChange.run` does; a failure says what was applied before it.
    func runChange(_ change: RelationalChange) async throws {
        guard let session = connection.session else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        do {
            if let planner = session.dialect as? any RelationalExplorerPlanning {
                try await planner.explorerRun(change, session: session)
            } else {
                try await change.run(on: session)
            }
        } catch let failure as RelationalExplorerChangeFailure {
            throw failure.advised(by: syntax)
        } catch let failure as RelationalChange.Failure {
            throw RelationalExplorerChangeFailure(message: failure.message, statement: (failure.statement ?? 1) - 1, of: failure.count,
                                                  together: change.mode == .together)
        } catch {
            connection.noteFailure(error)
            throw error
        }
    }
}

nonisolated extension RelationalChange {
    /// A change made of a dialect's statements, which may end with a semicolon (the change adds its own).
    init(dialectStatements: [String], mode: Mode, database: String, dialect: any RelationalDialect) {
        let statements = dialectStatements.map(RelationalChange.trimmed).filter { !$0.isEmpty }
        self.init(statements: statements, mode: mode, database: database, dialect: dialect)
    }

    /// A statement without the white space and semicolons it ends with.
    static func trimmed(_ statement: String) -> String {
        var text = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }
}

// MARK: Targets

nonisolated extension RelationalDefinitionTarget {
    /// What a drop of the target is, in the dialect's terms.
    var dropTarget: RelationalDropTarget {
        switch self {
        case .object(let ref, let kind): return .object(ref, kind)
        case .routine(let routine): return .routine(routine)
        case .schema(let database, let name): return .schema(database: database, name: name)
        case .index(let ref, let name): return .index(ref, name)
        case .trigger(let ref, let name): return .trigger(ref, name)
        case .other(let kind, let database, let schema, let name, let parent):
            if kind == "database" { return .database(name) }
            if let parent, RelationalExplorerKinds.constraintKinds.contains(kind) { return .constraint(parent, name) }
            return .other(kind: kind, database: database, schema: schema, name: name, parent: parent)
        }
    }

    /// The table-like object it is, when it's one.
    var objectRef: RelationalObjectRef? {
        if case .object(let ref, _) = self { ref } else { nil }
    }
}

/// The node kinds the shared explorer knows by name: the contract's ("database", "schema", "table", "view", "column")
/// and a few every SQL kind shares.
nonisolated enum RelationalExplorerKinds {
    static let database = "database"
    static let schema = "schema"
    static let table = "table"
    static let view = "view"
    static let column = "column"
    /// The kinds of constraint a `.other` target can name, in the words SQL kinds use.
    static let constraintKinds: Set<String> = [
        "constraint", "key", "primaryKey", "uniqueKey", "foreignKey", "checkConstraint", "defaultConstraint", "edgeConstraint",
    ]
}
