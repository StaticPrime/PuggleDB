import Foundation
import PuggleDBKit

/// Where the errors of a statement the front sent the server point in the client's own text: PostgreSQL's `P` field, a
/// 1-based position counted in characters.
enum RedshiftStandInPositions: Sendable, Hashable {
    /// The server got the client's text as it was.
    case keep
    /// The server got other text, and nothing maps its positions back.
    case drop
    /// The server got other text, with stretches copied from the client's.
    case spans([Span])
    /// The position a refusal gave, whatever the server says; nil for none.
    case fixed(Int?)

    /// `length` characters at `sqlOffset` in the text the server got are the client's at `textOffset`: 0-based, in
    /// Unicode scalars, as PostgreSQL counts characters.
    struct Span: Sendable, Hashable {
        var sqlOffset: Int
        var textOffset: Int
        var length: Int
    }

    /// Where the errors of what the stand-in's SQL sends in place of the client's `text` point: through the stretches it
    /// kept of the client's characters, or as the server says when it's the client's text unchanged.
    init(_ forward: RedshiftStandInForward, text: String) {
        if !forward.spans.isEmpty {
            self = .spans(forward.spans.map { Span(sqlOffset: $0.sqlOffset, textOffset: $0.textOffset, length: $0.length) })
        } else {
            self = forward.sql == text ? .keep : .drop
        }
    }

    /// The position in the client's text for `position` in the server's; nil to send none.
    func map(_ position: Int?) -> Int? {
        switch self {
        case .keep:
            return position
        case .drop:
            return nil
        case .fixed(let fixed):
            return fixed
        case .spans(let spans):
            guard let position, position >= 1 else { return nil }
            let offset = position - 1
            guard let span = spans.first(where: { offset >= $0.sqlOffset && offset < $0.sqlOffset + $0.length }) else { return nil }
            return span.textOffset + (offset - span.sqlOffset) + 1
        }
    }

    /// `notice` pointing into the client's text, and without the W, p and q fields (which would name the stand-in's own
    /// routines) when `dropsContext`. A refusal's position goes on its error alone, never on the notices before it.
    func shape(_ notice: inout RedshiftStandInWireNotice, dropsContext: Bool, isError: Bool = true) {
        let position: Int?
        if case .fixed = self, !isError {
            position = nil
        } else {
            position = map(notice.value("P").flatMap { Int($0) })
        }
        notice.set("P", position.map(String.init))
        if dropsContext {
            notice.fields.removeAll { $0.code == UInt8(ascii: "W") || $0.code == UInt8(ascii: "p") || $0.code == UInt8(ascii: "q") }
        }
    }
}

/// How the relay shapes the replies to one statement the front sends the server, from what the stand-in's SQL said of
/// it (`RedshiftStandInStatement`).
struct RedshiftStandInStatementPlan: Sendable {
    /// The statement's record in the query log; nil for one the stand-in added, or one the log doesn't keep.
    var log: Int64?
    /// A statement the stand-in added (the COMMIT before TRUNCATE in a transaction block): the client gets none of its
    /// replies but an error.
    var isHidden = false
    /// The tag the client gets in place of the server's.
    var commandTag: String?
    /// Whether the result's one value is the tag the client gets (ANALYZE's "ANALYZE SKIP"): the client gets neither
    /// the RowDescription nor the DataRow.
    var tagFromResult = false
    /// Whether the client gets neither the statement's RowDescription nor its rows: a refused statement's, which the
    /// server describes before the refusal fails it.
    var hidesResult = false
    /// NoticeResponses the client gets before the statement's first reply.
    var notices: [RedshiftStandInWireMessage] = []
    /// Whether its errors and notices lose the W, p and q fields.
    var dropsErrorContext = false
    /// Whether the client gets none of its WARNING notices.
    var dropsWarnings = false
    /// Where its errors point in the client's text.
    var positions: RedshiftStandInPositions = .keep
    /// What the front does once the statement succeeded, before the client gets its CommandComplete.
    var onSuccess: (@Sendable () async -> Void)?

    /// Whether the client gets none of the statement's RowDescription and rows.
    var hidesRows: Bool { tagFromResult || hidesResult }

    /// Whether the client gets `notice`, a NoticeResponse the server sent for the statement: not a warning it drops. The
    /// severity is `V`'s, which doesn't depend on the server's language, or else `S`'s.
    func passes(_ notice: RedshiftStandInWireNotice) -> Bool {
        !(dropsWarnings && (notice.value("V") ?? notice.severity) == "WARNING")
    }
}

/// What a session's statements changed that the stand-in's SQL asks about the next ones: the settings the front keeps,
/// and the IDs `pg_last_query_id()` and its kin return.
struct RedshiftStandInSessionFacts: Sendable {
    /// `query_group`: the query log's label for statements that begin while it's set.
    var label: String?
    /// `enable_case_sensitive_identifier`.
    var caseSensitiveIdentifiers = false
    var lastQueryID: Int64 = -1
    var lastUserQueryID: Int64 = -1
    var lastCopyID: Int64 = -1
    var lastCopyCount: Int64 = 0
    var lastUnloadID: Int64 = -1
    var lastUnloadCount: Int64 = 0
    /// What the log's unfinished statements are, for when they end.
    var running: [Int64: Kind] = [:]

