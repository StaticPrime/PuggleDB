import Foundation

/// Runs the rule table over one client text. The text is split into its statements with the stand-in's tokenizer, and
/// each statement gets a plan from `RedshiftStandInRules`: sent as written or rewritten, refused when it runs (after the
/// statements before it), or the whole text refused before anything runs. The forwarded statements go to the backend as
/// one text, so a text of several statements keeps PostgreSQL's implicit transaction, which is how Redshift treats a
/// multi-statement request too.
struct RedshiftStandInRewriter {
    let text: String
    let session: RedshiftStandInSQLSession

    init(text: String, session: RedshiftStandInSQLSession) {
        self.text = text
        self.session = session
    }

    /// The system views whose rows come from the query log the front keeps.
    static let queryLogViews: Set<String> = [
        "sys_query_history", "sys_query_text", "sys_child_query_text", "sys_session_history", "sys_transaction_history",
        "sys_unload_history", "stl_query", "stl_querytext", "stl_ddltext", "stl_utilitytext", "stl_wlm_query",
        "svl_statementtext", "svl_qlog", "svl_terminate", "stv_recents", "stv_inflight", "stv_wlm_query_state",
        "stv_wlm_service_class_state",
    ]

    func run() -> RedshiftStandInRewrite {
        let tokens = RedshiftStandInTokens(text)
        let statements = tokens.statementRanges().compactMap { RedshiftStandInStatementTokens(tokens, range: $0) }
        guard !statements.isEmpty else {
            return .forward(RedshiftStandInForward(sql: text, statements: []))
        }
        var context = RedshiftStandInRewriteContext(session: session, statementCount: statements.count)
        var plans: [RedshiftStandInPlan] = []
        for statement in statements {
            let plan = RedshiftStandInRules.plan(statement, context: &context)
            if case .refuseText(let refusal) = plan.action {
                return .refuse(refusal)
            }
            plans.append(plan)
        }
        return .forward(Self.assemble(tokens, statements: statements, plans: plans, inlinesHidden: !session.isExtendedQuery))
    }

    /// The backend text and its statements: the client's text with each statement's plan applied, the bytes between
    /// statements (semicolons, spaces, comments) kept, and a span for every stretch copied unchanged. The statements the
    /// stand-in adds go into the text when `inlinesHidden`; a Parse message's text never holds them, since the front
    /// runs those itself before each Bind.
    static func assemble(_ tokens: RedshiftStandInTokens, statements: [RedshiftStandInStatementTokens], plans: [RedshiftStandInPlan],
                         inlinesHidden: Bool = true) -> RedshiftStandInForward {
        var output = RedshiftStandInRewriteOutput(bytes: tokens.bytes)
        var entries: [RedshiftStandInStatement] = []
        var readsQueryLog = false
        for (statement, plan) in zip(statements, plans) {
            let range = statement.byteRange
            output.copy(upTo: range.lowerBound)
            for hidden in plan.hiddenBefore {
                var entry = RedshiftStandInStatement(sql: hidden, logText: hidden)
                entry.isHidden = true
                // The client never wrote it: an error of the stand-in's own SQL has no context to show.
                entry.dropsErrorContext = true
                entry.queryType = "UTILITY"
                entry.isLeaderNodeOnly = true
                entries.append(entry)
                if inlinesHidden { output.insert(hidden + "; ") }
            }
            let start = output.byteCount
            switch plan.action {
            case .forward:
                // An edit that covers others (a restructured call, rendered with its arguments' edits) comes first, and
                // the ones inside it are skipped.
                let edits = plan.edits.sorted {
                    $0.range.lowerBound != $1.range.lowerBound ? $0.range.lowerBound < $1.range.lowerBound : $0.range.upperBound > $1.range.upperBound
                }
                for edit in edits where edit.range.lowerBound >= output.clientOffset {
                    output.copy(upTo: edit.range.lowerBound)
                    output.insert(edit.text)
                    output.skip(to: edit.range.upperBound)
                }
                output.copy(upTo: range.upperBound)
            case .replace(let sql):
                output.insert(sql)
                output.skip(to: range.upperBound)
            case .refuse(let refusal):
                output.insert(refusal.backendSQL)
                output.skip(to: range.upperBound)
            case .refuseText:
                output.skip(to: range.upperBound)
            }
            var entry = RedshiftStandInStatement(sql: output.text(from: start), logText: plan.logText ?? statement.text)
            entry.commandTag = plan.commandTag
            entry.notices = plan.notices
            entry.effects = plan.effects
            entry.dropsErrorContext = plan.dropsErrorContext
            entry.dropsWarnings = plan.dropsWarnings
            entry.queryType = plan.queryType
            entry.rules = plan.rules
            entry.commandTagFromResult = plan.commandTagFromResult
            entry.isLeaderNodeOnly = plan.isLeaderNodeOnly
            if case .refuse(let refusal) = plan.action {
                entry.refusal = refusal
                entry.dropsErrorContext = true
                entry.rules = [refusal.rule]
            }
            entries.append(entry)
            readsQueryLog = readsQueryLog || plan.readsQueryLog
        }
        output.copy(upTo: tokens.bytes.count)
        var forward = RedshiftStandInForward(sql: output.string, statements: entries, readsQueryLog: readsQueryLog)
        forward.spans = output.spans
        if plans.count == 1, let plan = plans.first, plan.hiddenBefore.isEmpty {
            forward.database = plan.database
        }
        return forward
    }
}

/// A change a rule makes to a client's statement: the bytes in `range` (of the client's text) become `text`.
struct RedshiftStandInEdit: Sendable, Equatable {
    var range: Range<Int>
    var text: String

