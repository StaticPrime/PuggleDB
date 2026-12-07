import Foundation

/// Why a Snowflake sign-in or request failed, in a sentence the person can act on, with Snowflake's error code, SQLSTATE
/// and query ID when it gave them. A statement's error arrives as every kind's does (a `.message` event, thrown as
/// `RelationalStatementError` by the conveniences that gather a run), with Snowflake's code as the message's `number`
/// and the SQLSTATE as its `code`; signing in, and the session's own calls, throw `SnowflakeError`.
public struct SnowflakeError: RelationalServerError, Hashable {
    /// What went wrong, for the app to act on.
    public enum Reason: Hashable, Sendable {
        /// The connection's settings can't work: no account, no user, a secret missing, plain HTTP to another host.
        case configuration
        /// Snowflake couldn't be reached, or stopped answering.
        case unreachable
        /// Snowflake refused the sign-in: the user, password or token is wrong, or the user may not sign in.
        case signInRefused
        /// Snowflake refused the key pair's token, or the private key can't be read.
        case keyRefused
        /// The second factor of an MFA sign-in was refused, or not approved in time.
        case mfa
        /// The session ended and can't be renewed: sign in again.
        case sessionExpired
        /// The statement needs a warehouse and the session has none (000606): pick one.
        case noWarehouse
        /// The statement was cancelled (000604).
        case cancelled
        /// The statement ran past its time limit and was cancelled (000630, or PuggleDB's own limit).
        case timeout
        /// The statement waited too long for another session's lock (000625).
        case lockWait
        /// Something PuggleDB can't do yet.
        case unsupported
        /// A reply PuggleDB couldn't read.
        case invalidReply
        /// A statement's own error, or anything else: the message is Snowflake's.
        case other
    }

    public var reason: Reason
    /// Snowflake's error code (2003, written "002003"), when it gave one.
    public var code: Int?
    /// The SQLSTATE ("42S02"), when Snowflake gave one.
    public var sqlState: String?
    /// The failed query's ID, when there was one.
    public var queryID: String?
    public var serverMessage: RelationalMessage

    /// - Parameters:
    ///   - message: the sentence: Snowflake's message, or PuggleDB's own.
    ///   - detail: more to say, after Snowflake's code, SQLSTATE and query ID, which are added to it.
    public init(_ reason: Reason, code: Int? = nil, sqlState: String? = nil, message: String, detail: String? = nil, queryID: String? = nil,
                line: Int? = nil, position: Int? = nil) {
        self.reason = reason
        self.code = code
        self.sqlState = sqlState
        self.queryID = queryID
        var details: [String] = []
        if let code {
            details.append("Snowflake error " + Self.codeText(code) + (sqlState.map { " (SQLSTATE " + $0 + ")" } ?? "") + ".")
        } else if let sqlState {
            details.append("SQLSTATE " + sqlState + ".")
        }
        if let queryID { details.append("Query ID: " + queryID + ".") }
        if let detail, !detail.isEmpty { details.append(detail) }
        serverMessage = RelationalMessage(severity: .error, code: sqlState ?? "", number: code, message: message,
                                          detail: details.isEmpty ? nil : details.joined(separator: " "), position: position, line: line)
    }

    public var isTimeout: Bool { reason == .timeout }

    public var errorDescription: String? {
        [serverMessage.message, serverMessage.detail].compactMap { $0 }.joined(separator: "\n")
    }

    /// Snowflake's code as Snowflake writes it, with six digits: "002003", "390100".
    public static func codeText(_ code: Int) -> String {
        let digits = String(code)
        return digits.count >= 6 ? digits : String(repeating: "0", count: 6 - digits.count) + digits
    }

    /// The reason a code of Snowflake's names; `.other` for a statement's own errors.
    public static func reason(forCode code: Int) -> Reason {
        switch code {
        case 390100, 390195, 390303, 390309, 390318, 394400: .signInRefused
        case 390144: .keyRefused
        case 390120, 390122, 390123, 390126, 390127, 390129, 390132, 394507, 394508, 394633: .mfa
        case 390104, 390111, 390113, 390114, 390115, 390117: .sessionExpired
        case 606: .noWarehouse
        case 604: .cancelled
        case 630: .timeout
        case 625: .lockWait
        default: .other
        }
    }

    /// A configuration problem, said in PuggleDB's words.
    static func configuration(_ message: String) -> SnowflakeError {
        SnowflakeError(.configuration, message: message)
    }

    /// Something PuggleDB can't do yet, said in its words.
    static func unsupported(_ message: String) -> SnowflakeError {
        SnowflakeError(.unsupported, message: message)
    }
}
