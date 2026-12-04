import Foundation

/// How a session’s connections sign in: what LOGIN7 carries, and what follows it.
enum TDSSignInMethod: Sendable {
    /// A SQL Server login and its password.
    case sqlLogin(user: String, password: String)
    /// A Windows account with NTLM.
    case ntlm(NTLM.Credentials)
    /// Kerberos with the Mac’s ticket for `principal`, or its default ticket.
    case kerberos(principal: String?)
    /// Microsoft Entra ID’s access token.
    case entra(TDSEntraSignIn)

    /// The account, for steps: "sa", "CONTOSO\alice", "alice@CONTOSO.COM".
    var account: String {
        switch self {
        case .sqlLogin(let user, _): user
        case .ntlm(let credentials): credentials.domain.isEmpty ? credentials.user : credentials.domain + "\\" + credentials.user
        case .kerberos(let principal): principal ?? "this Mac’s Kerberos ticket"
        case .entra(let entra):
            switch entra.flow {
            case .interactive(let hint): hint.flatMap { $0.isEmpty ? nil : $0 } ?? "your Microsoft Entra ID account"
            case .servicePrincipal(let clientID, _, _): clientID
            case .deviceCode, .accessToken: "your Microsoft Entra ID account"
            }
        }
    }

    /// How it signs in, after the account in a step: " with NTLM".
    var means: String {
        switch self {
        case .sqlLogin: ""
        case .ntlm: " with NTLM"
        case .kerberos: " with Kerberos"
        case .entra(let entra): " with " + entra.description
        }
    }

    /// Whether the server can be asked to change the password while signing in.
    var isSQLLogin: Bool {
        if case .sqlLogin = self { true } else { false }
    }
}

/// Where a connection goes: the server the profile names, its failover partner, or a server another one routed the
/// connection to.
struct TDSTarget: Hashable, Sendable, CustomStringConvertible {
    var host: String
    /// Nil: the SQL Server Browser’s port for `instance`, else 1433.
    var port: Int?
    var instance: String?
    /// The server that routed the connection here (Azure’s gateway, an availability group’s listener).
    var routedFrom: String?

    /// "db.example.com:1433", "db.example.com\SQLEXPRESS".
    var description: String {
        if let port { return HostAddress(host: host, port: port).displayString }
        if let instance { return host + "\\" + instance }
        return HostAddress(host: host, port: SQLServerProfile.defaultPort).displayString
    }

    /// A server as SQL Server writes one (`host`, `host,port`, `host\instance`, with `tcp:` allowed), as the Failover
    /// Partner keyword gives it; nil when it can’t be read.
    init?(server text: String) {
        guard let (host, port, instance) = try? SQLServerSettingsInterpreter.serverValue(text, keyword: "Failover Partner") else { return nil }
        self.init(host: host, port: port, instance: instance)
    }

    init(host: String, port: Int?, instance: String?, routedFrom: String? = nil) {
        self.host = host
        self.port = port
        self.instance = instance
        self.routedFrom = routedFrom
    }
}

/// What a factory uses beside the network streams: Kerberos, host names, the SQL Server Browser, address lookups and
/// Azure’s retry delays. Tests replace them.
struct TDSConnectServices: Sendable {
    var kerberos: any TDSKerberosProvider = TDSSystemKerberos()
    var canonicalizer: any HostCanonicalizing = SystemHostCanonicalizer()
    var browserPort = TDSBrowser.defaultPort
    var browserAnswerTimeout = TDSBrowser.answerTimeout
    /// A host’s addresses, for MultiSubnetFailover.
    var resolve: @Sendable (String) async throws -> [String] = { try await TDSAddresses.resolve($0) }
    /// How long to wait before each new try after a transient error on Azure: 5, 10, 20 and 40 seconds.
    var retryDelays: [Duration] = [.seconds(5), .seconds(10), .seconds(20), .seconds(40)]
}

/// A refused or broken sign-in, with the server’s errors, before it becomes the sentence the person sees: the factory
/// looks at the numbers to retry Azure’s transient errors and to try a failover partner.
struct TDSSignInRefusal: Error {
    /// The server’s errors (none when the connection broke).
    var errors: [TDSServerMessage]
    /// What the person sees.
    var error: any Error
    /// For an error worth trying again on Azure: what to say while waiting, the shortest wait, and how many tries.
    var transient: Transient?

    struct Transient: Sendable {
        var reason: String
        var minimumDelay: Duration
        var maxRetries: Int
    }

    /// Errors that mean the account can’t sign in, where a failover partner wouldn’t help.
    static let accountErrors: Set<Int> = [18456, 18452, 18470, 18486, 18487, 18488, 1346]

    /// Whether the server refused the account itself.
    var isAccountRefusal: Bool { errors.contains { Self.accountErrors.contains($0.number) } }

    /// Errors that mean the server has no room for another connection: its limit of user connections (17809), a logon
    /// trigger counting the login’s connections (17892), and Azure SQL Database’s limits of sessions and workers (10928,
    /// 10929).
    static let noRoomErrors: Set<Int> = [17809, 17892, 10928, 10929]

    /// Azure SQL’s transient errors on connecting (Microsoft’s retry guidance): resuming, failing over, throttled or busy.
    static func transient(_ errors: [TDSServerMessage]) -> Transient? {
        for error in errors {
            switch error.number {
            case 40613:
                return Transient(reason: "Azure is resuming the database or moving it (error 40613).", minimumDelay: .zero, maxRetries: 4)
            case 40501:
                return Transient(reason: "Azure is busy (error 40501).", minimumDelay: .seconds(10), maxRetries: 4)
            case 40197, 40540, 40020, 40143, 40166:
                return Transient(reason: "Azure had a passing problem (error \(error.number)).", minimumDelay: .zero, maxRetries: 4)
            case 49918, 49919, 49920, 10928, 10929:
                return Transient(reason: "Azure is short of resources for the database (error \(error.number)).", minimumDelay: .zero, maxRetries: 4)
            case 4221, 42109:
                return Transient(reason: "The database is still starting (error \(error.number)).", minimumDelay: .zero, maxRetries: 4)
            case 4060:
                return Transient(reason: "The database couldn’t be opened (error 4060), which on Azure can be a failover.", minimumDelay: .zero, maxRetries: 1)
            default:
                continue
            }
        }
        return nil
    }
}

/// What signing in on one stream came to.
enum TDSSignInResult: Sendable {
    case connected(TDSClientConnection)
    /// The server sent the connection on (Azure’s gateway redirect, read-only routing): close this one and sign in there.
    case routed(host: String, port: Int, database: String?)
}

/// A SQL Server login whose password has expired or must be changed before it can sign in. Connect again with
/// `SQLServerConnector.connect(_:secrets:changingPasswordTo:)` and a new password.
public struct SQLServerPasswordChangeRequired: LocalizedError, Hashable, Sendable {
    /// The login.
    public var user: String
    /// The server, as "host:port".
    public var server: String
    /// True when the password has expired; false when it must be changed before its first use.
    public var hasExpired: Bool

    public init(user: String, server: String, hasExpired: Bool) {
        self.user = user
        self.server = server
        self.hasExpired = hasExpired
    }

    public var errorDescription: String? {
        hasExpired
            ? "The password for \(user) on \(server) has expired. Choose a new password to sign in."
            : "The password for \(user) on \(server) must be changed before it can sign in. Choose a new password."
    }
}