    struct Kind: Sendable, Hashable {
        var queryType: String?
        /// Runs only on Redshift's leader node: the last query IDs stay as they were.
        var isLeaderNodeOnly = false
    }

    /// Notes that the statement `id` ended.
    mutating func ended(_ id: Int64, outcome: RedshiftStandInRelay.QueryOutcome) {
        guard let kind = running.removeValue(forKey: id) else { return }
        if !kind.isLeaderNodeOnly {
            lastQueryID = id
            lastUserQueryID = id
        }
        guard outcome.status == .success else { return }
        switch kind.queryType {
        case "COPY"?:
            lastCopyID = id
            lastCopyCount = outcome.rows ?? 0
        case "UNLOAD"?:
            lastUnloadID = id
            lastUnloadCount = outcome.rows ?? 0
        default:
            break
        }
    }

    /// Whether a setting's text turns it on.
    static func isOn(_ value: String) -> Bool {
        ["on", "true", "1", "yes"].contains(value.lowercased())
    }
}

/// What a session does with each statement its client sends: asks the stand-in's SQL what to do with it
/// (`RedshiftStandInSQL`), logs it, and works out what goes to the server and how the relay shapes the replies. Each
/// logged statement is also a statement event with the rules that shaped it and what the front did: `forward`,
/// `answer`, `refuse`, `gap`, or `load` for a COPY or UNLOAD the stand-in's loader runs. The session's reader owns it.
struct RedshiftStandInStatements {
    /// What the session is, for the statements it runs.
    struct Context: Sendable {
        let fronts: RedshiftStandInFronts
        let processID: Int32
        /// The database user the session runs as.
        let user: String
        /// Its role's password on the server, for a connection of its own to another database.
        let password: String
        let database: String
        let deployment: RedshiftDeployment
        /// The cluster's identifier or the workgroup's name.
        let target: String
        let isSuperuser: Bool
        let shaper: RedshiftStandInShaper
        let facts: RedshiftStandInLocked<RedshiftStandInSessionFacts>
        /// The transaction status of the last ReadyForQuery.
        let transactionStatus: @Sendable () -> UInt8
        /// Runs SQL of the front's own as one simple Query on the session's server connection, in its transaction, after
        /// what the client sent before: `RedshiftStandInToServer.exchange`. Only while a step for the client's message is
        /// made, never from what runs at a forwarded statement's CommandComplete (`onSuccess`, `apply`).
        let exchange: @Sendable (_ sql: String) async throws -> [RedshiftStandInRows]
    }

    /// What goes to the server for a client's message, and what the relay waits for.
    struct Step: Sendable {
        var messages: [RedshiftStandInWireMessage] = []
        var places: [RedshiftStandInRelay.Place] = []

        static let none = Step()

        static func local(_ messages: [RedshiftStandInWireMessage]) -> Step {
            Step(places: [.local(messages, endsWithReadyForQuery: false)])
        }
    }

    /// A result the front has without the server: an answer, or what another database's connection returned.
    struct LocalResult: Sendable {
        /// RowDescription, or NoData.
        var description: RedshiftStandInWireMessage
        var rows: [RedshiftStandInWireMessage]
        var tag: String
        var notices: [RedshiftStandInWireMessage] = []
        var effects: [RedshiftStandInSQLEffect] = []
        var logText: String
        var queryType: String?
        var rules: [String] = []
        var action: String
    }

    /// A statement the server prepared, as the stand-in's SQL said of it.
    struct ServerStatement: Sendable {
        /// The client's statement; nil for text without one.
        var statement: RedshiftStandInStatement?
        /// The statements the stand-in adds before it, which the front runs before each Bind.
        var hidden: [RedshiftStandInStatement] = []
        var readsQueryLog = false
        var positions: RedshiftStandInPositions = .keep
    }

    /// A prepared statement or portal.
    enum Prepared: Sendable {
        case server(ServerStatement)
        case local(LocalResult)
    }

    let context: Context
    private var prepared: [String: Prepared] = [:]
    private var portals: [String: Prepared] = [:]
    /// After an error the front sent itself in the extended protocol, the client's messages are dropped until Sync, as
    /// the server would skip them.
    private(set) var isSkippingUntilSync = false

    /// The names of the statement and portal the front runs its own statements under in the extended protocol.
    static let ownName = "pg_standin_front"

    init(context: Context) {
        self.context = context
    }

    private var state: RedshiftStandInState { context.fronts.state }

    // MARK: Simple Query

    /// A Query message's text.
    mutating func query(_ text: String) async -> Step {
        switch context.fronts.rewrite(text, session(isExtendedQuery: false)) {
        case .forward(let forward):
            if let (statement, load) = Self.load(in: forward, database: context.database) {
                // The loader runs it on the session's connection; the server never gets the statement itself.
                guard let replies = await run(load, statement: statement, isExtendedQuery: false) else { return .none }
                return Step(places: [.local(replies, endsWithReadyForQuery: true)])
            }
            return await forwardQuery(forward, text: text)
        case .answer(let answer):
            let result = await answered(answer)
            return Step(places: [.local(result.notices + (result.description.kind == "T" ? [result.description] : []) + result.rows
                                            + [RedshiftStandInWire.commandComplete(result.tag)], endsWithReadyForQuery: true)])
        case .refuse(let refusal):
            let id = await refused(refusal)
            if context.transactionStatus() == UInt8(ascii: "T") {
                // In a transaction block the server fails the block, as Redshift's would.
                return Step(messages: [RedshiftStandInWire.query(refusal.backendSQL)], places: [.query([Self.refusalPlan(refusal, log: id)])])
            }
            await end(id, .init(status: .failed, error: refusal.message))
            return Step(places: [.local(notices(refusal.notices) + [RedshiftStandInWire.error(Self.notice(refusal))], endsWithReadyForQuery: true)])
        }
    }

