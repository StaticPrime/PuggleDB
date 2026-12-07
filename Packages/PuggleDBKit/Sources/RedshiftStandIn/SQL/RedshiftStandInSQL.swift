import Foundation
import PuggleDBKit

/// The local Redshift stand-in's SQL layer. The front hands it the text of each Query (or Parse) a client sends, and it
/// says what the stand-in does with it: send the backend PostgreSQL server other SQL in its place, answer the client
/// itself, or refuse it in Redshift's words.
///
/// - Redshift-only SQL (DISTSTYLE, DISTKEY, SORTKEY, ENCODE, IDENTITY, SHOW, VACUUM, CREATE USER … PASSWORD 'sha256|…'
///   and the rest) becomes PostgreSQL, with what PostgreSQL can't keep recorded in the hidden `pg_standin` schema that
///   `RedshiftStandInSetupSQL` installs.
/// - PostgreSQL-only SQL is refused the way Redshift refuses it. Where Redshift's behavior isn't known, the stand-in
///   refuses: a refusal makes PuggleDB avoid the construct, which costs nothing on real Redshift.
/// - What Redshift does and the stand-in can't play is refused with the stand-in's own sentence ("The local Redshift
///   stand-in doesn't support …"), so a test never mistakes it for Redshift's behavior.
///
/// Every rewrite and refusal is a row of `RedshiftStandInRules.table`, which cites the AWS documentation page it
/// follows; a live round against real Redshift edits that table and nothing else.
struct RedshiftStandInSQL: Sendable {
    init() {}

    /// What the stand-in does with `text`: a whole Query message (which may hold several statements) or the text of one
    /// Parse message, sent in `session`.
    func rewrite(_ text: String, session: RedshiftStandInSQLSession) -> RedshiftStandInRewrite {
        RedshiftStandInRewriter(text: text, session: session).run()
    }
}

/// What the front knows about the session a statement arrives in. The front keeps it current: the transaction status
/// from each ReadyForQuery, `caseSensitiveIdentifiers` from `.setting` effects, and the last query IDs from its query
/// log.
struct RedshiftStandInSQLSession: Sendable, Hashable {
    /// The database user the session runs as, which is `session_user` on the server (case kept): the user the startup
    /// message named when signing in with a password, the database user temporary credentials are for, or the user an
    /// identity provider's token names.
    var user: String
    /// The database the session is connected to.
    var database: String
    /// Whether the user is a superuser (CREATEUSER).
    var isSuperuser: Bool = false
    /// Where the session's endpoint is: a provisioned cluster or a Serverless workgroup. Provisioned-only system views
    /// don't exist on Serverless.
    var deployment: RedshiftDeployment = .provisioned
    /// The backend process the session runs as, which `pg_backend_pid()` and the query log report.
    var processID: Int32 = 0
    /// The status byte of the last ReadyForQuery: `I` idle, `T` in a transaction block, `E` in a failed one.
    var transactionStatus: UInt8 = UInt8(ascii: "I")
    /// Whether the text came in a Parse message, which holds exactly one statement.
    var isExtendedQuery: Bool = false
    /// `enable_case_sensitive_identifier`: off, quoted names fold to lower case as unquoted ones do.
    var caseSensitiveIdentifiers: Bool = false
    /// The query ID of the session's most recently finished statement, which `pg_last_query_id()` returns; -1 before any.
    var lastQueryID: Int64 = -1
    /// The query ID of the session's most recently finished user query, which `last_user_query_id()` returns.
    var lastUserQueryID: Int64 = -1
    /// The query ID and row count of the session's last COPY, for `pg_last_copy_id()` and `pg_last_copy_count()`.
    var lastCopyID: Int64 = -1
    var lastCopyCount: Int64 = 0
    /// The query ID and row count of the session's last UNLOAD, for `pg_last_unload_id()` and `pg_last_unload_count()`.
    var lastUnloadID: Int64 = -1
    var lastUnloadCount: Int64 = 0

