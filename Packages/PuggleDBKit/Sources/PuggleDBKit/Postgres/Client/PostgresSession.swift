import Foundation

// MARK: Results

/// One column of a result, as the server describes it (RowDescription), with its type's name filled in.
public struct PGColumn: Hashable, Sendable {
    public var name: String
    /// The table the column comes from (0 when it's computed), and its attribute number there.
    public var tableOID: UInt32
    public var columnNumber: Int16
    public var typeOID: UInt32
    public var typeModifier: Int32
    /// The type as `format_type` writes it: "integer", "character varying(255)", "numeric(10,2)", "timestamp with time
    /// zone", "text[]", or a user type's qualified name. Empty until the session has looked it up.
    public var typeName: String

    public init(name: String, tableOID: UInt32 = 0, columnNumber: Int16 = 0, typeOID: UInt32, typeModifier: Int32 = -1, typeName: String = "") {
        self.name = name
        self.tableOID = tableOID
        self.columnNumber = columnNumber
        self.typeOID = typeOID
        self.typeModifier = typeModifier
        self.typeName = typeName
    }
}

/// One row: each column's value in PostgreSQL's text format (exactly as the server sends it), nil for NULL.
public typealias PGRow = [String?]

/// What one statement returned: its rows (when it returns any) and its command tag.
public struct PGResult: Hashable, Sendable {
    /// Empty for statements that return no rows (INSERT without RETURNING, CREATE…).
    public var columns: [PGColumn]
    public var rows: [PGRow]
    /// The command tag: "SELECT 3", "INSERT 0 1", "UPDATE 2", "CREATE TABLE". Empty for a result `maxRows` cut short,
    /// since the server doesn't count the rows it didn't send.
    public var commandTag: String
    /// How long the statement took on this side (sending to its last message).
    public var elapsed: Duration

    public init(columns: [PGColumn] = [], rows: [PGRow] = [], commandTag: String = "", elapsed: Duration = .zero) {
        self.columns = columns
        self.rows = rows
        self.commandTag = commandTag
        self.elapsed = elapsed
    }

    /// The tag's command word(s): "SELECT", "INSERT", "CREATE TABLE".
    public var command: String {
        commandTag.split(separator: " ").prefix { Int($0) == nil }.joined(separator: " ")
    }

    /// The rows the statement touched or returned, from the tag ("UPDATE 2" → 2), when it says.
    public var rowCount: Int? {
        commandTag.split(separator: " ").last.flatMap { Int($0) }
    }

    /// The value of `column` (by name) in `row`.
    public func value(_ column: String, in row: PGRow) -> String? {
        guard let index = columns.firstIndex(where: { $0.name == column }), row.indices.contains(index) else { return nil }
        return row[index]
    }
}

/// A message the server sent along the way: a NOTICE, WARNING, INFO… (`RAISE NOTICE`, "table doesn't exist,
/// skipping"), or an error's fields.
public struct PGNotice: Hashable, Sendable {
    /// "NOTICE", "WARNING", "ERROR"… (not localized: the `V` field).
    public var severity: String
    /// The SQLSTATE code ("42P01").
    public var code: String
    public var message: String
    public var detail: String?
    public var hint: String?
    /// 1-based character position in the statement, for errors that point at one.
    public var position: Int?
    public var schema: String?
    public var table: String?
    public var column: String?
    public var constraint: String?
    /// Where in a function it happened (`CONTEXT`).
    public var context: String?
    /// The severity in the server's language (`S`), when it differs from `severity`'s English.
    public var localizedSeverity: String?
    /// The data type an error is about (`d`).
    public var dataType: String?
    /// A position in `internalQuery` (`p`): a statement the server made up, such as one in a PL/pgSQL function.
    public var internalPosition: Int?
    public var internalQuery: String?
    /// Where in the server's source code the message came from (`F`, `L`, `R`).
    public var file: String?
    public var line: Int?
    public var routine: String?

    public init(severity: String, code: String, message: String, detail: String? = nil, hint: String? = nil, position: Int? = nil,
                schema: String? = nil, table: String? = nil, column: String? = nil, constraint: String? = nil, context: String? = nil,
                localizedSeverity: String? = nil, dataType: String? = nil, internalPosition: Int? = nil, internalQuery: String? = nil,
                file: String? = nil, line: Int? = nil, routine: String? = nil) {
        self.severity = severity
        self.code = code
        self.message = message
        self.detail = detail
        self.hint = hint
        self.position = position
        self.schema = schema
        self.table = table
        self.column = column
        self.constraint = constraint
        self.context = context
        self.localizedSeverity = localizedSeverity
        self.dataType = dataType
        self.internalPosition = internalPosition
        self.internalQuery = internalQuery
        self.file = file
        self.line = line
        self.routine = routine
    }
}