    private func forwardQuery(_ forward: RedshiftStandInForward, text: String) async -> Step {
        let positions = RedshiftStandInPositions(forward, text: text)
        var plans: [RedshiftStandInStatementPlan] = []
        for statement in forward.statements {
            applyBeforeSending(statement.effects)
            await letGoBeforeDrop(statement)
            if statement.isHidden {
                plans.append(RedshiftStandInStatementPlan(isHidden: true, dropsErrorContext: statement.dropsErrorContext, positions: positions))
            } else {
                plans.append(await plan(for: statement, positions: positions))
            }
        }
        let database = forward.database ?? context.database
        if forward.readsQueryLog {
            await pushQueryLog(into: database)
        }
        if database != context.database {
            return Step(places: [.local(await run(forward.sql, in: database, plans: plans), endsWithReadyForQuery: true)])
        }
        return Step(messages: [RedshiftStandInWire.query(forward.sql)], places: [.query(plans)])
    }

    /// The plan for a statement the client sent, logged as it begins.
    private func plan(for statement: RedshiftStandInStatement, positions: RedshiftStandInPositions) async -> RedshiftStandInStatementPlan {
        if let refusal = statement.refusal {
            // Refused while the statements before it run: the server raises the refusal, and its notices, in its place.
            return Self.refusalPlan(refusal, log: await refused(refusal, logText: statement.logText, rules: statement.rules))
        }
        let id = await begin(statement.logText, queryType: statement.queryType, rules: statement.rules, action: "forward",
                             isLeaderNodeOnly: statement.isLeaderNodeOnly)
        return RedshiftStandInStatementPlan(log: id, commandTag: statement.commandTag, tagFromResult: statement.commandTagFromResult,
                                            notices: notices(statement.notices), dropsErrorContext: statement.dropsErrorContext,
                                            dropsWarnings: statement.dropsWarnings, positions: positions, onSuccess: onSuccess(statement.effects))
    }

    /// How the server's replies to a refusal's backend SQL reach the client: its INFO notices and its error, at the
    /// refusal's position and without naming the stand-in's routine; never the RowDescription the server sends first.
    static func refusalPlan(_ refusal: RedshiftStandInRefusal, log: Int64?) -> RedshiftStandInStatementPlan {
        RedshiftStandInStatementPlan(log: log, hidesResult: true, dropsErrorContext: true, positions: .fixed(refusal.position))
    }

    // MARK: The extended protocol

    /// Parse: the stand-in's SQL says what the statement is; the server prepares what it forwards.
    mutating func parse(_ message: RedshiftStandInWireMessage) async -> Step {
        guard !isSkippingUntilSync else { return .none }
        var reader = RedshiftStandInWireReader(message.body)
        guard let name = try? reader.string(), let text = try? reader.string() else {
            return Step(messages: [context.shaper.parse(message)], places: [.parse(.keep, dropsErrorContext: false)])
        }
        var types: [UInt32] = []
        if let count = try? reader.int16() {
            for _ in 0..<max(Int(count), 0) {
                guard let type = try? reader.uint32() else { break }
                types.append(type)
            }
        }
        prepared[name] = nil
        switch context.fronts.rewrite(text, session(isExtendedQuery: true)) {
        case .forward(let forward):
            if let (statement, load) = Self.load(in: forward, database: context.database) {
                // The loader runs it at Execute; the server never prepares it. Like Redshift's COPY and UNLOAD, it has no
                // columns.
                prepared[name] = .local(LocalResult(description: RedshiftStandInWire.noData, rows: [], tag: load.kind.rawValue, effects: statement.effects,
                                                    logText: statement.logText, queryType: statement.queryType, rules: statement.rules, action: "load"))
                return .local([RedshiftStandInWire.parseComplete])
            }
            let positions = RedshiftStandInPositions(forward, text: text)
            let statement = forward.statements.last { !$0.isHidden }
            let database = forward.database ?? context.database
            if database != context.database {
                // Another database's catalog: read once now, from a connection of the session's own to it. Its error fails
                // the Parse, and the client's messages are skipped until Sync.
                let read = await result(of: forward.sql, in: database, statement: statement, positions: positions)
                if let failure = read.failure {
                    isSkippingUntilSync = true
                    return .local(failure)
                }
                prepared[name] = .local(read.result)
                return .local([RedshiftStandInWire.parseComplete])
            }
            prepared[name] = .server(ServerStatement(statement: statement, hidden: forward.statements.filter(\.isHidden),
                                                     readsQueryLog: forward.readsQueryLog, positions: positions))
            let sent = forward.sql == text ? message : RedshiftStandInWire.parse(name: name, sql: forward.sql, parameterTypes: types)
            let dropsErrorContext = statement.map { $0.dropsErrorContext || $0.refusal != nil } ?? false
            return Step(messages: [context.shaper.parse(sent)], places: [.parse(positions, dropsErrorContext: dropsErrorContext)])
        case .answer(let answer):
            prepared[name] = .local(LocalResult(description: context.shaper.answerDescription(answer.columns), rows: context.shaper.answerRows(answer.rows),
                                                tag: answer.commandTag, notices: notices(answer.notices), effects: answer.effects, logText: answer.logText,
                                                queryType: answer.queryType, rules: answer.rules, action: "answer"))
            return .local([RedshiftStandInWire.parseComplete])
        case .refuse(let refusal):
            let id = await refused(refusal)
            if context.transactionStatus() == UInt8(ascii: "T") {
                // The server fails the block, as Redshift's would, and skips what follows until Sync.
                return ownRun(refusal.backendSQL, plan: Self.refusalPlan(refusal, log: id))
            }
            await end(id, .init(status: .failed, error: refusal.message))
            isSkippingUntilSync = true
            return .local(notices(refusal.notices) + [RedshiftStandInWire.error(Self.notice(refusal))])
        }
    }