    init(user: String, database: String, isSuperuser: Bool = false, deployment: RedshiftDeployment = .provisioned, processID: Int32 = 0) {
        self.user = user
        self.database = database
        self.isSuperuser = isSuperuser
        self.deployment = deployment
        self.processID = processID
    }

    /// Whether the session is inside a transaction block, failed or not.
    var isInTransactionBlock: Bool { transactionStatus != UInt8(ascii: "I") }
}

/// What the stand-in does with a client's text.
enum RedshiftStandInRewrite: Sendable, Equatable {
    /// Send the backend `sql` in place of the client's text.
    case forward(RedshiftStandInForward)
    /// Answer the client without the backend.
    case answer(RedshiftStandInAnswer)
    /// Refuse the whole text. Nothing of it runs.
    case refuse(RedshiftStandInRefusal)
}

/// SQL for the backend in place of a client's text.
struct RedshiftStandInForward: Sendable, Equatable {
    /// The backend text of all the statements: sent as one Query message, so several statements keep PostgreSQL's
    /// implicit transaction, or as the Parse message's text (which never holds a hidden statement: the front runs
    /// those itself, before each Bind).
    var sql: String
    /// One entry per backend statement in `sql`, in order; the backend's replies come in the same order.
    var statements: [RedshiftStandInStatement]
    /// When set, run `sql` on a backend connection to this database, as the same user, instead of the session's own:
    /// `SHOW SCHEMAS FROM DATABASE other` reads another database's catalog.
    var database: String?
    /// Whether a statement reads a view built on the query log (SYS_QUERY_HISTORY, STV_RECENTS, STL_QUERY…): the front
    /// first records the statement as running, then brings the target database's copy of the log up to date with
    /// `RedshiftStandInSetupSQL.queryLogSQL(_:replace:)`, then forwards.
    var readsQueryLog: Bool = false
    /// Where `sql` keeps the client's own characters, so the front can point an error's position (`P`) at the client's
    /// text: it maps the backend's position through these and drops one outside every span. With none, the front keeps
    /// a position only when `sql` is the client's text unchanged. The backend counts a position from the start of the
    /// whole Query, so spans map offsets in the whole `sql` to offsets in the whole client text, not within a statement.
    var spans: [RedshiftStandInSpan] = []
}

/// A run of characters `sql` took unchanged from the client's text. Offsets and length count Unicode scalars from 0
/// at the start of the whole `sql` and the whole client text: `length` characters at `sqlOffset` in `sql` are the
/// client's characters at `textOffset`.
struct RedshiftStandInSpan: Sendable, Equatable {
    var sqlOffset: Int
    var textOffset: Int
    var length: Int
}

