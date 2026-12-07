import Foundation

/// Connects to MongoDB servers: tests a connection's settings, or opens a live session with them.
///
/// `MongoClientConnector` is the real one (it talks to servers over the network, or to the in-memory sample server
/// through `InMemoryTransportFactory`).
public protocol MongoConnector: Sendable {
    /// Connects with settings that may not be saved yet, reports each step as it goes (`progress`), and disconnects.
    /// Throws the first step's failure, after reporting it. Cancelling the task stops the attempt.
    func test(_ request: ConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> ConnectionTestResult

    /// A live session. Throws `DatabaseError` when the servers can't be reached or refuse the credentials; cancelling
    /// the task stops the attempt.
    func connect(_ request: ConnectionRequest) async throws -> any MongoSession
}

/// A connection's settings plus the secrets it needs, for one connect or test. Never logged.
public struct ConnectionRequest: Sendable {
    public var profile: ConnectionProfile
    public var secrets: ConnectionSecrets

    public init(profile: ConnectionProfile, secrets: ConnectionSecrets) {
        self.profile = profile
        self.secrets = secrets
    }
}

/// The secrets a connection uses, from the keychain (or the connection editor, for an unsaved connection). Printing or
/// dumping it shows `****` instead of the values.
public struct ConnectionSecrets: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The password for SCRAM or LDAP authentication.
    public var password: String?
    /// The client certificate and its private key, as a PKCS #12 (.p12) file's bytes, for TLS client authentication
    /// and X.509 authentication.
    public var clientCertificate: Data?
    /// The password that opens `clientCertificate`.
    public var clientCertificatePassword: String?
    /// The SSH server's password.
    public var sshPassword: String?
    /// The SSH private key file's bytes.
    public var sshPrivateKey: Data?
    /// The passphrase that opens `sshPrivateKey`.
    public var sshPrivateKeyPassphrase: String?
    /// The proxy's password.
    public var proxyPassword: String?
    /// An AWS session token, for temporary AWS credentials.
    public var awsSessionToken: String?
    /// The password Redis sentinels ask for (the primary's own is `password`).
    public var sentinelPassword: String?
    /// A client secret: a Microsoft Entra ID service principal’s, for SQL Server and Azure SQL Database, or a Snowflake
    /// connection’s OAuth client’s.
    public var clientSecret: String?
    /// An AWS secret access key, for an Amazon Aurora MySQL or Amazon Redshift connection’s AWS settings (with
    /// `awsSessionToken` for temporary keys). MongoDB and PostgreSQL keep theirs as `password`.
    public var awsSecretAccessKey: String?
    /// The private key a key-pair sign-in signs with (a Snowflake user’s RSA key), as the key file’s bytes: PEM, PKCS #8
    /// (encrypted or not) or PKCS #1.
    public var privateKey: Data?
    /// The passphrase that opens `privateKey` when it’s encrypted.
    public var privateKeyPassphrase: String?
    /// A programmatic access token, signed in with in place of a password (Snowflake’s).
    public var programmaticAccessToken: String?
    /// The token a server gave to skip the second factor of a password sign-in with MFA for a while (Snowflake’s MFA token).
    public var mfaToken: String?
    /// The token a server gave to skip the browser on the next single sign-on (Snowflake’s ID token).
    public var idToken: String?
    /// An OAuth refresh token, for a new access token without signing in again.
    public var oauthRefreshToken: String?

    public init(password: String? = nil, clientCertificate: Data? = nil, clientCertificatePassword: String? = nil, sshPassword: String? = nil,
                sshPrivateKey: Data? = nil, sshPrivateKeyPassphrase: String? = nil, proxyPassword: String? = nil, awsSessionToken: String? = nil,
                sentinelPassword: String? = nil, clientSecret: String? = nil, awsSecretAccessKey: String? = nil, privateKey: Data? = nil,
                privateKeyPassphrase: String? = nil, programmaticAccessToken: String? = nil, mfaToken: String? = nil, idToken: String? = nil,
                oauthRefreshToken: String? = nil) {
        self.password = password
        self.clientCertificate = clientCertificate
        self.clientCertificatePassword = clientCertificatePassword
        self.sshPassword = sshPassword
        self.sshPrivateKey = sshPrivateKey
        self.sshPrivateKeyPassphrase = sshPrivateKeyPassphrase
        self.proxyPassword = proxyPassword
        self.awsSessionToken = awsSessionToken
        self.sentinelPassword = sentinelPassword
        self.clientSecret = clientSecret
        self.awsSecretAccessKey = awsSecretAccessKey
        self.privateKey = privateKey
        self.privateKeyPassphrase = privateKeyPassphrase
        self.programmaticAccessToken = programmaticAccessToken
        self.mfaToken = mfaToken
        self.idToken = idToken
        self.oauthRefreshToken = oauthRefreshToken
    }

