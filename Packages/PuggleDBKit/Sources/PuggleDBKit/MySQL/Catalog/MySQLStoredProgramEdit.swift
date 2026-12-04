import Foundation

// MARK: Edits

/// How an edit of a procedure, function or trigger is made: the statements a review shows first, what they drop, what’s
/// worth knowing, and what `run` does to keep the old one when MySQL refuses the new one.
///
/// MySQL has no CREATE OR REPLACE for these, and commits each statement as it runs. So an edit of a routine’s
/// characteristics alone is an ALTER, which keeps it in place; any other edit drops the object and makes it again for
/// whoever runs it (`DEFINER = CURRENT_USER`, as drafts do), and a routine’s new name makes it under that name before the
/// old one is dropped. The session is given the `sql_mode` and `collation_connection` the object was made under first,
/// and the privileges granted on a routine itself, which MySQL takes away with it, are granted again.
public struct MySQLStoredProgramEdit: Hashable, Sendable {
    /// How the server makes the edit.
    public enum Way: Hashable, Sendable {
        /// Nothing differs from what the server has.
        case nothing
        /// ALTER PROCEDURE or ALTER FUNCTION, in place.
        case alter
        /// DROP, then CREATE.
        case replace
        /// CREATE under the new name, then DROP of the old one.
        case rename
    }

    public var way: Way
    /// "procedure", "function" or "trigger".
    public var what: String
    /// Its name as the server has it.
    public var name: String
    /// The database the statements run in.
    public var database: String
    /// Session settings sent first, on the same connection.
    public var setup: [String]
    /// The statements, in order, without closing semicolons.
    public var statements: [String]
    /// What’s dropped, as a script that makes it again: its definition as the server has it, and the privileges granted
    /// on it. Nil when nothing is dropped.
    public var dropped: String?
    /// What to know before running it, a sentence or two each.
    public var notes: [String]
    /// A statement that has MySQL check the new definition before anything is dropped, without making it; nil for an
    /// edit that drops nothing first, and before MySQL 8.0.29.
    var check: String?
    /// Where in `statements` the new one is made and the old one dropped.
    var createIndex: Int?
    var dropIndex: Int?
    /// What’s edited, as it was read: one that’s different by the time the edit runs is left alone. Nil for an edit that
    /// drops nothing.
    var original: Original?
    /// The statements that put the old one back, the first that works: for its definer, then for whoever runs it.
    var restore: [Restore]
    /// The statements that grant the privileges on the old one again, once it’s put back.
    var restoreGrants: [String]
    /// Who it was made for, when that’s someone else than who it’s made again for.
    var otherDefiner: String?
    /// The server is MariaDB, whose sentences name it.
    var isMariaDB = false

    init(way: Way, what: String, name: String, database: String, setup: [String] = [], statements: [String] = [], dropped: String? = nil,
         notes: [String] = [], check: String? = nil, createIndex: Int? = nil, dropIndex: Int? = nil, original: Original? = nil, restore: [Restore] = [],
         restoreGrants: [String] = [], otherDefiner: String? = nil) {
        self.way = way
        self.what = what
        self.name = name
        self.database = database
        self.setup = setup
        self.statements = statements
        self.dropped = dropped
        self.notes = notes
        self.check = check
        self.createIndex = createIndex
        self.dropIndex = dropIndex
        self.original = original
        self.restore = restore
        self.restoreGrants = restoreGrants
        self.otherDefiner = otherDefiner
    }

    /// A statement that puts the old one back.
    struct Restore: Hashable, Sendable {
        var statement: String
        /// For whoever runs it, rather than for its definer.
        var isForYou = false
    }

    /// A procedure, function or trigger as it was read to edit.
    enum Original: Hashable, Sendable {
        case routine(MySQLRoutineDefinition)
        case trigger(MySQLTriggerDefinition)

        /// Whether the server still has it as it was read: its parts, the settings it was made under, and the privileges
        /// other accounts have on it.
        func isCurrent(session: any RelationalSession) async throws -> Bool {
            let server = (session.dialect as? MySQLDialect)?.server
            let reader = MySQLCatalogReader(server: server)
            switch self {
            case .routine(let old):
                func privileges(_ grants: [MySQLGrant]?) -> Set<MySQLGrant>? {
                    grants.map { Set($0.filter { $0.grantee.description != server?.currentUser }.map {
                        MySQLGrant(grantee: $0.grantee, level: $0.level, privileges: $0.privileges.sorted(), withGrantOption: $0.withGrantOption)
                    }) }
                }
                let now = try await reader.routineDefinition(old.routine, session: session)
                return now.draft == old.draft && now.sqlMode == old.sqlMode && now.collation == old.collation && privileges(now.grants) == privileges(old.grants)
            case .trigger(let old):
                var now = try await reader.triggerDefinition(old.draft.name, on: old.draft.table, session: session)
                // Its place is written from its neighbors, which may come and go.
                now.draft.order = old.draft.order
                return now.draft == old.draft && now.sqlMode == old.sqlMode && now.collation == old.collation
            }
        }
    }