/// One backend statement of a forwarded text, and how the front shapes its replies.
struct RedshiftStandInStatement: Sendable, Equatable {
    /// The statement's own backend text, without a trailing semicolon.
    var sql: String
    /// A statement the stand-in added (the COMMIT that TRUNCATE inside a transaction block needs): drop all its replies.
    var isHidden: Bool = false
    /// The command tag to send instead of the backend's: `CREATE TABLE` for the procedure call that made a table,
    /// `SHOW` for the SELECT behind a SHOW command. Nil keeps the backend's tag.
    var commandTag: String?
    /// INFO notices to send before the statement's result.
    var notices: [RedshiftStandInNotice] = []
    /// What the front does once the statement's CommandComplete arrives, before the client gets it (`.cancelMessage`
    /// instead when the statement is sent).
    var effects: [RedshiftStandInSQLEffect] = []
    /// A refusal that fails this statement alone: `sql` is then the refusal's `backendSQL`, so the statements before it
    /// in the same text run first, as on Redshift.
    var refusal: RedshiftStandInRefusal?
    /// The statement returns one row with one text column, which is its command tag (`ANALYZE` or `ANALYZE SKIP`): the
    /// front sends neither the RowDescription nor the row, and uses the value as the tag.
    var commandTagFromResult: Bool = false
    /// A statement only the leader node runs, which leaves `pg_last_query_id()` and `last_user_query_id()` where they
    /// were (https://docs.aws.amazon.com/redshift/latest/dg/PG_LAST_QUERY_ID.html).
    var isLeaderNodeOnly: Bool = false
    /// Whether the statement runs through one of the stand-in's procedures or functions: drop the `W` (context), `p`
    /// and `q` fields from its errors and notices, which would name them.
    var dropsErrorContext: Bool = false
    /// The client's statement, with passwords masked, for the query log and the statement event.
    var logText: String
    /// The statement's kind for the query log (SYS_QUERY_HISTORY.query_type): SELECT, INSERT, UPDATE, DELETE, COPY,
    /// UNLOAD, CTAS, DDL, UTILITY, COMMAND or OTHER.
    var queryType: String = "OTHER"
    /// The IDs of the rules that shaped the statement, for the statement event.
    var rules: [String] = []
    /// Whether the server's WARNING notices for the statement stay from the client, where Redshift says nothing (a
    /// VACUUM that skips the tables its user may not vacuum). Its other notices still reach the client.
    var dropsWarnings: Bool = false
}

/// A result the front sends the client itself.
struct RedshiftStandInAnswer: Sendable, Equatable {
    /// A result column: its name and the OID to report for it.
    struct Column: Sendable, Equatable {
        var name: String
        /// Redshift's OID for the column's type, as it goes on the wire.
        var typeOID: UInt32
        var typeModifier: Int32 = -1
    }

    var columns: [Column]
    /// The rows as text, nil for NULL.
    var rows: [[String?]]
    var commandTag: String
    var notices: [RedshiftStandInNotice] = []
    var effects: [RedshiftStandInSQLEffect] = []
    var logText: String
    var queryType: String = "UTILITY"
    var rules: [String] = []
}

/// A refusal in Redshift's words, or the stand-in's own gap sentence.
struct RedshiftStandInRefusal: Error, Sendable, Equatable {
    /// The SQLSTATE.
    var code: String
    var message: String
    var detail: String?
    var hint: String?
    /// The 1-based character position in the client's text the error points at, as PostgreSQL's `P` field.
    var position: Int?
    /// INFO notices that come before the error, as Redshift sends for leader-node functions.
    var notices: [RedshiftStandInNotice] = []
    /// Whether this is something Redshift does and the stand-in doesn't: the front logs a gap event for it.
    var isGap: Bool = false
    /// The rule that refused.
    var rule: String
    /// The client's text, with passwords masked.
    var logText: String

    /// A statement that raises the same error (after the same notices) in the backend, so a transaction block fails
    /// the way it would on Redshift. The front may send it in place of the client's text, or answer itself.
    var backendSQL: String {
        let notices = self.notices.isEmpty ? "NULL" : "ARRAY[" + self.notices.map { RedshiftStandInSQLText.dollarQuoted($0.message) }.joined(separator: ", ") + "]"
        return "SELECT pg_standin.refuse(" + [RedshiftStandInSQLText.dollarQuoted(code), RedshiftStandInSQLText.dollarQuoted(message),
                                              detail.map(RedshiftStandInSQLText.dollarQuoted) ?? "NULL", hint.map(RedshiftStandInSQLText.dollarQuoted) ?? "NULL",
                                              notices].joined(separator: ", ") + ")"
    }
}

/// A NoticeResponse to send.
struct RedshiftStandInNotice: Sendable, Equatable {
    var severity: String = "INFO"
    var code: String = "00000"
    var message: String
}