    public var description: String {
        let mark = ConnectionString.redactionMark
        func shown(_ value: (some Any)?) -> String { value == nil ? "none" : mark }
        return "ConnectionSecrets(password: \(shown(password)), clientCertificate: \(shown(clientCertificate)), "
            + "clientCertificatePassword: \(shown(clientCertificatePassword)), sshPassword: \(shown(sshPassword)), "
            + "sshPrivateKey: \(shown(sshPrivateKey)), sshPrivateKeyPassphrase: \(shown(sshPrivateKeyPassphrase)), "
            + "proxyPassword: \(shown(proxyPassword)), awsSessionToken: \(shown(awsSessionToken)), sentinelPassword: \(shown(sentinelPassword)), "
            + "clientSecret: \(shown(clientSecret)), awsSecretAccessKey: \(shown(awsSecretAccessKey)), privateKey: \(shown(privateKey)), "
            + "privateKeyPassphrase: \(shown(privateKeyPassphrase)), programmaticAccessToken: \(shown(programmaticAccessToken)), "
            + "mfaToken: \(shown(mfaToken)), idToken: \(shown(idToken)), oauthRefreshToken: \(shown(oauthRefreshToken)))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// One step of Test Connection, as the connection editor lists it while the test runs.
public struct ConnectionTestStep: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable {
        /// Opening the SSH tunnel: connecting to the SSH server, checking its host key and signing in.
        case tunneling
        /// Looking up the SRV and TXT records of a `mongodb+srv` connection.
        case resolving
        /// Opening a connection to each server (TCP, then TLS when it's on).
        case connecting
        /// Signing in.
        case authenticating
        /// Finding the replica set's members, the primary, or the routers.
        case discovering
        /// Asking for the server's version (`buildInfo`).
        case serverVersion
        /// Listing the databases the user can see.
        case listingDatabases
        /// Finding the AWS keys a sign-in needs: the connection’s, from the keychain, or the environment’s.
        case awsCredentials
        /// Reading the user name and password from AWS Secrets Manager.
        case awsSecret
        /// Making the IAM token that signs in in place of a password.
        case iamToken
    }

    public enum Outcome: Hashable, Sendable {
        case running
        case succeeded
        case failed
        /// Not needed for these settings (resolving, for a host list; tunneling, without SSH).
        case skipped
    }

    public var kind: Kind
    public var outcome: Outcome
    /// What happened, in a sentence: "Connected to cluster0-shard-00-01.example.net:27017 with TLS 1.3".
    public var detail: String

    public init(kind: Kind, outcome: Outcome, detail: String) {
        self.kind = kind
        self.outcome = outcome
        self.detail = detail
    }

    public var id: Kind { kind }
}

/// What a successful Test Connection found.
public struct ConnectionTestResult: Hashable, Sendable {
    public var server: ServerSummary
    /// Database names, or nil when the user may not list them.
    public var databases: [String]?
    public var duration: Duration

    public init(server: ServerSummary, databases: [String]?, duration: Duration) {
        self.server = server
        self.databases = databases
        self.duration = duration
    }
}

/// What a session knows about the servers it's connected to.
public struct ServerSummary: Hashable, Sendable {
    public enum Topology: String, Hashable, Sendable {
        case standalone
        case replicaSet
        /// Routers (`mongos`) in front of a sharded cluster.
        case sharded
        case loadBalanced
    }