/// A `NOTIFY` received on a connection that's listening.
public struct PGNotification: Hashable, Sendable {
    public var channel: String
    public var payload: String
    public var processID: Int32

    public init(channel: String, payload: String, processID: Int32) {
        self.channel = channel
        self.payload = payload
        self.processID = processID
    }
}

/// Where a connection's transaction stands (ReadyForQuery's status).
public enum PGTransactionStatus: Hashable, Sendable {
    /// No transaction open: each statement commits by itself.
    case idle
    /// In a transaction block (after BEGIN).
    case inTransaction
    /// In a transaction that failed: everything is refused until ROLLBACK.
    case failed
}

/// The server's version: `server_version_num` (160004) and the text ("16.4 (Debian 16.4-1)").
public struct PGServerVersion: Hashable, Sendable, Comparable {
    public var number: Int
    public var text: String

    public init(number: Int, text: String) {
        self.number = number
        self.text = text
    }

    /// 16 for 16.4 (and 9 for 9.6).
    public var major: Int { number >= 100_000 ? number / 10_000 : number / 10_000 }

    /// "16.4", without the build details.
    public var short: String { text.split(separator: " ").first.map(String.init) ?? text }

    public static func < (lhs: PGServerVersion, rhs: PGServerVersion) -> Bool { lhs.number < rhs.number }
}

/// A database on the server, as the tree lists it.
public struct PGDatabase: Hashable, Sendable, Identifiable {
    public var name: String
    public var owner: String
    public var encoding: String
    public var isTemplate: Bool
    public var allowsConnections: Bool
    /// Bytes on disk (`pg_database_size`), when the user may read it.
    public var size: Int64?
    public var comment: String?

    /// The name by its scalars: of two whose names differ only in how an accent is written, each is a row of its own.
    public var id: ScalarName { ScalarName(name) }

    public init(name: String, owner: String = "", encoding: String = "UTF8", isTemplate: Bool = false, allowsConnections: Bool = true,
                size: Int64? = nil, comment: String? = nil) {
        self.name = name
        self.owner = owner
        self.encoding = encoding
        self.isTemplate = isTemplate
        self.allowsConnections = allowsConnections
        self.size = size
        self.comment = comment
    }
}

/// How one statement runs.
public struct PGExecuteOptions: Hashable, Sendable {
    /// Stops after this many rows (the rest aren't fetched): a console's first page. Nil means every row. A result cut
    /// short has an empty command tag. A script of several statements can't be run this way, so it runs whole and keeps
    /// the first rows of each result (their tags then count every row).
    public var maxRows: Int?
    /// Sent as `statement_timeout` for this statement; nil keeps the connection's.
    public var timeout: Duration?

    public init(maxRows: Int? = nil, timeout: Duration? = nil) {
        self.maxRows = maxRows
        self.timeout = timeout
    }
}

// MARK: Connections and sessions

/// One connection to one database, kept by whoever opened it: a console (its transaction and session settings stay
/// with it), an import, a dump. Calls on one connection run one at a time, in order.
public protocol PostgresConnection: AnyObject, Sendable {
    var database: String { get }
    /// The server process serving this connection (`pg_backend_pid()`), for cancelling and the activity list.
    var processID: Int32 { get }
    /// After the last statement.
    var transactionStatus: PGTransactionStatus { get async }
    /// The server's run-time parameters as it reported them (`server_version`, `TimeZone`, `DateStyle`,
    /// `client_encoding`, `search_path` when set…).
    var parameters: [String: String] { get async }

    /// Runs SQL. Without parameters it may hold several statements (the simple query protocol), each with its own
    /// result; with parameters (`$1`, `$2`, as text, nil for NULL) it's one statement (the extended protocol). Throws
    /// `PGError` for the first statement the server refuses (the earlier ones' results are lost; split scripts to keep
    /// them). Cancelling the task cancels the statement on the server.
    func execute(_ sql: String, parameters: [String?], options: PGExecuteOptions) async throws -> [PGResult]

    /// Runs one query and hands its rows over a batch at a time, as they arrive, without keeping them: exports,
    /// copies, a result's later pages. `columns` comes first, with its type names. Returns the command tag (a SELECT's
    /// counts every row streamed). A throw from `columns` or `rows` stops the query, and the connection goes on.
    func stream(_ sql: String, parameters: [String?], batchSize: Int, columns: @Sendable ([PGColumn]) async throws -> Void,
                rows: @Sendable ([PGRow]) async throws -> Void) async throws -> String

