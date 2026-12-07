import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// What the stand-in's SQL makes of a client's text, for the rewriter's suites: the forwarded text and its statements,
/// and the refusals, each forwarded text checked so its spans copy the client's own characters.
enum RedshiftStandInRewriterCheck {
    /// A session of puggle's in dev: idle, on the provisioned cluster, unless told otherwise. `status` is the last
    /// ReadyForQuery's: I idle, T in a transaction block, E in a failed one.
    static func session(_ deployment: RedshiftDeployment = .provisioned, status: Unicode.Scalar = "I", isExtendedQuery: Bool = false,
                        caseSensitive: Bool = false) -> RedshiftStandInSQLSession {
        var session = RedshiftStandInSQLSession(user: "puggle", database: "dev", deployment: deployment, processID: 4242)
        session.transactionStatus = UInt8(ascii: status)
        session.isExtendedQuery = isExtendedQuery
        session.caseSensitiveIdentifiers = caseSensitive
        return session
    }

    static func rewrite(_ text: String, _ session: RedshiftStandInSQLSession = session()) -> RedshiftStandInRewrite {
        RedshiftStandInSQL().rewrite(text, session: session)
    }

    /// The text sent in the client's place, or nil (an issue recorded) when the whole text is refused or answered.
    static func forward(_ text: String, _ session: RedshiftStandInSQLSession = session(),
                        sourceLocation: SourceLocation = #_sourceLocation) -> RedshiftStandInForward? {
        guard case .forward(let forward) = rewrite(text, session) else {
            Issue.record("\(text) wasn't forwarded: \(rewrite(text, session))", sourceLocation: sourceLocation)
            return nil
        }
        checkSpans(forward, text: text, sourceLocation: sourceLocation)
        return forward
    }

    /// The backend text for `text`.
    static func sql(_ text: String, _ session: RedshiftStandInSQLSession = session(), sourceLocation: SourceLocation = #_sourceLocation) -> String? {
        forward(text, session, sourceLocation: sourceLocation)?.sql
    }

    /// The client's statements as forwarded, the ones the stand-in adds left out.
    static func statements(_ text: String, _ session: RedshiftStandInSQLSession = session(),
                           sourceLocation: SourceLocation = #_sourceLocation) -> [RedshiftStandInStatement] {
        forward(text, session, sourceLocation: sourceLocation)?.statements.filter { !$0.isHidden } ?? []
    }

    /// The refusal of a text's one statement when it runs: the forwarded statement raises it in the backend.
    static func refusal(_ text: String, _ session: RedshiftStandInSQLSession = session(),
                        sourceLocation: SourceLocation = #_sourceLocation) -> RedshiftStandInRefusal? {
        guard let forward = forward(text, session, sourceLocation: sourceLocation) else { return nil }
        let refused = forward.statements.filter { $0.refusal != nil }
        guard refused.count == 1, let statement = refused.first, let refusal = statement.refusal else {
            Issue.record("\(text) has \(refused.count) refused statements: \(forward.statements)", sourceLocation: sourceLocation)
            return nil
        }
        #expect(statement.sql == refusal.backendSQL, sourceLocation: sourceLocation)
        #expect(statement.dropsErrorContext && statement.rules == [refusal.rule], sourceLocation: sourceLocation)
        return refusal
    }

    /// The refusal of the whole text, before anything in it runs.
    static func textRefusal(_ text: String, _ session: RedshiftStandInSQLSession = session(),
                            sourceLocation: SourceLocation = #_sourceLocation) -> RedshiftStandInRefusal? {
        guard case .refuse(let refusal) = rewrite(text, session) else {
            Issue.record("\(text) wasn't refused whole: \(rewrite(text, session))", sourceLocation: sourceLocation)
            return nil
        }
        return refusal
    }

    /// Checks that each span of `forward` copies the client's characters as they are, in order and without overlaps.
    static func checkSpans(_ forward: RedshiftStandInForward, text: String, sourceLocation: SourceLocation) {
        let sql = Array(forward.sql.unicodeScalars)
        let client = Array(text.unicodeScalars)
        var sqlEnd = 0
        var textEnd = 0
        for span in forward.spans {
            guard span.length > 0, span.sqlOffset >= sqlEnd, span.textOffset >= textEnd, span.sqlOffset + span.length <= sql.count,
                  span.textOffset + span.length <= client.count else {
                Issue.record("\(span) is out of order or range for \(forward.sql)", sourceLocation: sourceLocation)
                return
            }
            #expect(sql[span.sqlOffset..<(span.sqlOffset + span.length)] == client[span.textOffset..<(span.textOffset + span.length)],
                    "\(span) in \(forward.sql)", sourceLocation: sourceLocation)
            sqlEnd = span.sqlOffset + span.length
            textEnd = span.textOffset + span.length
        }
    }

    /// The 1-based character position of the first `fragment` in `text`.
    static func position(of fragment: String, in text: String) -> Int? {
        guard let range = text.range(of: fragment) else { return nil }
        return text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: range.lowerBound) + 1
    }
}