    /// Bind: a portal of a statement the server prepared goes to the server, after the statements the stand-in adds
    /// before it, with the relay's own Describe of the portal; one of a statement the front answers is the front's.
    mutating func bind(_ message: RedshiftStandInWireMessage) -> Step {
        guard !isSkippingUntilSync else { return .none }
        var reader = RedshiftStandInWireReader(message.body)
        let portal = (try? reader.string()) ?? ""
        let name = (try? reader.string()) ?? ""
        let statement = prepared[name]
        portals[portal] = statement
        if case .local? = statement {
            return .local([RedshiftStandInWire.bindComplete])
        }
        var step = Step()
        if case .server(let server)? = statement {
            for hidden in server.hidden {
                let run = ownRun(hidden.sql, plan: RedshiftStandInStatementPlan(isHidden: true, dropsErrorContext: hidden.dropsErrorContext))
                step.messages += run.messages
                step.places += run.places
            }
        }
        // Describing the portal (an answer the client never sees) tells the relay its columns for Execute.
        step.messages += [message, RedshiftStandInWire.describe("P", name: portal)]
        step.places += [.bind, .describePortal(portal: portal, isHidden: true, hidesColumns: false)]
        return step
    }

    /// Describe of a statement or a portal.
    func describe(_ message: RedshiftStandInWireMessage) -> Step {
        guard !isSkippingUntilSync else { return .none }
        let isPortal = message.body.first == UInt8(ascii: "P")
        var reader = RedshiftStandInWireReader(Array(message.body.dropFirst()))
        let name = (try? reader.string()) ?? ""
        switch isPortal ? portals[name] : prepared[name] {
        case .local(let result)?:
            return .local(isPortal ? [result.description] : [RedshiftStandInWire.parameterDescription([]), result.description])
        case .server(let server)?:
            let hides = Self.hidesRows(server.statement)
            return Step(messages: [message], places: [isPortal ? .describePortal(portal: name, isHidden: false, hidesColumns: hides) : .describeStatement(hidesColumns: hides)])
        case nil:
            return Step(messages: [message], places: [isPortal ? .describePortal(portal: name, isHidden: false, hidesColumns: false) : .describeStatement(hidesColumns: false)])
        }
    }

    /// Execute: the statement is logged as it begins. A COPY or UNLOAD runs in the loader then; when it fails, the
    /// client's messages are dropped until Sync, as the server would skip them.
    mutating func execute(_ message: RedshiftStandInWireMessage) async -> Step {
        guard !isSkippingUntilSync else { return .none }
        var reader = RedshiftStandInWireReader(message.body)
        let portal = (try? reader.string()) ?? ""
        switch portals[portal] {
        case .local(let result)?:
            if let load = Self.load(in: result.effects) {
                guard let replies = await run(load, logText: result.logText, queryType: result.queryType, rules: result.rules, isExtendedQuery: true) else {
                    return .none
                }
                if replies.contains(where: { $0.kind == "E" }) { isSkippingUntilSync = true }
                return .local(replies)
            }
            applyBeforeSending(result.effects)
            let id = await begin(result.logText, queryType: result.queryType, rules: result.rules, action: result.action)
            await apply(result.effects)
            await end(id, .init(status: .success, rows: Int64(result.rows.count)))
            return .local(result.notices + result.rows + [RedshiftStandInWire.commandComplete(result.tag)])
        case .server(let server)?:
            guard let statement = server.statement else {
                return Step(messages: [message], places: [.execute(portal: portal, plan: RedshiftStandInStatementPlan())])
            }
            applyBeforeSending(statement.effects)
            await letGoBeforeDrop(statement)
            let plan = await plan(for: statement, positions: server.positions)
            if server.readsQueryLog {
                await pushQueryLog(into: context.database)
            }
            return Step(messages: [message], places: [.execute(portal: portal, plan: plan)])
        case nil:
            return Step(messages: [message], places: [.execute(portal: portal, plan: RedshiftStandInStatementPlan())])
        }
    }

    /// Close of a statement or a portal.
    mutating func close(_ message: RedshiftStandInWireMessage) -> Step {
        guard !isSkippingUntilSync else { return .none }
        let isPortal = message.body.first == UInt8(ascii: "P")
        var reader = RedshiftStandInWireReader(Array(message.body.dropFirst()))
        let name = (try? reader.string()) ?? ""
        let closed = isPortal ? portals.removeValue(forKey: name) : prepared.removeValue(forKey: name)
        if case .local? = closed {
            return .local([RedshiftStandInWire.closeComplete])
        }
        return Step(messages: [message], places: [.close(isPortal: isPortal, name: name)])
    }