    /// `COPY … TO STDOUT`: the data, a chunk at a time, as the server sends it. Returns the command tag.
    func copyOut(_ sql: String, chunk: @Sendable (Data) async throws -> Void) async throws -> String

    /// `COPY … FROM STDIN`: sends what `next` returns until it returns nil, then finishes. A throw from `next` aborts
    /// the copy (nothing is written). Returns the command tag.
    func copyIn(_ sql: String, next: @Sendable () async throws -> Data?) async throws -> String

    /// Asks the server to cancel what this connection is running (a CancelRequest on a connection of its own, through
    /// the tunnel or proxy, encrypted when this one is). The statement then fails with the server's error (57014).
    func cancel() async

    /// NOTICEs, WARNINGs and the like as they come, and NOTIFYs (after `LISTEN`).
    func setNoticeHandler(_ handler: (@Sendable (PGNotice) -> Void)?) async
    func setNotificationHandler(_ handler: (@Sendable (PGNotification) -> Void)?) async

    func close() async

    /// Closes as `close()` does, then waits, a few seconds at most, for the server to end the connection: it does that
    /// once the process that served it is gone, its temporary tables dropped, so a connection opened next as the same
    /// role has its place under the role's connection limit.
    func closeAndWaitForServer() async
}

extension PostgresConnection {
    /// Without a way to tell when the server is done, it just closes.
    public func closeAndWaitForServer() async {
        await close()
    }

    public func execute(_ sql: String, parameters: [String?] = []) async throws -> [PGResult] {
        try await execute(sql, parameters: parameters, options: PGExecuteOptions())
    }

    /// The last statement's result: what a single query returns.
    public func query(_ sql: String, parameters: [String?] = []) async throws -> PGResult {
        try await execute(sql, parameters: parameters, options: PGExecuteOptions()).last ?? PGResult()
    }
}

/// A connected PostgreSQL server: connections to any of its databases, pooled for short work (the tree, a table's
/// pages, catalog lookups), and dedicated ones on request.
public protocol PostgresSession: AnyObject, Sendable {
    var profile: PostgresProfile { get }
    var serverVersion: PGServerVersion { get }
    /// The role the session signed in as.
    var user: String { get }

    /// The databases the user can see, the template ones included (`pg_database`), in name order.
    func databases() async throws -> [PGDatabase]

    /// Runs SQL on a pooled connection to `database` (see `PostgresConnection.execute`). Statements that change the
    /// connection's state (`SET`, `BEGIN` without `COMMIT`, temporary tables) belong on a dedicated connection.
    func execute(_ sql: String, parameters: [String?], in database: String, options: PGExecuteOptions) async throws -> [PGResult]

    /// A pooled connection to `database` for `body`, given back to the pool afterwards (closed instead when it's left
    /// in a transaction).
    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any PostgresConnection) async throws -> T) async throws -> T

    /// A connection of its own, outside the pool, for the caller to keep and close: a console, an import.
    func openConnection(to database: String) async throws -> any PostgresConnection

    /// Closes every connection, the pooled and the dedicated ones, and the SSH tunnel.
    func disconnect() async
}

extension PostgresSession {
    public func execute(_ sql: String, parameters: [String?] = [], in database: String) async throws -> [PGResult] {
        try await execute(sql, parameters: parameters, in: database, options: PGExecuteOptions())
    }

    /// The last statement's result.
    public func query(_ sql: String, parameters: [String?] = [], in database: String) async throws -> PGResult {
        try await execute(sql, parameters: parameters, in: database, options: PGExecuteOptions()).last ?? PGResult()
    }
}

/// What Test Connection found, besides the steps.
public struct PostgresTestResult: Hashable, Sendable {
    public var serverVersion: PGServerVersion
    /// "TLS 1.3", or nil without TLS.
    public var tlsVersion: String?
    public var databases: [String]

    public init(serverVersion: PGServerVersion, tlsVersion: String?, databases: [String]) {
        self.serverVersion = serverVersion
        self.tlsVersion = tlsVersion
        self.databases = databases
    }
}

