import Foundation
import PuggleDBKit

/// Parameter Info in MySQL consoles: the call the caret is in, the argument it's on in bold, and a sentence about what
/// the function does.
///
/// - A stored function or procedure shows its parameters from the catalog: the console's own (the console's database),
///   or asked of the server for another database's (`shop.order_total(`, or after a `USE`).
/// - A built-in function shows what the server's own help says (`HELP`), so it's always the server's version's: asked
///   once per function and connection (`MySQLFunctionHelpCache`), on the session's pooled connections, never the
///   console's own. PuggleDB keeps none of it.
/// - Without the server's help (its help tables are empty or missing, or it's slow to answer), the arguments PuggleDB's
///   own list of functions has, without the sentence. MariaDB's help describes its functions without the forms of a
///   call, so on MariaDB the server isn't asked.
nonisolated enum MySQLParameterInfo {
    /// A call's signature as the shared console shows it.
    static func shown(_ help: MySQLSignatureHelp) -> RelationalSignatureHelp {
        RelationalSignatureHelp(label: help.signature.text, parameterRanges: help.signature.parameters, activeParameter: help.activeParameter,
                                summary: help.signature.summary)
    }

    /// The signatures known for a call without asking the server: the catalog's routine, or PuggleDB's own list.
    static func known(_ call: MySQLCall, catalog: RelationalCompletionCatalog) -> [MySQLSignature] {
        if let routine = MySQLSignatures.routine(called: call, in: catalog) { return [MySQLSignature(routine)] }
        return call.isProcedure || call.isQualified ? [] : MySQLSignatures.builtIn(call.name)
    }

    /// Parameter Info without asking the server.
    static func help(in text: String, cursor: Int, catalog: RelationalCompletionCatalog, sqlMode: String) -> RelationalSignatureHelp? {
        guard let call = MySQLSignatures.call(in: text, cursor: cursor, sqlMode: sqlMode) else { return nil }
        return MySQLSignatures.help(for: call, in: known(call, catalog: catalog)).map(shown)
    }

    /// Parameter Info, asking the connection's server for what the console doesn't know.
    @MainActor
    static func help(in text: String, cursor: Int, catalog: RelationalCompletionCatalog, sqlMode: String, connection: RelationalOpenConnection) async
        -> RelationalSignatureHelp? {
        // Off the main thread: it reads the whole script.
        let call = await Task.detached(priority: .userInitiated) { MySQLSignatures.call(in: text, cursor: cursor, sqlMode: sqlMode) }.value
        guard let call else { return nil }
        let signatures = await MySQLFunctionHelpCache.of(connection).signatures(for: call, catalog: catalog, session: connection.session)
        return MySQLSignatures.help(for: call, in: signatures).map(shown)
    }
}

/// What a connection's server has said about its functions and stored routines, for Parameter Info: each function's help
/// is asked for once while the connection is open, and a routine's parameters again after a minute (they may have
/// changed). Once the server turns out to have no help, it isn't asked any more. One per connection, shared by its
/// consoles (`RelationalOpenConnection.areaState`); another session starts afresh.
final class MySQLFunctionHelpCache {
    /// How long Parameter Info waits for the server before it shows what it knows by itself; an answer that comes later
    /// is there the next time.
    var patience: Duration = .milliseconds(700)
    /// How long a stored routine's parameters (or that there's no such routine) are kept.
    var routineLifetime: Duration = .seconds(60)
    /// The server has no help (or wouldn't give it, or it's MariaDB's, which has no forms of a call): it isn't asked again.
    private(set) var isUnavailable = false
    /// Each function's signatures by its name in capitals; empty for one the server's help doesn't know.
    private(set) var functions: [String: [MySQLSignature]] = [:]

    private struct Routine {
        var signatures: [MySQLSignature]
        var readAt: ContinuousClock.Instant
    }

    private var routines: [String: Routine] = [:]
    private var reading: Set<String> = []
    private weak var session: (any RelationalSession)?

    /// The connection's cache.
    static func of(_ connection: RelationalOpenConnection) -> MySQLFunctionHelpCache {
        connection.areaState("mysql.console.functionHelp") { MySQLFunctionHelpCache() }
    }

