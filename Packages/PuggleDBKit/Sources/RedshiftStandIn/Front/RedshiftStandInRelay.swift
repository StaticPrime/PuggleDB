import Foundation
import os

/// Messages for one client, written in the order they're put by one writer task. Whoever puts them can wait while too
/// much is still unwritten, so a slow client slows the server's replies down instead of filling memory.
final class RedshiftStandInOutbox: Sendable {
    private struct State: Sendable {
        var pending: [UInt8] = []
        /// Bytes put and not written yet, pending or being sent.
        var unwritten = 0
        var writer: CheckedContinuation<[UInt8]?, Never>?
        var waitingForSpace: [CheckedContinuation<Void, Never>] = []
        var isClosed = false
        var isBroken = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// How many unwritten bytes make `waitForSpace` wait.
    static let limit = 1 << 20

    init() {}

    /// Puts messages after those put before. Does nothing once the outbox is closed or the client is gone.
    func put(_ messages: [RedshiftStandInWireMessage]) {
        guard !messages.isEmpty else { return }
        let bytes = messages.flatMap(\.bytes)
        let writer = state.withLock { state -> CheckedContinuation<[UInt8]?, Never>? in
            guard !state.isClosed, !state.isBroken else { return nil }
            state.unwritten += bytes.count
            // The writer waits only when nothing is pending, so it can have these bytes at once.
            if let writer = state.writer {
                state.writer = nil
                return writer
            }
            state.pending += bytes
            return nil
        }
        writer?.resume(returning: bytes)
    }