    /// The level privileges on a routine itself are granted at.
    static func level(of draft: MySQLRoutineDraft) -> MySQLPrivilegeLevel {
        draft.kind == .procedure ? .procedure(database: draft.database, name: draft.name) : .function(database: draft.database, name: draft.name)
    }
}

extension MySQLDialect {
    /// The dialect as it reads and writes text under another `sql_mode`, such as the one a stored program was made under:
    /// how its strings and double quotes read depends on it.
    public func reading(sqlMode: String) -> MySQLDialect {
        guard var server else { return self }
        server.sqlMode = sqlMode
        return MySQLDialect(server: server)
    }

    /// How an edit of a procedure or function is made (`MySQLStoredProgramEdit`).
    public func editRoutine(_ old: MySQLRoutineDefinition, to draft: MySQLRoutineDraft) -> MySQLStoredProgramEdit {
        let what = old.draft.kind == .procedure ? "procedure" : "function"
        var edit = MySQLStoredProgramEdit(way: .nothing, what: what, name: old.draft.name, database: old.draft.database)
        edit.isMariaDB = isMariaDBServer(server)
        guard draft != old.draft else { return edit }
        if let statement = draft.alterStatement(from: old.draft, server: server) {
            edit.way = .alter
            edit.statements = [statement]
            edit.notes = ["Only what \(mySQLOrMariaDB(server)) changes in place differs, so the \(what) stays, with its definer and the privileges granted on it."]
            return edit
        }
        // The statements that make it run under its own SQL mode, so their literals are written in it.
        let made = reading(sqlMode: old.sqlMode).server
        let create = draft.statement(server: made)
        let drop = drop(.routine(old.routine), cascade: false)
        func granting(_ grants: [MySQLGrant], on draft: MySQLRoutineDraft) -> [String] {
            grants.flatMap { grant -> [String] in
                var again = grant
                again.level = MySQLStoredProgramEdit.level(of: draft)
                return MySQLAccounts.grantChanges(for: grant.grantee, from: [], to: [again], server: server ?? MySQLServerInfo()).statements
            }
        }
        // Whoever makes a routine is given its own privileges by the server.
        let grants = (old.grants ?? []).filter { $0.grantee.description != server?.currentUser }
        let regrants = granting(grants, on: draft)
        edit.setup = storedProgramSetup(sqlMode: old.sqlMode, collation: old.collation)
        edit.otherDefiner = otherDefiner(old.definer)
        if draft.name.caseInsensitiveCompare(old.draft.name) == .orderedSame {
            edit.way = .replace
            edit.statements = drop + [create] + regrants
            edit.dropIndex = 0
            edit.createIndex = drop.count
            edit.restore = Self.restoring([old.createStatement])
            edit.restoreGrants = granting(grants, on: old.draft)
            if isMariaDBServer(server) || server?.isAtLeast(8, 0, 29) ?? true {
                edit.check = draft.header(server: made, name: old.draft.name, ifNotExists: true) + MySQLCreateStatement.withoutSemicolon(draft.body)
            }
            edit.notes.append(isMariaDBServer(server)
                ? "It’s dropped and made again. MariaDB commits each statement as it runs, so this can’t be rolled back."
                : "MySQL has no CREATE OR REPLACE for a \(what), so it’s dropped and made again. MySQL commits each statement as it runs, "
                + "so this can’t be rolled back.")
            edit.notes.append(Self.keepingNote(kind: what, isChecked: edit.check != nil, server: server))
        } else {
            edit.way = .rename
            edit.statements = [create] + regrants + drop
            edit.createIndex = 0
            edit.dropIndex = edit.statements.count - 1
            edit.notes.append("\(mySQLOrMariaDB(server)) can’t rename a \(what), so it’s made under its new name and the old one is dropped. \(mySQLOrMariaDB(server)) commits each statement as it "
                + "runs, so this can’t be rolled back. Whatever calls it by its old name stops working until that’s changed.")
        }
        edit.original = .routine(old)
        let script = MySQLCreateStatement.scripted(old.createStatement)
        edit.dropped = ([script] + granting(old.grants ?? [], on: old.draft).map { $0 + ";" }).joined(separator: "\n")
        if let definer = edit.otherDefiner {
            edit.notes.append("It was made for \(definer). It’s made again for you, \(server?.currentUser ?? "")"
                + (draft.securityType.uppercased() == "INVOKER" ? "." : ", and runs with your privileges instead of \(definer)’s."))
        }
        if old.grants == nil {
            edit.notes.append("Privileges granted on the \(what) itself go when it’s dropped, and this account can’t see whether there are any "
                + "(they’re in mysql.procs_priv). Ask an administrator to grant them again.")
        } else if !grants.isEmpty {
            edit.notes.append("The privileges granted on it go when it’s dropped, so they’re granted again to \(Self.list(grants.map(\.grantee.description))).")
        }
        if let written = draft.written, written.parameters != draft.parameters,
           MySQLSplit(written.text, mode: MySQLSyntaxMode(sqlMode: old.sqlMode)).source.tokens.contains(where: { $0.kind == .comment }) {
            edit.notes.append("The comments in its parameter list go, since its parameters change.")
        }
        edit.notes += settingsNotes(setup: edit.setup, collation: old.collation)
        return edit
    }

