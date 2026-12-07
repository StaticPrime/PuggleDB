import Foundation
import PuggleDBKit

/// What a local Redshift stand-in knows while it runs, shared by its fronts, its fake AWS endpoint and its test identity
/// providers in one process: the database users and how they sign in, what the stand-in has seen, and the queries its
/// sessions ran. The fronts read it, so a user the SQL makes or a password it changes signs in at once, and ending a
/// cluster's sessions (a pause, a reboot) reaches every front.
public actor RedshiftStandInState: RedshiftStandInAWSHost {
    public nonisolated let configuration: RedshiftStandInConfiguration
    /// Every event as it happens, for one consumer (`redshift-standin` writes them out); `recordedEvents` has them all too.
    public nonisolated let events: AsyncStream<RedshiftStandInEvent>
    private let eventSink: AsyncStream<RedshiftStandInEvent>.Continuation
    private let now: @Sendable () -> Date
    private var recorded: [RedshiftStandInEvent] = []
    private var usersByName: [String: RedshiftStandInUser] = [:]
    private var sessionEnder: (@Sendable (_ target: String?, _ reason: String) async -> Void)?
    private var queries: [RedshiftStandInQueryRecord] = []
    private var nextQueryID: Int64 = 1000
    private var lastRevision: Int64 = 0
    private var credentials: [RedshiftStandInDatabaseCredential] = []
    /// The clusters, workgroups, namespaces and snapshots, with their states: seeded from the configuration, then moved
    /// on by the fake AWS endpoint. The fronts ask it whether a cluster or workgroup takes connections.
    public var controlPlane: RedshiftStandInControlPlane
    /// Amazon S3's buckets and objects, which the fake AWS endpoint serves and the fronts' COPY and UNLOAD read and
    /// write.
    public nonisolated let objectStore: RedshiftStandInS3Store

    /// The most queries the log keeps; older ones are dropped first.
    static let queryLogLimit = 10_000
    /// The most of a query's text the log keeps: SYS_QUERY_TEXT's first four 4,000-character pieces.
    public static let queryTextLimit = 16_000

    public init(configuration: RedshiftStandInConfiguration, now: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.now = now
        let (events, sink) = AsyncStream<RedshiftStandInEvent>.makeStream()
        self.events = events
        eventSink = sink
        controlPlane = RedshiftStandInControlPlane(configuration: configuration, at: now())
        objectStore = RedshiftStandInS3Store(at: now())
        for user in configuration.users {
            usersByName[user.name] = RedshiftStandInUser(name: user.name, verifier: .seeded(user),
                                                          backendPassword: Self.backendPassword(for: user.name, configuration: configuration),
                                                          isSuperuser: user.isSuperuser)
        }
    }

    // MARK: Users

    /// The user named `name` exactly (user names keep their case), or nil.
    public func user(named name: String) -> RedshiftStandInUser? {
        usersByName[name]
    }

    /// Every user, by name.
    public var users: [RedshiftStandInUser] {
        usersByName.values.sorted { $0.name < $1.name }
    }

    /// Adds a user, or replaces the one with its name.
    public func putUser(_ user: RedshiftStandInUser) {
        usersByName[user.name] = user
    }

    /// Changes a user's password; does nothing for a user the stand-in doesn't know.
    public func setPassword(_ verifier: RedshiftStandInPasswordVerifier, ofUser name: String) {
        usersByName[name]?.verifier = verifier
    }

    /// Renames a user. As on Redshift, an MD5 password goes with the old name (it's salted with it), so the user can't
    /// sign in with a password until it's set again; a SHA-256 one is kept.
    public func renameUser(from old: String, to new: String) {
        guard var user = usersByName.removeValue(forKey: old) else { return }
        user.name = new
        if case .md5 = user.verifier { user.verifier = .disabled }
        usersByName[new] = user
    }

    public func dropUser(named name: String) {
        usersByName[name] = nil
    }

    /// The password of the PostgreSQL role behind a user the stand-in sets up itself (the seeded users, and those IAM
    /// credentials or identity-provider tokens make). It's worked out from the backend's own password, so every
    /// stand-in in front of one server agrees on it.
    public nonisolated func backendPassword(for user: String) -> String {
        Self.backendPassword(for: user, configuration: configuration)
    }

    static func backendPassword(for user: String, configuration: RedshiftStandInConfiguration) -> String {
        let key = Array(("redshift-stand-in|" + configuration.backend.password).utf8)
        return "rs-" + RedshiftStandInDigest.hex(RedshiftStandInDigest.hmacSHA256(key: key, Array(user.utf8))).prefix(40)
    }

    // MARK: Temporary credentials

    /// Keeps temporary database credentials the fake AWS endpoint issued, so the fronts take them until they expire.
    public func issue(_ credential: RedshiftStandInDatabaseCredential) {
        let date = now()
        credentials.removeAll { !$0.isValid(at: date) }
        credentials.append(credential)
    }

    /// The credentials still good for `signInUser` on `target`, newest first.
    func credentials(for signInUser: String, target: String, deployment: RedshiftDeployment) -> [RedshiftStandInDatabaseCredential] {
        let date = now()
        return credentials.reversed().filter { $0.signInUser == signInUser && $0.signsIn(to: target, deployment: deployment) && $0.isValid(at: date) }
    }

    /// Whether `signInUser` signs in with temporary credentials: its name is one they give ("IAM:…", "IAMA:…",
    /// "IAMR:…", "IAMTIP:…"), or some were issued for it.
    func signsInWithCredentials(_ signInUser: String) -> Bool {
        ["IAM:", "IAMA:", "IAMR:", "IAMTIP:"].contains { signInUser.hasPrefix($0) } || credentials.contains { $0.signInUser == signInUser }
    }

    /// Ends every temporary credential at once, as if each had expired (`redshift-standin` on SIGUSR2).
    public func expireCredentials() {
        let date = now()
        for index in credentials.indices where credentials[index].isValid(at: date) {
            credentials[index].expiration = date
        }
    }

    // MARK: Clusters and workgroups

    /// Whether the cluster or workgroup an endpoint names takes connections now, as the control plane says.
    public func admission(to endpoint: RedshiftStandInEndpoint) -> RedshiftStandInAdmission {
        controlPlane.admission(to: endpoint, at: now())
    }

    // MARK: Events

    /// Records an event and hands it to `events`.
    public func record(_ event: RedshiftStandInEvent) {
        recorded.append(event)
        eventSink.yield(event)
    }

    /// Every event so far, in order.
    public var recordedEvents: [RedshiftStandInEvent] { recorded }

    /// Ends `events`: the stand-in has stopped.
    func finishEvents() {
        eventSink.finish()
    }

    // MARK: Sessions

    /// Ends every session on a cluster or workgroup (its identifier or name), as a pause, a reboot or a resize does:
    /// each client is sent `reason` as a FATAL error first.
    public func endSessions(on target: String, reason: String) async {
        await sessionEnder?(target, reason)
    }

    /// Ends every session on every endpoint.
    public func endAllSessions(reason: String) async {
        await sessionEnder?(nil, reason)
    }

    /// What `endSessions` calls: the fronts' own, set as they start.
    func setSessionEnder(_ ender: @escaping @Sendable (_ target: String?, _ reason: String) async -> Void) {
        sessionEnder = ender
    }

    // MARK: The query log

    /// Starts a query's record and returns its ID, the number Redshift's messages give a query ("Query (1042) cancelled…").
    /// `label` is the session's query group when the query began (nil when it had none); `queryType` the statement's kind
    /// as SYS_QUERY_HISTORY names it (nil when it isn't known).
    public func beginQuery(session: Int32, user: String, database: String, text: String, deployment: RedshiftDeployment, label: String? = nil,
                           queryType: String? = nil) -> Int64 {
        nextQueryID += 1
        lastRevision += 1
        queries.append(RedshiftStandInQueryRecord(id: nextQueryID, session: session, user: user, database: database,
                                                  text: String(text.prefix(Self.queryTextLimit)), deployment: deployment, label: label,
                                                  queryType: queryType, startedAt: now(), revision: lastRevision))
        if queries.count > Self.queryLogLimit { queries.removeFirst(queries.count - Self.queryLogLimit) }
        return nextQueryID
    }

    /// Finishes a query's record: how it ended, and the rows it returned or changed.
    public func endQuery(_ id: Int64, status: RedshiftStandInQueryRecord.Status, rows: Int64? = nil, error: String? = nil) {
        guard let index = queries.lastIndex(where: { $0.id == id }) else { return }
        queries[index].status = status
        queries[index].endedAt = now()
        queries[index].rows = rows
        queries[index].error = error
        lastRevision += 1
        queries[index].revision = lastRevision
    }

    /// The queries so far, oldest first.
    public var queryLog: [RedshiftStandInQueryRecord] { queries }

    /// The queries that started or changed after `revision`, oldest first, and the latest revision: what a database's copy
    /// of the log still needs.
    public func queryLog(changedAfter revision: Int64) -> (records: [RedshiftStandInQueryRecord], revision: Int64) {
        (queries.filter { $0.revision > revision }, lastRevision)
    }
}

/// One query a session ran, as the query log keeps it.
public struct RedshiftStandInQueryRecord: Sendable, Hashable {
    public enum Status: String, Sendable, Hashable {
        case running, success, failed, canceled
    }

    public var id: Int64
    /// The session's process ID.
    public var session: Int32
    public var user: String
    public var database: String
    /// The client's text, passwords masked, up to `RedshiftStandInState.queryTextLimit` characters, as the client sent it:
    /// the views that show it cut it to their own lengths and escape newlines and backslashes as Redshift's do.
    public var text: String
    public var deployment: RedshiftDeployment
    /// The session's query group (`SET query_group TO …`) when the query began; nil when it had none, which Redshift's
    /// views show as "default".
    public var label: String?
    /// The statement's kind, as SYS_QUERY_HISTORY's query_type names it (SELECT, INSERT, UPDATE, DELETE, COPY, UNLOAD,
    /// CTAS, DDL, UTILITY, COMMAND, OTHER); nil when it isn't known.
    public var queryType: String?
    public var startedAt: Date
    public var endedAt: Date?
    public var status: Status = .running
    public var rows: Int64?
    public var error: String?
    /// Grows each time the record starts or changes, across the whole log.
    public var revision: Int64 = 0
}