    /// The signatures of what a call calls.
    func signatures(for call: MySQLCall, catalog: RelationalCompletionCatalog, session: (any RelationalSession)?) async -> [MySQLSignature] {
        let known = MySQLParameterInfo.known(call, catalog: catalog)
        guard let session else { return known }
        if self.session !== session { forget(for: session) }
        if MySQLSignatures.routine(called: call, in: catalog) != nil { return known }
        if call.isProcedure || call.isQualified { return await routine(call, database: call.database ?? catalog.database, session: session) }
        let helped = await function(call.name, session: session)
        if !helped.isEmpty { return helped }
        if !known.isEmpty { return known }
        // Neither a function of the server's nor one in the catalog as it was read: one made since, or another database's.
        return await routine(call, database: call.database ?? catalog.database, session: session)
    }

    private func forget(for session: any RelationalSession) {
        self.session = session
        isUnavailable = (session as? any MySQLSession)?.server.isMariaDB == true
        functions = [:]
        routines = [:]
        reading = []
    }

    // MARK: Functions

    /// What the server's help says about a function, as far as it has answered; empty without any.
    private func function(_ name: String, session: any RelationalSession) async -> [MySQLSignature] {
        let key = name.uppercased()
        if let known = functions[key] { return known }
        guard !isUnavailable else { return [] }
        let reads = "function " + key
        if reading.insert(reads).inserted {
            Task { [weak self] in
                await self?.read(name, key: key, session: session)
                self?.reading.remove(reads)
            }
        }
        await wait(for: reads)
        return functions[key] ?? []
    }

    private func read(_ name: String, key: String, session: any RelationalSession) async {
        do {
            let found = try await MySQLFunctionHelp.signatures(of: name, session: session)
            guard self.session === session else { return }
            functions[key] = found
            // A function every server has, and no help for it: perhaps there's no help at all.
            if found.isEmpty, MySQLSignatures.isBuiltIn(name) {
                let hasTopics = try await MySQLFunctionHelp.hasTopics(session: session)
                if self.session === session { isUnavailable = !hasTopics }
            }
        } catch {
            // The server wouldn't say (its help tables are missing). A lost connection is another matter: it's asked again.
            if self.session === session, error is RelationalStatementError { isUnavailable = true }
        }
    }

    // MARK: Routines

    /// A stored routine's parameters, from the server's catalog.
    private func routine(_ call: MySQLCall, database: String, session: any RelationalSession) async -> [MySQLSignature] {
        guard !database.isEmpty else { return [] }
        let key = [call.isProcedure ? "PROCEDURE" : "FUNCTION", database, call.name].joined(separator: "\u{1F}")
        if let known = routines[key], known.readAt.duration(to: .now) < routineLifetime { return known.signatures }
        let reads = "routine " + key
        if reading.insert(reads).inserted {
            Task { [weak self] in
                await self?.readRoutine(call, database: database, key: key, session: session)
                self?.reading.remove(reads)
            }
        }
        await wait(for: reads)
        return routines[key]?.signatures ?? []
    }

    private func readRoutine(_ call: MySQLCall, database: String, key: String, session: any RelationalSession) async {
        let reader = MySQLCatalogReader(server: (session as? any MySQLSession)?.server)
        let wanted = RelationalRoutine(database: database, schema: "", name: call.name, kind: call.isProcedure ? .procedure : .function)
        do {
            let info = try await reader.routineInfo(wanted, session: session)
            if self.session === session { routines[key] = Routine(signatures: [MySQLSignature(info.routine)], readAt: .now) }
        } catch is RelationalStatementError {
            // There's none (or the account may not see it).
            if self.session === session { routines[key] = Routine(signatures: [], readAt: .now) }
        } catch {
            return
        }
    }

    /// Waits until a read is done, at most as long as Parameter Info waits.
    private func wait(for reads: String) async {
        let start = ContinuousClock.now
        while reading.contains(reads), start.duration(to: .now) < patience {
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                // The caret moved on.
                return
            }
        }
    }
}