    /// The server's version, "8.0.4".
    public var version: String
    public var topology: Topology
    /// The replica set's name, for a replica set.
    public var replicaSetName: String?
    /// Every server: a replica set's members or the routers, as "host:port".
    public var hosts: [String]
    /// The primary, as "host:port", for a replica set that has one.
    public var primary: String?
    /// The highest wire version the server speaks, which decides what it can do.
    public var maxWireVersion: Int

    public init(version: String, topology: Topology, replicaSetName: String? = nil, hosts: [String], primary: String? = nil,
                maxWireVersion: Int) {
        self.version = version
        self.topology = topology
        self.replicaSetName = replicaSetName
        self.hosts = hosts
        self.primary = primary
        self.maxWireVersion = maxWireVersion
    }
}

/// A database in the connection tree, with its size when the server reports it.
public struct DatabaseInfo: Hashable, Sendable, Identifiable {
    public var name: String
    public var sizeOnDisk: Int64?
    public var isEmpty: Bool?

    public init(name: String, sizeOnDisk: Int64? = nil, isEmpty: Bool? = nil) {
        self.name = name
        self.sizeOnDisk = sizeOnDisk
        self.isEmpty = isEmpty
    }

    public var id: String { name }
}

/// A collection, view or time-series collection in the connection tree, with its `listCollections` entry.
public struct CollectionInfo: Hashable, Sendable, Identifiable {
    public var name: String
    public var kind: CollectionSummary.Kind
    /// Its options (validator, collation, capped size, a view's `viewOn` and `pipeline`, …).
    public var options: BSONDocument
    /// Read-only views and collections the server marks `readOnly`.
    public var isReadOnly: Bool

    public init(name: String, kind: CollectionSummary.Kind, options: BSONDocument = [:], isReadOnly: Bool = false) {
        self.name = name
        self.kind = kind
        self.options = options
        self.isReadOnly = isReadOnly
    }

    public var id: String { name }
    /// `system.*` collections: shown in their own folder.
    public var isSystem: Bool { name.hasPrefix("system.") }
    /// The files and chunks collections of a GridFS bucket (`<bucket>.files`, `<bucket>.chunks`).
    public var gridFSBucket: String? {
        for suffix in [".files", ".chunks"] where name.hasSuffix(suffix) && name.count > suffix.count {
            return String(name.dropLast(suffix.count))
        }
        return nil
    }
}

/// An index, as `listIndexes` gives it.
public struct IndexInfo: Hashable, Sendable, Identifiable {
    public var name: String
    /// The key pattern, in order: `{ lastName: 1, firstName: 1 }`, `{ location: "2dsphere" }`.
    public var keys: BSONDocument
    /// The whole entry: `unique`, `sparse`, `expireAfterSeconds`, `partialFilterExpression`, `hidden`, …
    public var document: BSONDocument

    public init(name: String, keys: BSONDocument, document: BSONDocument) {
        self.name = name
        self.keys = keys
        self.document = document
    }

    public var id: String { name }
}

/// How explain describes a query's plan.
public enum ExplainVerbosity: String, Hashable, Sendable, CaseIterable {
    case queryPlanner
    case executionStats
    case allPlansExecution
}

/// A live connection to a MongoDB deployment: what the connection tree, the collection tabs and the other tools use.
///
/// Every call can be cancelled: cancelling its task stops waiting for the reply and closes that connection, so the
/// server stops the operation. Writes are refused before anything is sent when the connection is read-only
/// (`DatabaseError.readOnly`).
public protocol MongoSession: AnyObject, Sendable {
    var profile: ConnectionProfile { get }
    var server: ServerSummary { get }

    // MARK: Browsing

    /// The databases the user can see, in the server's order. When listing is denied, the connection's default
    /// database (if any) alone.
    func databases() async throws -> [DatabaseInfo]
    /// The collections, views and time-series collections in a database, `system.*` included (`isSystem`), sorted by
    /// name.
    func collections(in database: String) async throws -> [CollectionInfo]
    func indexes(of namespace: CollectionNamespace) async throws -> [IndexInfo]

    // MARK: Reading