/// What a statement changes in the front's own state, applied when its CommandComplete arrives (or the answer is made),
/// before the client gets it; `.cancelMessage` is applied when the statement is sent.
enum RedshiftStandInSQLEffect: Sendable, Equatable {
    /// CREATE USER: keep the user's verifier, and the password of the backend role made for it (the client's password
    /// never reaches the backend).
    case userCreated(name: String, verifier: RedshiftStandInPasswordVerifier, backendPassword: String)
    /// ALTER USER … PASSWORD, PASSWORD DISABLE or LOGIN PASSWORD: the user's new verifier.
    case passwordChanged(user: String, verifier: RedshiftStandInPasswordVerifier)
    /// ALTER USER … RENAME TO: Redshift clears an MD5 password, since the user name salts it.
    case userRenamed(from: String, to: String)
    /// DROP USER.
    case userDropped(String)
    /// A Redshift setting the front keeps for the session; nil resets it. Names come in lower case; the front acts on
    /// `query_group` (the query log's label) and `enable_case_sensitive_identifier`.
    case setting(name: String, value: String?)
    /// CANCEL with a message: the session running as `processID` reports `message` for the statement it loses. Applied
    /// when the CANCEL is sent, since the cancelled session can fail first.
    case cancelMessage(processID: Int32, message: String)
    /// SQL the front runs on its superuser link, in the session's database, committing on its own: what the session's
    /// user may not write itself (a setting of their own user, the kind of VACUUM that just ran). If it fails, the front
    /// records a gap event and still sends the CommandComplete.
    case superuserSQL(String)
    /// COPY from Amazon S3 or UNLOAD to it, alone in its text: the front runs it with the stand-in's loader
    /// (`RedshiftStandInLoader`) on the session's own server connection, in the session's transaction, in place of
    /// sending the statement's `sql`, and the client gets the loader's INFO notices and tag, or its refusal.
    case load(RedshiftStandInLoadStatement)
}

/// One option of a COPY or UNLOAD as the stand-in's SQL read it: its name in upper case as Redshift's reference spells
/// it ("CSV", "DELIMITER", "NULL AS", "IAM_ROLE", "PARTITION BY"), with `AS` left out except in "NULL AS", and its
/// value: a string decoded, a keyword in upper case, a number or a size as written ("100 MB"); nil for a bare keyword.
/// A format is one name with its argument as the value (`JSON 'auto'` is ("JSON", "auto")).
struct RedshiftStandInLoadOption: Sendable, Hashable {
    var name: String
    var value: String?

    init(_ name: String, _ value: String? = nil) {
        self.name = name
        self.value = value
    }
}

/// A COPY from Amazon S3 or an UNLOAD to it, as the stand-in's SQL parsed it (`RedshiftStandInRules.copy` and
/// `.unload`): the syntax is checked, what it means isn't yet; the loader checks that. Names are as the server knows
/// them: unquoted ones folded to lower case, quoted ones as the session folds them.
struct RedshiftStandInLoadStatement: Sendable, Hashable {
    enum Kind: String, Sendable, Hashable {
        case copy = "COPY"
        case unload = "UNLOAD"
    }

    var kind: Kind
    /// COPY's table, `[database.][schema.]table`; a `#name` is the temporary table `pg_temp.name`.
    var database: String?
    var schema: String?
    var table: String?
    /// COPY's column list; nil without one.
    var columns: [String]?
    /// UNLOAD's query, its quotes undone.
    var query: String?
    /// COPY's FROM or UNLOAD's TO, its string decoded: `s3://bucket/key`, the key a prefix or, with MANIFEST, a
    /// manifest's.
    var location: String
    /// IAM_ROLE (`default` as "default"), CREDENTIALS, ACCESS_KEY_ID, SECRET_ACCESS_KEY and SESSION_TOKEN, in the order
    /// written, their strings decoded.
    var authorization: [RedshiftStandInLoadOption] = []
    /// Every other option, in the order written.
    var options: [RedshiftStandInLoadOption] = []
    /// The client's statement as the query log keeps it, secrets masked, for the refusals' log.
    var logText = ""
}