    /// How an edit of a trigger is made (`MySQLStoredProgramEdit`): always DROP, then CREATE, since a table’s rows must
    /// never fire both.
    public func editTrigger(_ old: MySQLTriggerDefinition, to draft: MySQLTriggerDraft) -> MySQLStoredProgramEdit {
        var edit = MySQLStoredProgramEdit(way: .nothing, what: "trigger", name: old.draft.name, database: old.draft.table.database)
        edit.isMariaDB = isMariaDBServer(server)
        guard draft != old.draft else { return edit }
        let drop = drop(.trigger(old.draft.table, old.draft.name), cascade: false)
        edit.way = .replace
        edit.setup = storedProgramSetup(sqlMode: old.sqlMode, collation: old.collation)
        edit.statements = drop + [draft.statement]
        edit.dropIndex = 0
        edit.createIndex = drop.count
        var made = old.createStatement
        if let text = MySQLStoredProgramText.trigger(old.createStatement, sqlMode: old.sqlMode) {
            made = text.header + old.draft.orderClause + " " + text.body
            // In its place, or after the others when the trigger its place is written from has gone.
            edit.restore = Self.restoring(old.draft.order == nil ? [made] : [made, text.header + " " + text.body])
        } else {
            edit.restore = Self.restoring([made])
        }
        edit.original = .trigger(old)
        edit.dropped = MySQLCreateStatement.scripted(made)
        if isMariaDBServer(server) || server?.isAtLeast(8, 0, 29) ?? true {
            edit.check = draft.header(name: old.draft.name, ifNotExists: true) + MySQLCreateStatement.withoutSemicolon(draft.body)
        }
        edit.notes.append(isMariaDBServer(server)
            ? "It’s dropped and made again. MariaDB commits each statement as it runs, so this can’t be rolled back, and rows that change between the "
                + "two don’t fire it."
            : "MySQL has no CREATE OR REPLACE for a trigger, so it’s dropped and made again. MySQL commits each statement as it runs, so this can’t "
            + "be rolled back, and rows that change between the two don’t fire it.")
        edit.notes.append(Self.keepingNote(kind: "trigger", isChecked: edit.check != nil, server: server))
        edit.otherDefiner = otherDefiner(old.definer)
        if let definer = edit.otherDefiner {
            edit.notes.append("It was made for \(definer). It’s made again for you, \(server?.currentUser ?? ""), and runs with your privileges instead of \(definer)’s.")
        }
        edit.notes += settingsNotes(setup: edit.setup, collation: old.collation)
        return edit
    }

    /// The statements that put an old one back: each for its definer, then each for whoever runs it.
    private static func restoring(_ statements: [String]) -> [MySQLStoredProgramEdit.Restore] {
        statements.map { .init(statement: $0) } + statements.map { .init(statement: MySQLCreateStatement(text: $0).withoutDefiner, isForYou: true) }
    }