/// Opens PostgreSQL sessions.
public protocol PostgresConnector: Sendable {
    /// Connects with settings that may not be saved yet, reporting each step (`tunneling`, `connecting` with TLS,
    /// `authenticating`, `serverVersion`, `listingDatabases`; `resolving` and `discovering` are skipped), and
    /// disconnects. Throws the failing step's error after reporting it.
    func test(_ request: PostgresConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> PostgresTestResult

    /// A live session, connected to the profile's first database. Throws `DatabaseError`/`PGError` with a sentence.
    func connect(_ request: PostgresConnectionRequest) async throws -> any PostgresSession
}

/// An error the server sent (ErrorResponse), with every field it gave. `errorDescription` is the message, then its
/// detail and hint.
public struct PGError: Error, Hashable, Sendable, LocalizedError {
    public var notice: PGNotice

    public init(_ notice: PGNotice) {
        self.notice = notice
    }

    public var code: String { notice.code }
    public var message: String { notice.message }

    public var errorDescription: String? {
        [notice.message, notice.detail, notice.hint.map { "Hint: \($0)" }].compactMap { $0 }.joined(separator: "\n")
    }
}

/// PuggleDB's own PostgreSQL client: the frontend/backend protocol (version 3) over Network.framework, with TLS,
/// every sign-in method in `PostgresAuthMethod`, SSH tunnels and proxies.
///
/// - Hosts are tried in order: one that can't be reached (or isn't taking connections yet) moves on to the next, and
///   with `target_session_attrs` one that doesn't fit does too; a refused sign-in stops there, as with PostgreSQL's own client.
/// - The SSL mode decides TLS, with PostgreSQL's fallbacks: `prefer` asks for TLS and goes on without it when the server
///   says no, the handshake fails or the server refuses the encrypted connection; `allow` starts plain and tries TLS
///   when the server refuses that. `require` and stricter never go on without TLS.
/// - Sign-in is whatever the server asks for, within the profile's method: SCRAM-SHA-256 (with channel binding over TLS
///   when the server offers it), MD5 or a plain password for `password`; a ticket for `kerberos`; a token made for
///   each connection for `awsIAM`.
/// - Each connection starts with `application_name` (the profile's, else "PuggleDB <version>"), UTF-8, ISO dates, and
///   the profile's `search_path`, `statement_timeout` and read-only transactions in `options`.
/// - A refused sign-in throws `DatabaseError.configuration` with a sentence (a wrong password, no such database, a
///   pg_hba.conf that doesn't allow it); an unreachable or busy server throws `DatabaseError.connection`. Statements
///   throw `PGError`.
public struct PostgresClientConnector: PostgresConnector {
    /// Checks SSH servers' host keys (the app's known hosts); without one, SSH connections are refused.
    public let sshHostKeys: (any SSHHostKeyVerifier)?
    /// PuggleDB's version, in the default `application_name` ("PuggleDB 1.2.0").
    public let appVersion: String
    /// Kerberos and the environment's AWS credentials; tests replace them.
    var signInServices = SignInServices()
    /// When an AWS IAM token is signed; tests fix it.
    var now: @Sendable () -> Date = { Date() }
    /// Opens the byte stream to an SSH server: TCP through Network.framework (with PuggleDB’s own SOCKS5 handshake,
    /// which keeps the server’s version line), or an in-process server in tests.
    var sshStreamOpener: SSHTunnel.StreamOpener = SSHTunnel.networkStreamsWithOwnSOCKS
    /// The SSH algorithms offered; tests narrow them.
    var sshAlgorithms = SSHAlgorithmPreferences()
    /// Pooled connections per database, and how long an idle one is kept; tests shorten them.
    var poolSize = PGClientSession.poolSize
    var idleLimit = PGClientSession.idleLimit
    var sweepInterval = PGClientSession.sweepInterval

    public init(appVersion: String, sshHostKeys: (any SSHHostKeyVerifier)? = nil) {
        self.appVersion = appVersion
        self.sshHostKeys = sshHostKeys
    }

    public func test(_ request: PostgresConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> PostgresTestResult {
        let steps = StepReporter(progress)
        let session = try await establish(request, steps: steps)
        do {
            steps.running(.listingDatabases, "Listing the databases…")
            let databases = try await session.databases()
            steps.succeeded(.listingDatabases, databases.count == 1 ? "Found 1 database." : "Found \(databases.count) databases.")
            await session.disconnect()
            return PostgresTestResult(serverVersion: session.serverVersion, tlsVersion: session.tlsVersion, databases: databases.map(\.name))
        } catch {
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            await session.disconnect()
            throw mapped
        }
    }

    public func connect(_ request: PostgresConnectionRequest) async throws -> any PostgresSession {
        try await establish(request, steps: StepReporter(nil))
    }
}