    /// Sync: the end of what an error skips.
    mutating func sync(_ message: RedshiftStandInWireMessage) -> Step {
        isSkippingUntilSync = false
        return Step(messages: [message], places: [.sync])
    }

    /// Runs `sql` on the server in the extended protocol under the front's own names, its replies dropped but an error,
    /// which the client gets as the reply to its own message. The Closes go first: closing what doesn't exist is no
    /// error, and what an earlier run left is gone before the Parse.
    private func ownRun(_ sql: String, plan: RedshiftStandInStatementPlan) -> Step {
        let name = Self.ownName
        return Step(messages: [RedshiftStandInWire.close("S", name: name), RedshiftStandInWire.close("P", name: name),
                               RedshiftStandInWire.parse(name: name, sql: sql, parameterTypes: []), RedshiftStandInWire.bind(portal: name, statement: name),
                               RedshiftStandInWire.execute(portal: name)],
                    places: [.hidden, .hidden, .hidden, .hidden, .hiddenExecute(plan)])
    }

    // MARK: Answers, refusals and other databases

    /// An answer the front makes itself, logged as it's made.
    private func answered(_ answer: RedshiftStandInAnswer) async -> LocalResult {
        applyBeforeSending(answer.effects)
        let id = await begin(answer.logText, queryType: answer.queryType, rules: answer.rules, action: "answer")
        await apply(answer.effects)
        await end(id, .init(status: .success, rows: Int64(answer.rows.count)))
        return LocalResult(description: context.shaper.answerDescription(answer.columns), rows: context.shaper.answerRows(answer.rows),
                           tag: answer.commandTag, notices: notices(answer.notices), logText: answer.logText, queryType: answer.queryType,
                           rules: answer.rules, action: "answer")
    }

    /// Logs a refused text, or one refused statement of a text (`logText` and `rules` its own), as it begins, and a gap's
    /// event.
    private func refused(_ refusal: RedshiftStandInRefusal, logText: String? = nil, rules: [String] = []) async -> Int64? {
        if refusal.isGap {
            await state.record(.gap(session: context.processID, message: refusal.message))
        }
        return await begin(logText ?? refusal.logText, queryType: nil, rules: rules.contains(refusal.rule) ? rules : rules + [refusal.rule],
                           action: refusal.isGap ? "gap" : "refuse")
    }

    // MARK: COPY and UNLOAD

    /// The COPY or UNLOAD a text holds alone, for the session's own database: one statement, not refused, with the `.load`
    /// effect, which the loader runs in place of sending it. Nil for any other text: the server gets what it says.
    static func load(in forward: RedshiftStandInForward, database: String) -> (statement: RedshiftStandInStatement, load: RedshiftStandInLoadStatement)? {
        guard (forward.database ?? database) == database, forward.statements.count == 1, let statement = forward.statements.first, !statement.isHidden,
              statement.refusal == nil, let load = load(in: statement.effects) else { return nil }
        return (statement, load)
    }

    /// The COPY or UNLOAD among a statement's effects.
    static func load(in effects: [RedshiftStandInSQLEffect]) -> RedshiftStandInLoadStatement? {
        for case .load(let load) in effects { return load }
        return nil
    }

    /// Runs the COPY or UNLOAD of a statement the client sent, logged with the statement's text and rules.
    private func run(_ load: RedshiftStandInLoadStatement, statement: RedshiftStandInStatement, isExtendedQuery: Bool) async -> [RedshiftStandInWireMessage]? {
        await run(load, logText: statement.logText, queryType: statement.queryType, rules: statement.rules, isExtendedQuery: isExtendedQuery)
    }

    /// Runs a COPY or UNLOAD in the stand-in's loader (`RedshiftStandInLoader`), logged as it begins: on the session's own
    /// server connection, after what the client sent before and in its transaction (`Context.exchange`), so a ROLLBACK
    /// undoes a COPY's rows. Returns what the client gets: the loader's INFO notices and its tag, or its error, which
    /// fails the transaction block it's in. `pg_last_copy_id()` (or `pg_last_unload_id()`) then names the statement, with
    /// a count of 0 when it failed, but not when a failed block refused it. Nil when the server skipped it after an
    /// earlier error in the extended protocol: the client gets nothing for it, as for any statement the server skips.
    private func run(_ load: RedshiftStandInLoadStatement, logText: String, queryType: String?, rules: [String],
                     isExtendedQuery: Bool) async -> [RedshiftStandInWireMessage]? {
        let id = await begin(logText, queryType: queryType, rules: rules, action: "load")
        let queryID = id ?? -1
        do {
            let result = try await state.loader.run(load, session: session(isExtendedQuery: isExtendedQuery), target: context.target, queryID: queryID,
                                                    backend: context.fronts.backend, connection: context.exchange,
                                                    transactionStatus: context.transactionStatus)
            await end(id, .init(status: .success, rows: result.rowCount))
            return notices(result.notices) + [RedshiftStandInWire.commandComplete(result.commandTag)]
        } catch let skipped as RedshiftStandInRelay.SkippedUntilSync {
            await end(id, .init(status: .failed, error: skipped.error))
            return nil
        } catch var refusal as RedshiftStandInRefusal {
            if refusal.code == "57014" {
                // Cancelled while the server ran the loader's SQL: Redshift's sentence for it, or the one CANCEL left.
                let cancelled = RedshiftStandInWireNotice(severity: "ERROR", code: refusal.code, message: refusal.message)
                if let sentence = RedshiftStandInRelay.cancelSentence(cancelled, queryID: id,
                                                                      message: context.fronts.takeCancelMessage(for: context.processID)) {
                    refusal.message = sentence
                    refusal.detail = nil
                    refusal.hint = nil
                }
            }
            if refusal.isGap {
                await state.record(.gap(session: context.processID, message: refusal.message))
            }
            await end(id, .init(status: .failed, error: refusal.message))
            if refusal.code != "25P02", let id {
                // Redshift moves the last COPY's (or UNLOAD's) ID even when it fails, with nothing loaded.
                context.facts.withLock { facts in
                    switch load.kind {
                    case .copy: (facts.lastCopyID, facts.lastCopyCount) = (id, 0)
                    case .unload: (facts.lastUnloadID, facts.lastUnloadCount) = (id, 0)
                    }
                }
            }
            return notices(refusal.notices) + [RedshiftStandInWire.error(Self.notice(refusal))]
        } catch {
            // The session's server connection ended under the loader.
            let message = "\(error)"
            await end(id, .init(status: .failed, error: message))
            return [RedshiftStandInWire.error(RedshiftStandInWireNotice(severity: "ERROR", code: "08006", message: message))]
        }
    }