    /// Waits while more than `limit` bytes are unwritten.
    func waitForSpace() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let hasSpace = state.withLock { state -> Bool in
                guard state.unwritten > Self.limit, !state.isBroken, !state.isClosed else { return true }
                state.waitingForSpace.append(continuation)
                return false
            }
            if hasSpace { continuation.resume() }
        }
    }

    /// Ends the outbox: what was put is still written, nothing more is taken.
    func close() {
        let writer = state.withLock { state -> CheckedContinuation<[UInt8]?, Never>? in
            state.isClosed = true
            defer { state.writer = nil }
            return state.writer
        }
        writer?.resume(returning: nil)
    }

    /// Whether writing to the client failed.
    var isBroken: Bool { state.withLock { $0.isBroken } }

    /// Writes to `stream` until the outbox is closed and empty, or a write fails.
    func run(writingTo stream: RedshiftStandInStream) async {
        while let bytes = await next() {
            do {
                try await stream.send(bytes: bytes)
            } catch {
                let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.isBroken = true
                    state.pending = []
                    defer { state.waitingForSpace = [] }
                    return state.waitingForSpace
                }
                waiting.forEach { $0.resume() }
                return
            }
            let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.unwritten -= bytes.count
                guard state.unwritten <= Self.limit else { return [] }
                defer { state.waitingForSpace = [] }
                return state.waitingForSpace
            }
            waiting.forEach { $0.resume() }
        }
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            defer { state.waitingForSpace = [] }
            return state.waitingForSpace
        }
        waiting.forEach { $0.resume() }
    }

    /// The bytes to write next, waiting for some; nil once the outbox is closed and empty. `run` takes them; only a test
    /// reading the outbox itself calls this.
    func next() async -> [UInt8]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[UInt8]?, Never>) in
            let ready = state.withLock { state -> [UInt8]?? in
                if !state.pending.isEmpty {
                    defer { state.pending = [] }
                    return .some(state.pending)
                }
                if state.isClosed { return .some(nil) }
                state.writer = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Carries a signed-in session's messages between its client and the PostgreSQL server. The client's messages go to the
/// server as they come (the session's reader does that); the server's replies come back reshaped as Redshift's
/// (`RedshiftStandInShaper`).
///
/// The relay keeps a line of what the server's replies answer, one place per message the client sent that gets a reply.
/// That's how it knows which RowDescription a DataRow belongs to in the extended protocol (it asks the server to describe
/// each portal as it's bound, and hides the answer), drops what the server skips after an error until Sync, and puts the
/// replies the front makes itself (to a FunctionCall) in their place in line.
final class RedshiftStandInRelay: Sendable {
    /// What one place in line waits for.
    enum Place: Sendable {
        /// A simple Query: everything up to ReadyForQuery, with a plan for each statement the server runs, in order.
        case query([RedshiftStandInStatementPlan])
        /// Parse: ParseComplete. Its errors point into the client's text as `positions` says.
        case parse(RedshiftStandInPositions, dropsErrorContext: Bool)
        /// Bind: BindComplete.
        case bind
        /// Describe of a portal: RowDescription or NoData. A hidden one is the relay's own, after each Bind. With
        /// `hidesColumns`, the client gets NoData (a statement whose result is its tag, or a refused one).
        case describePortal(portal: String, isHidden: Bool, hidesColumns: Bool)
        /// Describe of a statement: ParameterDescription, then RowDescription or NoData.
        case describeStatement(hidesColumns: Bool)
        /// Execute: DataRows (or COPY's messages), then CommandComplete, EmptyQueryResponse or PortalSuspended.
        case execute(portal: String, plan: RedshiftStandInStatementPlan)
        /// Close: CloseComplete.
        case close(isPortal: Bool, name: String)
        /// Sync: ReadyForQuery.
        case sync
        /// Messages the front sends itself, then ReadyForQuery with the transaction status of the moment when asked.
        case local([RedshiftStandInWireMessage], endsWithReadyForQuery: Bool)
        /// The reply to a message the front added in the extended protocol (ParseComplete, BindComplete, CloseComplete):
        /// the client never sees it, but an error is the client's.
        case hidden
        /// Execute of a statement the front runs itself in the extended protocol: the client gets only an error, shaped as
        /// `plan` says, as the reply to its own message, after the notices of one that isn't hidden (a refusal's).
        case hiddenExecute(RedshiftStandInStatementPlan)
        /// A simple Query the front runs for itself (`RedshiftStandInToServer.exchange`): everything up to ReadyForQuery
        /// goes to `exchange` and none of it to the client, but the transaction status.
        case exchange(RedshiftStandInExchange)
    }

    /// An exchange the server skipped: it came after an error in the extended protocol and before the Sync, so the server
    /// never ran it, nor the client's statement it was for.
    struct SkippedUntilSync: Error, CustomStringConvertible, Sendable {
        /// The error the skip began with, which the relay logs the statements it skips with.
        let error: String?

        var description: String { error.map { "skipped after an earlier error: \($0)" } ?? "skipped after an earlier error" }
    }

    private struct State: Sendable {
        var places: [Place] = []
        var head = 0
        /// After an error in the extended protocol the server skips every message until Sync, and so does the line.
        var isSkippingUntilSync = false
        /// The error the statements skipped meanwhile are logged with.
        var skippedFor: String?
        /// For each portal described, whether each column's text values lose a leading `\x`.
        var portals: [String: [Bool]] = [:]
        /// The same for the simple Query's result in progress.
        var current: [Bool] = []
        var transactionStatus = UInt8(ascii: "I")
        /// Since when nothing has waited for the server: the session is idle, waiting for its client.
        var quietSince: ContinuousClock.Instant? = ContinuousClock.now
        /// The rows the statement at the head of the line returned or changed so far, and how it failed.
        var rows: Int64?
        var failure: (status: RedshiftStandInQueryRecord.Status, message: String)?
        /// Which of a simple Query's statements the server's replies are for now.
        var statement = 0
        /// Whether the client got the current statement's notices.
        var noticesSent = false
        /// The first value of a statement whose result is its tag.
        var tag: String?

        var waiting: Place? { head < places.count ? places[head] : nil }

        /// The plan of the statement the server's replies are for now.
        var plan: RedshiftStandInStatementPlan? {
            switch waiting {
            case .query(let plans)?: statement < plans.count ? plans[statement] : nil
            case .execute(_, let plan)?, .hiddenExecute(let plan)?: plan
            default: nil
            }
        }

        mutating func advance() {
            head += 1
            nextStatement()
            statement = 0
            if head > 64, head * 2 > places.count {
                places.removeFirst(head)
                head = 0
            }
            if head == places.count { quietSince = ContinuousClock.now }
        }

        /// Goes on to the next of a simple Query's statements.
        mutating func nextStatement() {
            statement += 1
            rows = nil
            failure = nil
            noticesSent = false
            tag = nil
        }
    }

    /// How a statement in the query log ended.
    struct QueryOutcome: Sendable, Hashable {
        var status: RedshiftStandInQueryRecord.Status
        /// The rows it returned or changed, when it says.
        var rows: Int64?
        /// The error the client was sent.
        var error: String?
    }

    /// What the relay asks of the rest of the front.
    struct Hooks: Sendable {
        /// Finishes a statement's record in the query log, before the client hears how it ended.
        var endQuery: @Sendable (_ id: Int64, _ outcome: QueryOutcome) async -> Void = { _, _ in }
        /// The sentence a CANCEL left for the statement the session loses, taken once; nil for Redshift's own.
        var cancelMessage: @Sendable () async -> String? = { nil }
    }

    let shaper: RedshiftStandInShaper
    let outbox: RedshiftStandInOutbox
    private let hooks: Hooks
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// What the front tells the server when it asks for COPY data, which Redshift never takes from a client.
    static let copyRefusal = "COPY from a client isn’t supported: Redshift loads data with COPY from Amazon S3."

    /// PostgreSQL's sentences for a statement it cancelled (SQLSTATE 57014), which Redshift words with the query's ID.
    static let cancelledByRequest = "canceling statement due to user request"
    static let cancelledByTimeout = "canceling statement due to statement timeout"

    init(shaper: RedshiftStandInShaper, outbox: RedshiftStandInOutbox, hooks: Hooks = Hooks()) {
        self.shaper = shaper
        self.outbox = outbox
        self.hooks = hooks
    }

    /// The transaction status of the last ReadyForQuery.
    var transactionStatus: UInt8 { state.withLock { $0.transactionStatus } }

    /// How long nothing has waited for the server, in seconds: how long the session has been idle. Nil while something
    /// does.
    var quietSeconds: Double? {
        guard let since = state.withLock({ $0.quietSince }) else { return nil }
        let elapsed = (ContinuousClock.now - since).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    /// Redshift's sentence for a statement PostgreSQL cancelled: "Query (1042) cancelled on user's request" for a cancel
    /// request, CANCEL or PG_CANCEL_BACKEND (or the message CANCEL gave), and the documentation's "Query (1042) canceled
    /// on user's request" for a statement timeout. Nil for any other error.
    static func cancelSentence(_ notice: RedshiftStandInWireNotice, queryID: Int64?, message: String?) -> String? {
        guard notice.value("C") == "57014", let queryID else { return nil }
        switch notice.value("M") {
        case cancelledByRequest?: return message ?? "Query (\(queryID)) cancelled on user's request"
        case cancelledByTimeout?: return "Query (\(queryID)) canceled on user's request"
        default: return nil
        }
    }

    /// The count a CommandComplete's tag ends with ("INSERT 0 3" → 3); nil for a tag without one.
    static func rowCount(_ message: RedshiftStandInWireMessage) -> Int64? {
        let tag = RedshiftStandInWire.string(body: message.body)
        guard let last = tag.split(separator: " ").last, tag.contains(" ") else { return nil }
        return Int64(last)
    }

    /// Adds what the client's messages wait for, in order, before they go to the server; sends the front's own replies
    /// that are next in line. Statements after an error the server skips until Sync are logged as failing with it.
    func expect(_ places: [Place]) async {
        guard !places.isEmpty else { return }
        let (output, skipped, unrun) = state.withLock { state -> ([RedshiftStandInWireMessage], [(Int64, QueryOutcome)], [(RedshiftStandInExchange, String?)]) in
            var skipped: [(Int64, QueryOutcome)] = []
            var unrun: [(RedshiftStandInExchange, String?)] = []
            for place in places {
                if state.isSkippingUntilSync {
                    guard case .sync = place else {
                        if let log = Self.executedLog(place) { skipped.append((log, QueryOutcome(status: .failed, error: state.skippedFor))) }
                        if case .exchange(let exchange) = place { unrun.append((exchange, state.skippedFor)) }
                        continue
                    }
                    state.isSkippingUntilSync = false
                }
                state.places.append(place)
            }
            let output = Self.takeLocal(&state)
            if state.head < state.places.count { state.quietSince = nil }
            return (output, skipped, unrun)
        }
        for (exchange, error) in unrun {
            exchange.settle(.skipped(error))
        }
        for (id, outcome) in skipped {
            await hooks.endQuery(id, outcome)
        }
        outbox.put(output)
    }

    /// The query log's record of what an Execute runs.
    private static func executedLog(_ place: Place) -> Int64? {
        switch place {
        case .execute(_, let plan), .hiddenExecute(let plan): plan.log
        default: nil
        }
    }

    /// Handles one message from the server and puts what the client gets in the outbox. Returns messages for the server
    /// (refusing COPY data it asks for). What a statement changes happens before the client gets its CommandComplete.
    func handle(_ message: RedshiftStandInWireMessage) async -> [RedshiftStandInWireMessage] {
        var columns: RedshiftStandInShaper.Columns?
        if message.kind == "T" {
            // Columns the client never sees need no names from the catalogs.
            let isHidden: Bool = state.withLock { state in
                switch state.waiting {
                case .describePortal(_, true, _)?, .hiddenExecute?, .exchange?: return true
                default: return state.plan.map { $0.isHidden || $0.hidesRows } ?? false
                }
            }
            columns = isHidden ? shaper.columnsWithoutMetadata(message.body) : ((try? await shaper.rowDescription(message.body))
                ?? RedshiftStandInShaper.Columns(message: message, stripsHexPrefix: []))
        }
        if message.kind == "C", let onSuccess = state.withLock({ $0.plan?.onSuccess }) {
            await onSuccess()
        }
        // A statement cancelled on request may have a sentence a CANCEL left for it.
        var left: String?
        if message.kind == "E", let notice = try? RedshiftStandInWireNotice(body: message.body), notice.value("C") == "57014",
           notice.value("M") == Self.cancelledByRequest, !isExchanging {
            left = await hooks.cancelMessage()
        }
        let shaper = shaper
        let shaped = columns
        let cancelMessage = left
        let (toClient, toServer, ended, settled) = state.withLock { state in
            Self.process(message, columns: shaped, cancelMessage: cancelMessage, state: &state, shaper: shaper)
        }
        for (exchange, outcome) in settled {
            exchange.settle(outcome)
        }
        for (id, outcome) in ended {
            await hooks.endQuery(id, outcome)
        }
        outbox.put(toClient)
        return toServer
    }

    /// Ends the records of the statements still waiting when the session ends: they never finished.
    func finish() async {
        serverEnded()
        let open = state.withLock { state -> [Int64] in
            defer {
                state.places = []
                state.head = 0
                state.statement = 0
            }
            var open: [Int64] = []
            for (offset, place) in state.places[state.head...].enumerated() {
                switch place {
                case .query(let plans): open += plans.dropFirst(offset == 0 ? state.statement : 0).compactMap(\.log)
                case .execute(_, let plan), .hiddenExecute(let plan): open += plan.log.map { [$0] } ?? []
                default: break
                }
            }
            return open
        }
        for id in open {
            await hooks.endQuery(id, QueryOutcome(status: .failed, error: Self.sessionEndedSentence))
        }
    }

    /// The error a statement that was still running when its session ended is logged with.
    static let sessionEndedSentence = "The session ended before the statement finished."

    /// Whether the server's replies are for an exchange now.
    private var isExchanging: Bool {
        state.withLock { state in
            if case .exchange? = state.waiting { return true }
            return false
        }
    }

    /// Ends the exchanges waiting in line once the server's replies stopped coming: they never get theirs.
    func serverEnded() {
        let waiting = state.withLock { state in
            state.places[state.head...].compactMap { place -> RedshiftStandInExchange? in
                if case .exchange(let exchange) = place { return exchange }
                return nil
            }
        }
        for exchange in waiting {
            exchange.settle(.closed)
        }
    }

    private static func process(_ message: RedshiftStandInWireMessage, columns: RedshiftStandInShaper.Columns?, cancelMessage: String?, state: inout State,
                                shaper: RedshiftStandInShaper)
        -> (toClient: [RedshiftStandInWireMessage], toServer: [RedshiftStandInWireMessage], ended: [(Int64, QueryOutcome)],
            settled: [(RedshiftStandInExchange, RedshiftStandInExchange.Outcome)]) {
        var toClient: [RedshiftStandInWireMessage] = []
        var toServer: [RedshiftStandInWireMessage] = []
        var ended: [(Int64, QueryOutcome)] = []
        var settled: [(RedshiftStandInExchange, RedshiftStandInExchange.Outcome)] = []
        switch message.kind {
        case "S":
            return (shaper.parameterStatus(message).map { [$0] } ?? [], [], [], [])
        case "N":
            // A notice during a statement the stand-in added, or the front's own exchange, is dropped, and so is a warning
            // the statement's plan drops; one during a statement run through the stand-in's own routines loses what would
            // name them.
            switch state.waiting {
            case .hidden?, .exchange?: return ([], [], [], [])
            default: break
            }
            guard let plan = state.plan else { return ([RedshiftStandInShaper.notice(message)], [], [], []) }
            guard !plan.isHidden, var notice = try? RedshiftStandInWireNotice(body: message.body), plan.passes(notice) else { return ([], [], [], []) }
            notice.fields.removeAll { !RedshiftStandInShaper.keptNoticeFields.contains($0.code) }
            plan.positions.shape(&notice, dropsContext: plan.dropsErrorContext, isError: false)
            return ([RedshiftStandInWireMessage(message.type, notice.body)], [], [], [])
        case "A":
            // NotificationResponse: Redshift has no LISTEN.
            return ([], [], [], [])
        default:
            break
        }
        guard let place = state.waiting else {
            // Nothing waits: a FATAL error before the server ends the session.
            return ([message.kind == "E" ? RedshiftStandInShaper.notice(message) : message], [], [], [])
        }
        let refuseCopy = RedshiftStandInWireMessage("f", Array(Self.copyRefusal.utf8) + [0])
        /// The error as the client gets it: Redshift's sentence for a cancelled statement, PostgreSQL 8.0's fields, a
        /// position in the client's text; notes how the statement at the head of the line failed.
        func error(queryID: Int64?, plan: RedshiftStandInStatementPlan?) -> RedshiftStandInWireMessage {
            guard var notice = try? RedshiftStandInWireNotice(body: message.body) else { return message }
            if let sentence = cancelSentence(notice, queryID: queryID, message: cancelMessage) { notice.set("M", sentence) }
            notice.fields.removeAll { !RedshiftStandInShaper.keptNoticeFields.contains($0.code) }
            if let plan { plan.positions.shape(&notice, dropsContext: plan.dropsErrorContext) }
            state.failure = (notice.value("C") == "57014" ? .canceled : .failed, notice.value("M") ?? "")
            return RedshiftStandInWireMessage(message.type, notice.body)
        }
        /// An error in the extended protocol: the server skips every message until Sync, and so does the line. The
        /// statements it skips are logged as failing with the same error.
        func failed(_ error: RedshiftStandInWireMessage) {
            toClient.append(error)
            let sentence = state.failure?.message
            state.advance()
            while let next = state.waiting {
                if case .sync = next { break }
                if let log = executedLog(next) { ended.append((log, QueryOutcome(status: .failed, error: sentence))) }
                if case .exchange(let exchange) = next { settled.append((exchange, .skipped(sentence))) }
                state.advance()
            }
            if state.waiting == nil {
                state.isSkippingUntilSync = true
                state.skippedFor = sentence
            }
        }
        func outcome() -> QueryOutcome {
            QueryOutcome(status: state.failure?.status ?? .success, rows: state.rows, error: state.failure?.message)
        }
        /// The statement's own notices, before its first reply.
        func lead(_ plan: RedshiftStandInStatementPlan?) {
            guard let plan, !state.noticesSent else { return }
            state.noticesSent = true
            if !plan.isHidden { toClient += plan.notices }
        }
        /// The CommandComplete the client gets for the statement's; nil for a statement the stand-in added.
        func complete(_ plan: RedshiftStandInStatementPlan?) -> RedshiftStandInWireMessage? {
            let (shaped, keepsColumns) = shaper.commandComplete(message)
            if !keepsColumns { shaper.forgetColumns() }
            guard let plan else { return shaped }
            if plan.isHidden { return nil }
            if plan.tagFromResult { return RedshiftStandInWire.commandComplete(state.tag ?? RedshiftStandInWire.string(body: message.body)) }
            return plan.commandTag.map(RedshiftStandInWire.commandComplete) ?? shaped
        }
        /// The first value of a statement whose result is its tag.
        func keepTag() {
            guard state.tag == nil, let values = try? RedshiftStandInWire.dataRow(body: message.body), let first = values.first, let first else { return }
            state.tag = String(decoding: first, as: UTF8.self)
        }
        switch place {
        case .query(let plans):
            let plan = state.statement < plans.count ? plans[state.statement] : nil
            switch message.kind {
            case "T":
                lead(plan)
                state.current = columns?.stripsHexPrefix ?? []
                if plan?.isHidden != true, plan?.hidesRows != true { toClient.append(columns?.message ?? message) }
            case "D":
                lead(plan)
                if plan?.tagFromResult == true {
                    keepTag()
                } else if plan?.isHidden != true, plan?.hidesRows != true {
                    toClient.append(shaper.dataRow(message, columns: state.current))
                }
            case "C":
                lead(plan)
                if let complete = complete(plan) { toClient.append(complete) }
                state.current = []
                state.rows = rowCount(message) ?? state.rows
                if let log = plan?.log { ended.append((log, outcome())) }
                state.nextStatement()
            case "E":
                lead(plan)
                toClient.append(error(queryID: plan?.log, plan: plan))
                if let log = plan?.log { ended.append((log, outcome())) }
                // The server runs none of the text's statements after it.
                let sentence = state.failure?.message
                for later in plans.dropFirst(state.statement + 1) {
                    if let log = later.log { ended.append((log, QueryOutcome(status: .failed, error: sentence))) }
                }
                state.statement = plans.count
            case "G":
                lead(plan)
                toServer.append(refuseCopy)
            case "Z":
                // Statements the server didn't answer for (it ran fewer than the plan has) end as the text did.
                for later in plans.dropFirst(state.statement) {
                    if let log = later.log { ended.append((log, QueryOutcome(status: .success))) }
                }
                state.transactionStatus = message.body.first ?? UInt8(ascii: "I")
                toClient.append(message)
                state.advance()
            default:
                if plan?.isHidden != true { toClient.append(message) }
            }
        case .parse(let positions, let dropsErrorContext):
            if message.kind == "E" {
                failed(error(queryID: nil, plan: RedshiftStandInStatementPlan(dropsErrorContext: dropsErrorContext, positions: positions)))
            } else {
                toClient.append(message)
                state.advance()
            }
        case .bind:
            if message.kind == "E" {
                failed(error(queryID: nil, plan: nil))
            } else {
                toClient.append(message)
                state.advance()
            }
        case .describePortal(let portal, let isHidden, let hidesColumns):
            switch message.kind {
            case "T":
                state.portals[portal] = columns?.stripsHexPrefix ?? []
                if !isHidden { toClient.append(hidesColumns ? RedshiftStandInWire.noData : (columns?.message ?? message)) }
                state.advance()
            case "n":
                state.portals[portal] = []
                if !isHidden { toClient.append(message) }
                state.advance()
            case "E":
                failed(error(queryID: nil, plan: nil))
            default:
                toClient.append(message)
            }
        case .describeStatement(let hidesColumns):
            switch message.kind {
            case "t":
                toClient.append(shaper.parameterDescription(message))
            case "T":
                toClient.append(hidesColumns ? RedshiftStandInWire.noData : (columns?.message ?? message))
                state.advance()
            case "n":
                toClient.append(message)
                state.advance()
            case "E":
                failed(error(queryID: nil, plan: nil))
            default:
                toClient.append(message)
            }
        case .execute(let portal, let plan):
            switch message.kind {
            case "D":
                lead(plan)
                state.rows = (state.rows ?? 0) + 1
                if plan.tagFromResult {
                    keepTag()
                } else if !plan.hidesRows {
                    toClient.append(shaper.dataRow(message, columns: state.portals[portal] ?? []))
                }
            case "C":
                lead(plan)
                if let complete = complete(plan) { toClient.append(complete) }
                state.rows = rowCount(message) ?? state.rows
                if let log = plan.log { ended.append((log, outcome())) }
                state.advance()
            case "I", "s":
                lead(plan)
                toClient.append(message)
                if let log = plan.log { ended.append((log, outcome())) }
                state.advance()
            case "E":
                lead(plan)
                let shaped = error(queryID: plan.log, plan: plan)
                if let log = plan.log { ended.append((log, outcome())) }
                failed(shaped)
            case "G":
                lead(plan)
                toServer.append(refuseCopy)
            default:
                toClient.append(message)
            }
        case .close(let isPortal, let name):
            if message.kind == "E" {
                failed(error(queryID: nil, plan: nil))
            } else {
                if isPortal { state.portals[name] = nil }
                toClient.append(message)
                state.advance()
            }
        case .sync:
            if message.kind == "Z" {
                state.transactionStatus = message.body.first ?? UInt8(ascii: "I")
                state.advance()
            }
            toClient.append(message.kind == "E" ? RedshiftStandInShaper.notice(message) : message)
        case .hidden:
            if message.kind == "E" {
                failed(error(queryID: nil, plan: nil))
            } else {
                state.advance()
            }
        case .hiddenExecute(let plan):
            switch message.kind {
            case "E":
                let shaped = error(queryID: plan.log, plan: plan)
                if let log = plan.log { ended.append((log, outcome())) }
                failed(shaped)
            case "C", "I", "s":
                if let log = plan.log { ended.append((log, outcome())) }
                state.advance()
            case "G":
                toServer.append(refuseCopy)
            default:
                // Its rows, which the client never sees.
                break
            }
        case .local:
            // The front's own replies never wait at the head of the line; pass the message on as it is.
            toClient.append(message)
        case .exchange(let exchange):
            switch message.kind {
            case "T":
                exchange.describe((try? RedshiftStandInWire.rowDescription(body: message.body).map(\.name)) ?? [])
            case "D":
                exchange.row((try? RedshiftStandInWire.dataRow(body: message.body).map { $0.map { String(decoding: $0, as: UTF8.self) } }) ?? [])
            case "C":
                exchange.complete(RedshiftStandInWire.string(body: message.body))
            case "I":
                exchange.complete(nil)
            case "E":
                if let notice = try? RedshiftStandInWireNotice(body: message.body) { exchange.fail(notice) }
            case "G":
                toServer.append(refuseCopy)
            case "Z":
                state.transactionStatus = message.body.first ?? UInt8(ascii: "I")
                settled.append((exchange, exchange.outcome))
                state.advance()
            default:
                // COPY's data out, which the front's own SQL never asks for.
                break
            }
        }
        return (toClient + takeLocal(&state), toServer, ended, settled)
    }

    /// The front's own replies at the head of the line, taken off it.
    private static func takeLocal(_ state: inout State) -> [RedshiftStandInWireMessage] {
        var output: [RedshiftStandInWireMessage] = []
        while case .local(let messages, let endsWithReadyForQuery)? = state.waiting {
            output += messages
            if endsWithReadyForQuery { output.append(RedshiftStandInWire.readyForQuery(state.transactionStatus)) }
            state.advance()
        }
        return output
    }
}

/// A simple Query the front runs on a session's server connection for itself (`RedshiftStandInToServer.exchange`): what
/// the server returns for it, which the client never sees, and whoever waits for it.
final class RedshiftStandInExchange: Sendable {
    /// How an exchange ended.
    enum Outcome: Sendable {
        /// A result for each statement that returned rows or a tag.
        case rows([RedshiftStandInRows])
        /// The server's error, as it sent it.
        case refused(RedshiftStandInWireNotice)
        /// The server skipped the Query after an earlier error in the extended protocol, which began the skip.
        case skipped(String?)
        /// The server's replies stopped coming.
        case closed
    }

    private struct State: Sendable {
        var results: [RedshiftStandInRows] = []
        var current: RedshiftStandInRows?
        var failure: RedshiftStandInWireNotice?
        var outcome: Outcome?
        var waiter: CheckedContinuation<[RedshiftStandInRows], any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// A RowDescription: a statement's rows begin.
    func describe(_ columns: [String]) {
        state.withLock { $0.current = RedshiftStandInRows(columns: columns) }
    }

    /// A DataRow, as text.
    func row(_ values: [String?]) {
        state.withLock { state in
            var current = state.current ?? RedshiftStandInRows()
            current.rows.append(values)
            state.current = current
        }
    }

    /// A CommandComplete with its tag; nil for EmptyQueryResponse, which has no result.
    func complete(_ tag: String?) {
        state.withLock { state in
            defer { state.current = nil }
            guard let tag else { return }
            var current = state.current ?? RedshiftStandInRows()
            current.tag = tag
            state.results.append(current)
        }
    }

    /// An ErrorResponse: the server runs none of the Query's statements after it.
    func fail(_ notice: RedshiftStandInWireNotice) {
        state.withLock { state in
            if state.failure == nil { state.failure = notice }
        }
    }

    /// How the exchange ends at ReadyForQuery.
    var outcome: Outcome {
        state.withLock { state in state.failure.map(Outcome.refused) ?? .rows(state.results) }
    }

    /// Whether the exchange has its outcome.
    var hasEnded: Bool { state.withLock { $0.outcome != nil } }

    /// Ends the exchange; only its first outcome counts.
    func settle(_ outcome: Outcome) {
        let waiter = state.withLock { state -> CheckedContinuation<[RedshiftStandInRows], any Error>? in
            guard state.outcome == nil else { return nil }
            state.outcome = outcome
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter.map { Self.resume($0, with: outcome) }
    }

    /// What the server returned, once it's ready again: `RedshiftStandInBackendRefusal` with its error,
    /// `RedshiftStandInRelay.SkippedUntilSync` when it never ran the Query, `RedshiftStandInClosed` when its replies stopped.
    func value() async throws -> [RedshiftStandInRows] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[RedshiftStandInRows], any Error>) in
            let outcome = state.withLock { state -> Outcome? in
                if let outcome = state.outcome { return outcome }
                state.waiter = continuation
                return nil
            }
            outcome.map { Self.resume(continuation, with: $0) }
        }
    }

    private static func resume(_ continuation: CheckedContinuation<[RedshiftStandInRows], any Error>, with outcome: Outcome) {
        switch outcome {
        case .rows(let rows): continuation.resume(returning: rows)
        case .refused(let notice): continuation.resume(throwing: RedshiftStandInBackendRefusal(notice: notice))
        case .skipped(let error): continuation.resume(throwing: RedshiftStandInRelay.SkippedUntilSync(error: error))
        case .closed: continuation.resume(throwing: RedshiftStandInClosed())
        }
    }
}

/// A session's way to its server connection, for the client's messages and the front's own Queries in one order: the
/// client's reader collects what each message sends and sends it in batches, and an exchange sends what's collected
/// before its own Query.
final class RedshiftStandInToServer: Sendable {
    private let relay: RedshiftStandInRelay
    private let stream: RedshiftStandInStream
    private let pending = OSAllocatedUnfairLock(initialState: (messages: [RedshiftStandInWireMessage](), places: [RedshiftStandInRelay.Place]()))

    init(relay: RedshiftStandInRelay, stream: RedshiftStandInStream) {
        self.relay = relay
        self.stream = stream
    }

    /// Collects messages for the server, and the places in line they wait for, after those collected before.
    func add(_ messages: [RedshiftStandInWireMessage], places: [RedshiftStandInRelay.Place]) {
        pending.withLock { pending in
            pending.messages += messages
            pending.places += places
        }
    }

    /// How many messages are collected.
    var count: Int { pending.withLock { $0.messages.count } }

    /// Sends what's collected; its places go in line first.
    func flush() async throws {
        let (messages, places) = take()
        await relay.expect(places)
        if !messages.isEmpty {
            try await stream.send(messages)
        }
    }

    private func take() -> (messages: [RedshiftStandInWireMessage], places: [RedshiftStandInRelay.Place]) {
        pending.withLock { pending in
            defer { pending = ([], []) }
            return pending
        }
    }

    /// Runs `sql` as one simple Query on the session's server connection, in its transaction, after what's collected:
    /// the client sees none of its replies, but its ReadyForQuery's transaction status. Returns a result for each statement
    /// that returned rows or a tag; throws `RedshiftStandInBackendRefusal` with the server's error once the server is
    /// ready again, `RedshiftStandInRelay.SkippedUntilSync` when the server skipped it after an earlier error in the
    /// extended protocol, `RedshiftStandInClosed` once the server's replies stop, and the connection's error when sending
    /// fails. Only while the front handles a client's message: the task that reads the server's replies (where a
    /// forwarded statement's effects run) must never wait for it.
    func exchange(_ sql: String) async throws -> [RedshiftStandInRows] {
        let exchange = RedshiftStandInExchange()
        let (messages, places) = take()
        await relay.expect(places + [.exchange(exchange)])
        // The server would skip it after an earlier error in the extended protocol, so it isn't sent: the exchange has
        // ended already.
        let sent = messages + (exchange.hasEnded ? [] : [RedshiftStandInWire.query(sql)])
        if !sent.isEmpty {
            try await stream.send(sent)
        }
        return try await exchange.value()
    }
}