    init(_ range: Range<Int>, _ text: String) {
        self.range = range
        self.text = text
    }
}

/// What the rules decide for one client statement.
struct RedshiftStandInPlan: Sendable {
    enum Action: Sendable {
        /// Send the statement as written, with `edits` applied.
        case forward
        /// Send other SQL in its place.
        case replace(String)
        /// Refuse it when it runs, as Redshift's own errors come: the statements before it in the text run first.
        case refuse(RedshiftStandInRefusal)
        /// Refuse the whole text before anything in it runs, as a syntax error does.
        case refuseText(RedshiftStandInRefusal)
    }

    var action: Action = .forward
    var edits: [RedshiftStandInEdit] = []
    /// Statements the stand-in adds before this one (the COMMIT before TRUNCATE inside a block). Their replies are dropped.
    var hiddenBefore: [String] = []
    var commandTag: String?
    var notices: [RedshiftStandInNotice] = []
    var effects: [RedshiftStandInSQLEffect] = []
    var dropsErrorContext = false
    /// Whether the relay drops the server's WARNING notices for the statement.
    var dropsWarnings = false
    /// The statement for the query log, passwords masked; nil means the client's text as written.
    var logText: String?
    var queryType = "OTHER"
    var rules: [String] = []
    var isLeaderNodeOnly = false
    var commandTagFromResult = false
    var readsQueryLog = false
    /// The database whose connection runs the text, when it's another one: set only for a text of this one statement.
    var database: String?

    /// Notes that `rule` shaped the statement.
    mutating func apply(_ rule: RedshiftStandInRule) {
        if !rules.contains(rule.id) { rules.append(rule.id) }
    }
}

/// What the rewriter knows at each statement of a text: the session, and the transaction state the statements before
/// it in the same text leave behind.
struct RedshiftStandInRewriteContext: Sendable {
    var session: RedshiftStandInSQLSession
    /// How many statements the text holds. More than one is a multi-statement request, which Redshift treats as a
    /// transaction block (dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html), as PostgreSQL's implicit transaction does too.
    let statementCount: Int
    /// The statement's place in the text, from 0.
    var index = 0
    /// Whether an explicit transaction block is open here: the session's own, or a BEGIN earlier in the text.
    var inExplicitBlock: Bool
    /// Whether that block failed: the backend refuses everything but ROLLBACK (25P02) until it ends.
    var inFailedBlock: Bool
    /// Whether a statement earlier in the text ran in the transaction that's open here.
    var hasWorkInTransaction = false
    /// Whether the statement before was a TRUNCATE inside a multi-statement text: its commit comes before this one.
    var commitPending = false
    /// `enable_case_sensitive_identifier`: the session's, or as a SET earlier in the text left it.
    var caseSensitiveIdentifiers: Bool

    init(session: RedshiftStandInSQLSession, statementCount: Int) {
        self.session = session
        self.statementCount = statementCount
        inExplicitBlock = session.isInTransactionBlock
        inFailedBlock = session.transactionStatus == UInt8(ascii: "E")
        caseSensitiveIdentifiers = session.caseSensitiveIdentifiers
    }

    var isMultiStatement: Bool { statementCount > 1 }

    /// Whether a statement here runs inside a transaction block as Redshift counts one: an explicit block, or a
    /// multi-statement request.
    var isInBlock: Bool { inExplicitBlock || isMultiStatement }
}

/// The backend text as it's built: bytes copied from the client's text (each stretch a span, in Unicode scalars) or
/// inserted by the rules.
struct RedshiftStandInRewriteOutput {
    let client: [UInt8]
    private(set) var bytes: [UInt8] = []
    private(set) var spans: [RedshiftStandInSpan] = []
    /// How far into the client's text the output has got, in bytes and in scalars.
    private(set) var clientOffset = 0
    private var clientScalars = 0
    private var outputScalars = 0

    init(bytes: [UInt8]) {
        client = bytes
        self.bytes.reserveCapacity(bytes.count + 64)
    }

    var byteCount: Int { bytes.count }

    var string: String { String(decoding: bytes, as: UTF8.self) }

    func text(from start: Int) -> String {
        String(decoding: bytes[start...], as: UTF8.self)
    }

    /// Copies the client's bytes up to `end`, as a span.
    mutating func copy(upTo end: Int) {
        guard end > clientOffset else { return }
        let count = Self.scalarCount(client[clientOffset..<end])
        if let last = spans.last, last.sqlOffset + last.length == outputScalars, last.textOffset + last.length == clientScalars {
            spans[spans.count - 1].length += count
        } else if count > 0 {
            spans.append(RedshiftStandInSpan(sqlOffset: outputScalars, textOffset: clientScalars, length: count))
        }
        bytes.append(contentsOf: client[clientOffset..<end])
        outputScalars += count
        clientScalars += count
        clientOffset = end
    }

    /// Leaves the client's bytes up to `end` out.
    mutating func skip(to end: Int) {
        guard end > clientOffset else { return }
        clientScalars += Self.scalarCount(client[clientOffset..<end])
        clientOffset = end
    }

    /// Adds text of the rules' own.
    mutating func insert(_ text: String) {
        let utf8 = Array(text.utf8)
        bytes.append(contentsOf: utf8)
        outputScalars += Self.scalarCount(utf8[...])
    }

    static func scalarCount(_ bytes: ArraySlice<UInt8>) -> Int {
        var count = 0
        for byte in bytes where byte & 0xC0 != 0x80 { count += 1 }
        return count
    }
}