    /// The session settings a stored program was made under, where the session’s differ: its `sql_mode`, and the
    /// collation its literals compare with (only one of utf8mb4, the character set the client writes in).
    private func storedProgramSetup(sqlMode: String, collation: String?) -> [String] {
        var statements: [String] = []
        if let server, sqlMode != server.sqlMode { statements.append("SET SESSION sql_mode = " + MySQLCatalogText.literal(sqlMode)) }
        if let server, let collation, collation.hasPrefix("utf8mb4_"), collation != server.collation {
            statements.append("SET SESSION collation_connection = " + MySQLCatalogText.literal(collation))
        }
        return statements
    }

    /// What to know about the session settings a stored program was made under: that they’re set first, or that its
    /// collation isn’t (one of another character set than the client’s).
    private func settingsNotes(setup: [String], collation: String?) -> [String] {
        var notes = setup.isEmpty ? [] : ["It keeps the session settings it was made under, which are set first on the connection that makes it."]
        if let server, let collation, !collation.hasPrefix("utf8mb4_"), collation != server.collation {
            notes.append("It was made by a client whose text has the collation \(collation), and is made again with this connection’s, \(server.collation): how the "
                + "text written in it compares may change.")
        }
        return notes
    }

    /// What’s done so an edit MySQL refuses keeps the old one.
    private static func keepingNote(kind: String, isChecked: Bool, server: MySQLServerInfo?) -> String {
        let name = mySQLOrMariaDB(server)
        guard isChecked else { return "If \(name) refuses the new definition once the old one is dropped, PuggleDB puts the old one back." }
        return "First \(name) checks the new definition (CREATE \(kind.uppercased()) IF NOT EXISTS, which makes nothing while the old one is there), so a mistake "
            + "it finds drops nothing. If it still refuses it once the old one is dropped, PuggleDB puts the old one back."
    }

    /// Who an object was made for, when that isn’t the account the session runs as; nil otherwise.
    private func otherDefiner(_ definer: String) -> String? {
        guard let user = server?.currentUser, !user.isEmpty, !definer.isEmpty, definer != user else { return nil }
        return definer
    }

    /// "a", "a and b", "a, b and c".
    private static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }
}

// MARK: Running

/// Why an edit stopped, and what became of the procedure, function or trigger it was editing.
public struct MySQLStoredProgramEditError: LocalizedError, Sendable {
    /// What the edit left.
    public enum Outcome: Hashable, Sendable {
        /// Nothing was dropped or changed.
        case untouched
        /// The old one was dropped, and put back; `madeForYou` when only as the account’s own, and why the privileges granted
        /// on it couldn’t be granted again, when they couldn’t.
        case putBack(madeForYou: Bool, withoutGrants: String? = nil)
        /// The old one was dropped (or may have been: nothing is `applied` then), and couldn’t be put back, for the reason
        /// given.
        case lost(String)
        /// The server’s answer didn’t come (stopped, out of time, the connection lost), so what it has isn’t known: for a
        /// replacement, one of that name.
        case unclear
        /// The new one was made; a statement after it failed.
        case partly
    }

    public var outcome: Outcome
    /// Why the statement failed, as the server said (with its advice).
    public var reason: String
    /// The statements that ran and stay done.
    public var applied: [String]
    /// The error the statement threw, so a lost connection can be told apart.
    public var underlying: any Error
    /// The edit that stopped.
    public var edit: MySQLStoredProgramEdit

    public var errorDescription: String? {
        let what = edit.what
        let name = mySQLOrMariaDB(isMariaDB: edit.isMariaDB)
        let sentence: String
        switch outcome {
        case .untouched:
            sentence = edit.way == .alter ? "The \(what) wasn’t changed." : "Nothing was dropped or changed."
        case .putBack(let madeForYou, let withoutGrants):
            sentence = "The new one couldn’t be made once the old one was dropped, so PuggleDB put the old one back"
                + (madeForYou ? ", made for you instead of \(edit.otherDefiner ?? "its definer")." : ".")
                + (withoutGrants.map { " The privileges granted on it couldn’t be granted again (\($0)); they’re listed with its old definition." } ?? "")
        case .lost(let problem):
            sentence = applied.isEmpty
                ? "\(name)’s answer to the drop didn’t come, and the old one couldn’t be put back (\(problem)), so the \(what) may be gone. If it is, copy its "
                    + "old definition from here to make it again."
                : "The new one couldn’t be made once the old one was dropped, and the old one couldn’t be put back (\(problem)), so the \(what) is gone. Copy "
                    + "its old definition from here to make it again."
        case .unclear:
            sentence = switch edit.way {
            case .alter, .nothing: "\(name)’s answer didn’t come, so the \(what) may or may not be changed. Read it again to see."
            case .rename: "\(name)’s answer didn’t come. The old \(what) is still there, and the new one may be too: look before making it again."
            case .replace: "\(name)’s answer didn’t come, but the server has a \(what) of that name: read it again to see whether it’s the old one or the new one."
            }
        case .partly:
            sentence = edit.way == .rename
                ? "The \(what) was made under its new name, but the old one \(MySQLStoredProgramEdit.isRefusal(underlying) ? "is" : "may be") still there."
                : "The \(what) was made again, but not everything after it went through."
        }
        return sentence + "\n" + reason
    }
}