    /// The ErrorResponse's fields for a refusal.
    static func notice(_ refusal: RedshiftStandInRefusal) -> RedshiftStandInWireNotice {
        RedshiftStandInWireNotice(severity: "ERROR", code: refusal.code, message: refusal.message, detail: refusal.detail, hint: refusal.hint,
                                  position: refusal.position)
    }

    /// Runs a simple Query's text on a connection of the session's own to another database, as its user, and returns
    /// the replies the client gets, shaped as the session's own; the statements' records end with them.
    private func run(_ sql: String, in database: String, plans: [RedshiftStandInStatementPlan]) async -> [RedshiftStandInWireMessage] {
        let replies: [RedshiftStandInWireMessage]
        do {
            replies = try await context.fronts.backend.exchange(sql, database: database, user: context.user, password: context.password)
        } catch let refusal as RedshiftStandInBackendRefusal {
            replies = [RedshiftStandInWire.error(refusal.notice)]
        } catch {
            replies = [RedshiftStandInWire.error(RedshiftStandInWireNotice(severity: "ERROR", code: "08006", message: "\(error)"))]
        }
        var output: [RedshiftStandInWireMessage] = []
        var index = 0
        var rows: Int64 = 0
        var strips: [Bool] = []
        var tag: String?
        var noticesSent = false
        var failure: String?
        for reply in replies {
            let plan = index < plans.count ? plans[index] : nil
            let isHidden = plan?.isHidden ?? false
            let hidesRows = isHidden || plan?.hidesRows == true
            switch reply.kind {
            case "T", "D", "C", "E":
                // The statement's own notices, before its first reply.
                if !noticesSent, !isHidden { output += plan?.notices ?? [] }
                noticesSent = true
            default:
                break
            }
            switch reply.kind {
            case "T":
                let columns = (try? await context.shaper.rowDescription(reply.body)) ?? RedshiftStandInShaper.Columns(message: reply, stripsHexPrefix: [])
                strips = columns.stripsHexPrefix
                if !hidesRows { output.append(columns.message) }
            case "D":
                rows += 1
                if plan?.tagFromResult == true {
                    if tag == nil, let values = try? RedshiftStandInWire.dataRow(body: reply.body), let first = values.first, let first {
                        tag = String(decoding: first, as: UTF8.self)
                    }
                } else if !hidesRows {
                    output.append(context.shaper.dataRow(reply, columns: strips))
                }
            case "C":
                if !isHidden {
                    if plan?.tagFromResult == true {
                        output.append(RedshiftStandInWire.commandComplete(tag ?? RedshiftStandInWire.string(body: reply.body)))
                    } else {
                        output.append(plan?.commandTag.map(RedshiftStandInWire.commandComplete) ?? context.shaper.commandComplete(reply).message)
                    }
                }
                if let id = plan?.log {
                    await plan?.onSuccess?()
                    await end(id, .init(status: .success, rows: RedshiftStandInRelay.rowCount(reply) ?? rows))
                }
                index += 1
                rows = 0
                strips = []
                tag = nil
                noticesSent = false
            case "E":
                guard var notice = try? RedshiftStandInWireNotice(body: reply.body) else { continue }
                notice.fields.removeAll { !RedshiftStandInShaper.keptNoticeFields.contains($0.code) }
                // What ends the connection there (a database that isn't there refuses its sign-in) fails only the statement:
                // the session goes on.
                if notice.severity == "FATAL" || notice.severity == "PANIC" { notice.set("S", "ERROR") }
                if let plan {
                    plan.positions.shape(&notice, dropsContext: plan.dropsErrorContext)
                }
                output.append(RedshiftStandInWire.error(notice))
                failure = notice.message
                await end(plan?.log, .init(status: .failed, error: notice.message))
                index += 1
            case "N":
                guard !isHidden, var notice = try? RedshiftStandInWireNotice(body: reply.body), plan?.passes(notice) ?? true else { continue }
                notice.fields.removeAll { !RedshiftStandInShaper.keptNoticeFields.contains($0.code) }
                if let plan {
                    plan.positions.shape(&notice, dropsContext: plan.dropsErrorContext, isError: false)
                }
                output.append(RedshiftStandInWireMessage(reply.type, notice.body))
            case "Z", "S":
                break
            default:
                if !isHidden { output.append(reply) }
            }
        }
        for plan in plans.dropFirst(index) {
            await end(plan.log, failure.map { .init(status: .failed, error: $0) } ?? .init(status: .success))
        }
        return output
    }