    /// One page of a query's results. An empty window returns an empty page without asking the server.
    func page(of namespace: CollectionNamespace, spec: QuerySpec, window: PageWindow) async throws -> DocumentPage
    /// How many documents the query matches, within its skip and limit.
    func count(of namespace: CollectionNamespace, spec: QuerySpec) async throws -> Int
    /// The query's plan (the `explain` command's reply).
    func explain(_ namespace: CollectionNamespace, spec: QuerySpec, verbosity: ExplainVerbosity) async throws -> BSONDocument
    /// Up to `limit` documents of an aggregation pipeline's results.
    func aggregate(_ namespace: CollectionNamespace, pipeline: [BSONDocument], limit: Int) async throws -> [BSONDocument]
    /// One page of an aggregation's results: the pipeline with `$skip` and `$limit` for the window. A pipeline that
    /// writes (ending in `$out` or `$merge`) runs once, whole, and gives an empty page; it's refused on a read-only
    /// connection.
    func aggregatePage(_ namespace: CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions, window: PageWindow) async throws -> DocumentPage
    /// How many documents a pipeline gives (the pipeline with `$count` added). A pipeline that writes has none.
    func aggregateCount(_ namespace: CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions) async throws -> Int
    /// The plan of an aggregation (the `explain` command's reply).
    func explainAggregate(_ namespace: CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions, verbosity: ExplainVerbosity) async throws -> BSONDocument

    // MARK: Writing documents

    func insert(_ documents: RawDocumentBatch, into namespace: CollectionNamespace, options: WriteOptions) async throws -> WriteResult
    /// Replacements, operator updates and pipeline updates.
    func update(_ statements: [UpdateStatement], in namespace: CollectionNamespace, options: WriteOptions) async throws -> WriteResult
    func delete(_ statements: [DeleteStatement], in namespace: CollectionNamespace, options: WriteOptions) async throws -> WriteResult

    // MARK: Writing collections, databases and indexes

    /// `options` as `listCollections` gives them: a validator, collation, capped size, time-series settings, or a
    /// view's `viewOn` and `pipeline`.
    func createCollection(_ namespace: CollectionNamespace, options: BSONDocument) async throws
    /// A collection that's already gone counts as dropped.
    func dropCollection(_ namespace: CollectionNamespace) async throws
    func renameCollection(_ namespace: CollectionNamespace, to newName: String, dropTarget: Bool) async throws
    func dropDatabase(_ database: String) async throws
    /// Each index is a `{ key, name, … }` document, as `listIndexes` gives it.
    func createIndexes(_ indexes: [BSONDocument], on namespace: CollectionNamespace) async throws
    /// An index that's already gone counts as dropped.
    func dropIndexes(_ names: [String], on namespace: CollectionNamespace) async throws

    // MARK: Anything else

    /// Runs a command on a database and returns its reply. A reply with `ok: 0` throws `DatabaseError.server`.
    /// Writes are refused for a read-only connection only when `command` is a known write command.
    func runCommand(_ command: BSONDocument, on database: String) async throws -> BSONDocument

    /// Closes every connection; operations still running end with `CancellationError`. Calling it again does nothing.
    func disconnect() async

    // MARK: Cursors

    /// Runs a command that opens a cursor (find, aggregate, listCollections, listIndexes…) and returns its first batch;
    /// the rest comes through the cursor, from the same server, until it's exhausted or closed.
    ///
    /// Reads follow the profile's read preference. An aggregation that writes (`$out` or `$merge`) goes to the primary,
    /// isn't retried, and is refused on a read-only connection. Cursors left open are killed when the session
    /// disconnects.
    func openCursor(_ command: BSONDocument, on database: String) async throws -> MongoCursor
}

/// A server that lives in the app's own process: the sample server the self-test and screenshots use, or a scripted one
/// in tests. `InMemoryTransportFactory` connects `MongoClientConnector` to one, so everything above the network (the
/// wire protocol, the handshake, authentication, cursors, commands) runs exactly as it does against a real server.
public protocol MongoCommandHandler: Sendable {
    /// Answers one command: the OP_MSG body with any document sequences already folded into it as arrays (`documents`
    /// for insert, `updates` for update, `deletes` for delete), and `$db` naming the database. The reply is the
    /// reply's body, `{ ok: 1, … }` or `{ ok: 0, errmsg, code, codeName }`.
    func handle(_ command: BSONDocument) async -> BSONDocument
}