extension MySQLStoredProgramEdit {
    /// Runs the edit on a connection of its own: the settings it was made under, MySQL’s check of the new definition (an
    /// error in it drops nothing), then each statement. What someone changed since it was read is left alone. When the new
    /// one isn’t made after the old one was dropped, the old one is put back, for its definer where the account may, else
    /// for the account, with the privileges granted on it. Cancelling the task stops it until the first statement has run
    /// (`CancellationError`); what’s begun by then is finished. Throws `MySQLStoredProgramEditError`, which says what the
    /// edit left.
    public func run(session: any RelationalSession) async throws {
        guard !statements.isEmpty else { return }
        if session.isReadOnly { throw DatabaseError.readOnly }
        do {
            if let original, try await !original.isCurrent(session: session) {
                throw MySQLCatalogError("The \(what) was changed after it was opened here. Copy what you wrote, and open it again to edit the one there now.")
            }
        } catch {
            throw failure(.untouched, error)
        }
        let connection = try await session.openConnection(to: database)
        do {
            try await run(on: connection, session: session)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    private func run(on connection: any RelationalConnection, session: any RelationalSession) async throws {
        do {
            for statement in setup { _ = try await connection.execute(statement) }
            if let check { _ = try await connection.execute(check) }
        } catch {
            throw failure(.untouched, error)
        }
        do {
            _ = try await connection.execute(statements[0])
        } catch {
            if Self.isRefusal(error) { throw failure(.untouched, error) }
            // The server may have run it: an old one that’s gone is put back.
            guard dropIndex == 0 else { throw failure(.unclear, error) }
            let outcome = await Task { await putBack(after: error, on: connection, session: session) }.value
            throw failure(outcome == .unclear ? .untouched : outcome, error)
        }
        // In a task of its own, which a stop doesn’t reach: the old one may be dropped now.
        try await Task { try await finish(on: connection, session: session) }.value
    }

    /// Runs the statements after the first.
    private func finish(on connection: any RelationalConnection, session: any RelationalSession) async throws {
        for (index, statement) in statements.enumerated().dropFirst() {
            do {
                _ = try await connection.execute(statement)
            } catch {
                guard index == createIndex else { throw failure(.partly, error, applied: Array(statements.prefix(index))) }
                let outcome = await putBack(after: error, on: connection, session: session)
                var applied: [String] = []
                if case .lost = outcome { applied = Array(statements.prefix(index)) }
                throw failure(outcome, error, applied: applied)
            }
        }
    }

    private func failure(_ outcome: MySQLStoredProgramEditError.Outcome, _ error: any Error, applied: [String] = []) -> any Error {
        if outcome == .untouched, error is CancellationError { return error }
        return MySQLStoredProgramEditError(outcome: outcome, reason: Self.message(error), applied: applied, underlying: error, edit: self)
    }

    /// Whether the server refused a statement, so it did nothing: after a stop, a time limit or a lost connection, it may
    /// have run it.
    static func isRefusal(_ error: any Error) -> Bool {
        (error as? any RelationalServerError)?.isTimeout == false
    }

    /// Makes the old one again: on the same connection when the server refused the new one, on another when its answer
    /// didn’t come.
    private func putBack(after error: any Error, on connection: any RelationalConnection, session: any RelationalSession) async
        -> MySQLStoredProgramEditError.Outcome {
        if Self.isRefusal(error) { return await putBack(on: connection) }
        do {
            let other = try await session.openConnection(to: database)
            do {
                for statement in setup { _ = try await other.execute(statement) }
            } catch {
                await other.close()
                throw error
            }
            let outcome = await putBack(on: other)
            await other.close()
            return outcome
        } catch {
            return .lost(Self.message(error))
        }
    }

    private func putBack(on connection: any RelationalConnection) async -> MySQLStoredProgramEditError.Outcome {
        var problem = ""
        for old in restore {
            var isThere = false
            do {
                _ = try await connection.execute(old.statement)
            } catch {
                // It exists already: the new one was made after all, or the old one never went.
                isThere = [1304, 1359].contains(MySQLCatalogErrors.number(error) ?? 0)
                if !isThere {
                    if problem.isEmpty { problem = Self.message(error) }
                    continue
                }
            }
            var refused: String?
            for grant in restoreGrants {
                do {
                    _ = try await connection.execute(grant)
                } catch {
                    refused = refused ?? Self.message(error)
                }
            }
            return isThere ? .unclear : .putBack(madeForYou: old.isForYou, withoutGrants: refused)
        }
        return .lost(problem)
    }

    private static func message(_ error: any Error) -> String {
        if error is CancellationError { return "It was stopped." }
        return (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

// MARK: The binary log’s rules

/// What a server asks of whoever makes stored functions and triggers while its binary log is on, and how the account
/// stands (errors 1418 and 1419): read before an edit that drops one first, since MySQL refuses to make it again only
/// once it’s gone.
public struct MySQLStoredProgramRules: Hashable, Sendable {
    /// The binary log is on and `log_bin_trust_function_creators` is off: making a function or trigger needs SUPER, and a
    /// function must be declared DETERMINISTIC, NO SQL or READS SQL DATA.
    public var restrictsCreators: Bool
    /// The account has SUPER (on its own or through its active roles).
    public var hasSuper: Bool
    /// The server is Amazon Aurora or Amazon RDS for MySQL, whose settings change in a parameter group.
    public var isAurora: Bool
    public var isAmazonRDS: Bool
    /// The server is MariaDB, whose advice names it.
    public var isMariaDB: Bool

    public init(restrictsCreators: Bool = false, hasSuper: Bool = true, isAurora: Bool = false, isAmazonRDS: Bool = false, isMariaDB: Bool = false) {
        self.restrictsCreators = restrictsCreators
        self.hasSuper = hasSuper
        self.isAurora = isAurora
        self.isAmazonRDS = isAmazonRDS
        self.isMariaDB = isMariaDB
    }

    /// Reads the server’s settings and, when they restrict anyone, the account’s grants.
    public static func read(session: any RelationalSession) async throws -> MySQLStoredProgramRules {
        let server = (session as? any MySQLSession)?.server
        let isAurora = server?.isAurora ?? false, isAmazonRDS = server?.isAmazonRDS ?? false, isMariaDB = isMariaDBServer(server)
        let row = try await session.query("SELECT @@log_bin AS log_bin, @@log_bin_trust_function_creators AS trusts_creators", in: "").mySQLCatalogRows.first
        guard let row, row.bool("log_bin"), !row.bool("trusts_creators") else { return MySQLStoredProgramRules(isAurora: isAurora, isAmazonRDS: isAmazonRDS, isMariaDB: isMariaDB) }
        let grants = try await session.query("SHOW GRANTS", in: "").rows.compactMap { $0.first ?? nil }
        let hasSuper = MySQLAccounts.parseGrants(grants).grants.contains { $0.level == .global && $0.privileges.contains("SUPER") }
        return MySQLStoredProgramRules(restrictsCreators: true, hasSuper: hasSuper, isAurora: isAurora, isAmazonRDS: isAmazonRDS, isMariaDB: isMariaDB)
    }

    /// Why the server won’t let the account make a function or trigger, with what to do; nil when it does (or when it’s
    /// a procedure).
    public func creatorRefusal(of kind: RelationalRoutine.Kind?) -> String? {
        guard restrictsCreators, !hasSuper, kind != .procedure else { return nil }
        return MySQLAdvice.binaryLogCreator("You do not have the SUPER privilege and binary logging is enabled", isAurora: isAurora, isAmazonRDS: isAmazonRDS,
                                           isMariaDB: isMariaDB)
    }

    /// Why the server won’t take a function that doesn’t say how it uses data, with what to do; nil when it does.
    public func characteristicsRefusal(of draft: MySQLRoutineDraft) -> String? {
        guard restrictsCreators, draft.kind != .procedure, !draft.isDeterministic, !["NO SQL", "READS SQL DATA"].contains(draft.dataAccess.uppercased()) else { return nil }
        return MySQLAdvice.unsafeFunction(isAurora: isAurora, isAmazonRDS: isAmazonRDS, isMariaDB: isMariaDB)
    }
}