    /// What a statement read from another database returns, for Describe and Execute; when it failed, the replies the
    /// client gets for its Parse instead: the notices and the error. A refused statement is logged as it's read, the rest
    /// as they're executed.
    private func result(of sql: String, in database: String, statement: RedshiftStandInStatement?,
                        positions: RedshiftStandInPositions) async -> (result: LocalResult, failure: [RedshiftStandInWireMessage]?) {
        var plan = RedshiftStandInStatementPlan(commandTag: statement?.commandTag, tagFromResult: statement?.commandTagFromResult ?? false,
                                                dropsErrorContext: statement?.dropsErrorContext ?? false, dropsWarnings: statement?.dropsWarnings ?? false,
                                                positions: positions)
        if let statement, statement.refusal != nil {
            plan = await self.plan(for: statement, positions: positions)
        }
        let replies = await run(sql, in: database, plans: [plan])
        var result = LocalResult(description: RedshiftStandInWire.noData, rows: [], tag: "SELECT", notices: notices(statement?.notices ?? []),
                                 effects: statement?.effects ?? [], logText: statement?.logText ?? sql, queryType: statement?.queryType,
                                 rules: statement?.rules ?? [], action: "forward")
        if replies.contains(where: { $0.kind == "E" }) {
            return (result, replies.filter { $0.kind == "N" || $0.kind == "E" })
        }
        for reply in replies {
            switch reply.kind {
            case "T": result.description = reply
            case "D": result.rows.append(reply)
            case "C": result.tag = RedshiftStandInWire.string(body: reply.body)
            default: break
            }
        }
        return (result, nil)
    }

    // MARK: Logging and effects

    /// The session as the stand-in's SQL asks about it.
    func session(isExtendedQuery: Bool) -> RedshiftStandInSQLSession {
        let facts = context.facts.value
        var session = RedshiftStandInSQLSession(user: context.user, database: context.database, isSuperuser: context.isSuperuser,
                                                deployment: context.deployment, processID: context.processID)
        session.transactionStatus = context.transactionStatus()
        session.isExtendedQuery = isExtendedQuery
        session.caseSensitiveIdentifiers = facts.caseSensitiveIdentifiers
        session.lastQueryID = facts.lastQueryID
        session.lastUserQueryID = facts.lastUserQueryID
        session.lastCopyID = facts.lastCopyID
        session.lastCopyCount = facts.lastCopyCount
        session.lastUnloadID = facts.lastUnloadID
        session.lastUnloadCount = facts.lastUnloadCount
        return session
    }

    /// Starts the query log's record of a statement the session runs, records it as a statement event with the same
    /// text, and returns its query ID; nil for text without a statement.
    private func begin(_ text: String, queryType: String?, rules: [String], action: String, isLeaderNodeOnly: Bool = false) async -> Int64? {
        guard text.contains(where: { !$0.isWhitespace && $0 != ";" }) else { return nil }
        let logged = String(RedshiftStandInSession.masked(text).prefix(RedshiftStandInState.queryTextLimit))
        let label = context.facts.value.label
        let id = await state.beginQuery(session: context.processID, user: context.user, database: context.database, text: logged,
                                        deployment: context.deployment, label: label, queryType: queryType)
        context.facts.withLock { $0.running[id] = .init(queryType: queryType, isLeaderNodeOnly: isLeaderNodeOnly) }
        await state.record(.statement(session: context.processID, user: context.user, database: context.database, query: id, text: logged,
                                      rules: rules, action: action))
        return id
    }

    /// Finishes a statement's record in the query log.
    private func end(_ id: Int64?, _ outcome: RedshiftStandInRelay.QueryOutcome) async {
        guard let id else { return }
        await Self.end(id, outcome, state: state, facts: context.facts)
    }

    /// Finishes a statement's record in the query log, and notes it in the session's facts.
    static func end(_ id: Int64, _ outcome: RedshiftStandInRelay.QueryOutcome, state: RedshiftStandInState,
                    facts: RedshiftStandInLocked<RedshiftStandInSessionFacts>) async {
        await state.endQuery(id, status: outcome.status, rows: outcome.rows, error: outcome.error)
        facts.withLock { $0.ended(id, outcome: outcome) }
    }

    /// Before a DROP DATABASE goes to the server: the front's own connections to that database let go of it, as they
    /// wouldn't keep Redshift from dropping it.
    private func letGoBeforeDrop(_ statement: RedshiftStandInStatement) async {
        guard !statement.isHidden, statement.refusal == nil, let database = Self.droppedDatabase(statement.sql) else { return }
        await context.fronts.backend.letGo(of: database)
    }

    /// The database a statement drops, named as the server reads the name: as written in double quotes, else in lower case.
    static func droppedDatabase(_ sql: String) -> String? {
        let drop = #/^\s*DROP\s+DATABASE\s+(?:IF\s+EXISTS\s+)?("(?:[^"]|"")+"|[^\s;"(]+)/#.ignoresCase()
        guard let match = sql.firstMatch(of: drop) else { return nil }
        let name = String(match.1)
        guard name.hasPrefix("\"") else { return name.lowercased() }
        return String(name.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
    }

    /// Brings the query log's copy in `database` up to date, so a statement reading it sees what ran before it.
    private func pushQueryLog(into database: String) async {
        if let failure = await context.fronts.pushQueryLog(into: database) {
            await state.record(.gap(session: context.processID, message: "The query log couldn’t be copied into \(database): \(failure)"))
        }
    }

    private func notices(_ notices: [RedshiftStandInNotice]) -> [RedshiftStandInWireMessage] {
        notices.map { RedshiftStandInWire.notice(RedshiftStandInWireNotice(severity: $0.severity, code: $0.code, message: $0.message)) }
    }

    /// Whether a Describe of the statement answers NoData in place of the server's RowDescription: its result is its tag
    /// (ANALYZE's), or it's refused, and the client never sees the columns of what the server runs.
    static func hidesRows(_ statement: RedshiftStandInStatement?) -> Bool {
        statement.map { $0.commandTagFromResult || $0.refusal != nil } ?? false
    }

    /// The effects that must come before the statement runs: a CANCEL's message is left before the cancelled session can
    /// fail.
    private func applyBeforeSending(_ effects: [RedshiftStandInSQLEffect]) {
        for case .cancelMessage(let processID, let message) in effects {
            context.fronts.setCancelMessage(message, for: processID)
        }
    }

    /// The rest of a statement's effects, for once it succeeded; nil when it has none.
    private func onSuccess(_ effects: [RedshiftStandInSQLEffect]) -> (@Sendable () async -> Void)? {
        let later = effects.filter { if case .cancelMessage = $0 { false } else { true } }
        guard !later.isEmpty else { return nil }
        let context = context
        return { await Self.apply(later, context: context) }
    }

    private func apply(_ effects: [RedshiftStandInSQLEffect]) async {
        await Self.apply(effects, context: context)
    }

    /// Applies what a statement changed to the front's own state, and runs the stand-in's SQL for it as the server's
    /// superuser; a failure there is a gap, and the statement still ends as it did.
    static func apply(_ effects: [RedshiftStandInSQLEffect], context: Context) async {
        let state = context.fronts.state
        for effect in effects {
            switch effect {
            case .userCreated(let name, let verifier, let backendPassword):
                let password = backendPassword.isEmpty ? state.backendPassword(for: name) : backendPassword
                await state.putUser(RedshiftStandInUser(name: name, verifier: verifier, backendPassword: password))
            case .passwordChanged(let user, let verifier):
                await state.setPassword(verifier, ofUser: user)
            case .userRenamed(let old, let new):
                await state.renameUser(from: old, to: new)
            case .userDropped(let name):
                await state.dropUser(named: name)
            case .setting(let name, let value):
                context.facts.withLock { facts in
                    switch name.lowercased() {
                    case "query_group": facts.label = value
                    case "enable_case_sensitive_identifier": facts.caseSensitiveIdentifiers = value.map(RedshiftStandInSessionFacts.isOn) ?? false
                    default: break
                    }
                }
            case .cancelMessage:
                // Left as the statement was sent.
                break
            case .superuserSQL(let sql):
                // Committed on its own: the client's ROLLBACK doesn't undo it.
                if let failure = await context.fronts.backend.runAsSuperuser(sql, database: context.database) {
                    await state.record(.gap(session: context.processID, message: "The stand-in’s own SQL after the statement failed on the server: \(failure)"))
                }
            case .load:
                // Run by the loader in place of the statement (`run(_:logText:queryType:rules:isExtendedQuery:)`): nothing is
                // left to do once it ends.
                break
            }
        }
    }
}

extension RedshiftStandInShaper {
    /// The RowDescription of an answer the front makes itself (NoData without columns): computed columns, with Redshift's
    /// OIDs as they are.
    func answerDescription(_ columns: [RedshiftStandInAnswer.Column]) -> RedshiftStandInWireMessage {
        guard !columns.isEmpty else { return RedshiftStandInWire.noData }
        let fields = columns.map { column in
            RedshiftStandInFieldDescription(name: column.name, tableOID: 0, columnNumber: 0, typeOID: column.typeOID, typeSize: Self.typeSize(of: column.typeOID),
                                            typeModifier: column.typeModifier, format: 0,
                                            flags: level >= 1 ? RedshiftStandInFieldDescription.Flag.searchable : 0)
        }
        return RedshiftStandInWire.rowDescription(fields, level: level)
    }

    /// An answer's rows as DataRows, in text.
    func answerRows(_ rows: [[String?]]) -> [RedshiftStandInWireMessage] {
        rows.map { row in RedshiftStandInWire.dataRow(row.map { $0.map { Array($0.utf8) } }) }
    }

    /// The size RowDescription gives a type: its fixed width, or -1.
    static func typeSize(of oid: UInt32) -> Int16 {
        switch oid {
        case 16, 18: 1
        case 21: 2
        case 23, 26, 700, 1082: 4
        case 20, 701, 1083, 1114, 1184: 8
        case 19: 64
        default: -1
        }
    }
}
