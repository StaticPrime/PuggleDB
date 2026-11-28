import Foundation

/// The Kerberos service a GSSAPI sign-in asks a ticket for: `mongodb@db.example.com`, or with a realm given,
/// `mongodb/db.example.com@EXAMPLE.COM`.
struct KerberosServicePrincipal: Hashable, Sendable, CustomStringConvertible {
    var service: String
    var host: String
    /// Nil lets Kerberos find the realm for the host.
    var realm: String?

    /// The principal as Kerberos tools write it.
    var description: String {
        realm.map { "\(service)/\(host)@\($0)" } ?? "\(service)/\(host)"
    }
}

/// GSSAPI's settings, from the profile's mechanism properties.
struct KerberosSettings: Hashable, Sendable {
    var serviceName = Authentication.defaultServiceName
    var serviceRealm: String?
    var canonicalization = HostNameCanonicalization.none
    /// A host name for the service principal instead of the server's.
    var serviceHost: String?

    init(serviceName: String = Authentication.defaultServiceName, serviceRealm: String? = nil, canonicalization: HostNameCanonicalization = .none,
         serviceHost: String? = nil) {
        self.serviceName = serviceName
        self.serviceRealm = serviceRealm
        self.canonicalization = canonicalization
        self.serviceHost = serviceHost
    }

    /// Reads `SERVICE_NAME`, `SERVICE_REALM`, `CANONICALIZE_HOST_NAME` and `SERVICE_HOST`; values were checked by
    /// `Authentication.propertyProblem`, and an unreadable canonicalization falls back to none.
    init(_ properties: [String: String]) {
        func value(_ name: String) -> String? { properties[name].flatMap { $0.isEmpty ? nil : $0 } }
        serviceName = value(Authentication.Property.serviceName) ?? Authentication.defaultServiceName
        serviceRealm = value(Authentication.Property.serviceRealm)
        canonicalization = value(Authentication.Property.canonicalizeHostName).flatMap(HostNameCanonicalization.init(propertyValue:)) ?? .none
        serviceHost = value(Authentication.Property.serviceHost)
    }

    /// The service principal for a server: `SERVICE_HOST` when it's set (as given), else the server's host, made
    /// canonical when `CANONICALIZE_HOST_NAME` asks.
    func servicePrincipal(forHost host: String, canonicalizer: any HostCanonicalizing) async -> KerberosServicePrincipal {
        let principalHost: String
        if let serviceHost {
            principalHost = serviceHost
        } else {
            principalHost = await canonicalizer.canonicalize(host, mode: canonicalization)
        }
        return KerberosServicePrincipal(service: serviceName, host: principalHost, realm: serviceRealm)
    }
}

/// Why Kerberos couldn't go on: a GSS major and minor status and the system's words for them. Kerberos's messages
/// name principals and realms, never a password or a key.
struct KerberosError: Error, Hashable, Sendable {
    enum Operation: Hashable, Sendable {
        /// Reading the user principal.
        case userName
        /// Reading the service principal.
        case serviceName
        /// Finding the user's ticket.
        case credentials
        /// Building the security context with the server.
        case context
        /// Wrapping or unwrapping the last messages.
        case message
    }

    var operation: Operation
    var major: UInt32
    var minor: UInt32
    /// What GSS says about the statuses, for the cases without a sentence of their own.
    var detail: String

    // The GSS routine errors (RFC 2744), in the major status's second byte.
    static let noCredentials: UInt32 = 7 << 16
    static let credentialsExpired: UInt32 = 11 << 16
    static let badSignature: UInt32 = 6 << 16
    static let defectiveToken: UInt32 = 9 << 16
    static let badName: UInt32 = 2 << 16
    static let badNameType: UInt32 = 3 << 16
    // Kerberos's own errors, in the minor status (the krb5 error table, which starts at -1765328384).
    static let principalUnknown = krb5(7)
    static let ticketExpired = krb5(32)
    static let clockSkew = krb5(37)
    static let integrityFailed = krb5(41)
    static let credentialCacheNotFound = krb5(141)
    static let realmUnknown = krb5(154)
    static let kdcUnreachable = krb5(156)
    static let credentialCacheFileMissing = krb5(195)

    private static func krb5(_ offset: Int32) -> UInt32 {
        UInt32(bitPattern: -1_765_328_384 + offset)
    }

    var routineError: UInt32 { major & (0xFF << 16) }

    /// A sentence for the person: what went wrong and what to do, naming the user and service principals.
    func message(user: String, service: KerberosServicePrincipal) -> String {
        switch (routineError, minor) {
        case (Self.credentialsExpired, _), (_, Self.ticketExpired):
            return "The Kerberos ticket for \(user) has expired: sign in again with Ticket Viewer or kinit."
        case (Self.noCredentials, _), (_, Self.credentialCacheNotFound), (_, Self.credentialCacheFileMissing):
            return "No Kerberos ticket for \(user): sign in with Ticket Viewer or kinit first."
        case (_, Self.principalUnknown):
            return "Kerberos doesn’t know the service \(service). Check the service name and host, or set CANONICALIZE_HOST_NAME."
        case (_, Self.kdcUnreachable), (_, Self.realmUnknown):
            return "Couldn’t reach a Kerberos server for \(user)’s realm. Check the network, and the realm in the user principal."
        case (_, Self.clockSkew):
            return "This Mac’s clock is too far from the Kerberos server’s. Set the date and time automatically, then try again."
        case (Self.badSignature, _), (Self.defectiveToken, _), (_, Self.integrityFailed):
            return "The server couldn’t prove it’s \(service), so PuggleDB stopped signing in."
        case (Self.badName, _) where operation == .userName, (Self.badNameType, _) where operation == .userName:
            return "“\(user)” isn’t a Kerberos principal. Write it as user@REALM."
        case (Self.badName, _), (Self.badNameType, _):
            return "Kerberos couldn’t read the service principal \(service). Check SERVICE_NAME, SERVICE_HOST and SERVICE_REALM."
        default:
            let detail = detail.isEmpty ? "status \(major), \(minor)" : detail
            return "Kerberos couldn’t sign in \(user) to \(service): \(detail)."
        }
    }
}

/// One Kerberos security context between the user and the service, as GSSAPI sign-in steps through it. The system's
/// (`SystemKerberos`) runs GSS.framework; tests use a scripted one. Calls may block on the network (asking the Kerberos
/// server for a service ticket), so they run off the caller's thread, one after another.
protocol KerberosContext: AnyObject, Sendable {
    /// The next token for the server: the first with no server token, then one answering each of the server's,
    /// until `isComplete`. Asks for mutual authentication, so a complete context has checked the server too.
    func step(_ serverToken: [UInt8]?) throws(KerberosError) -> [UInt8]
    var isComplete: Bool { get }
    /// The server's wrapped message, unwrapped and checked.
    func unwrap(_ message: [UInt8]) throws(KerberosError) -> [UInt8]
    /// A message wrapped with integrity protection only, as RFC 4752 asks for the security layer reply.
    func wrap(_ message: [UInt8]) throws(KerberosError) -> [UInt8]
}

/// Makes Kerberos contexts for a user principal and a service.
protocol KerberosClient: Sendable {
    /// A context using the user's ticket from the Mac's Kerberos sign-in (Ticket Viewer, or kinit).
    func context(user: String, service: KerberosServicePrincipal) throws(KerberosError) -> any KerberosContext
}

/// The client side of GSSAPI sign-in (RFC 4752) as MongoDB runs it over `saslStart` and `saslContinue`: Kerberos
/// tokens until the context is complete, then the security layer step. The server sends 4 bytes wrapped: the security
/// layers it offers and its largest message. The client answers, wrapped with integrity only, that it takes no
/// security layer (1), can receive 0 bytes through one, and authorizes as the user principal.
///
/// `@unchecked Sendable`: one sign-in uses it, one step after another, each on whichever thread runs the blocking
/// Kerberos call.
final class KerberosConversation: @unchecked Sendable {
    enum Failure: Error, Hashable, Sendable {
        case kerberos(KerberosError)
        /// The unwrapped security layer offer isn't 4 bytes.
        case malformedSecurityLayer
        /// The server doesn't offer to go without a security layer, which PuggleDB never uses (TLS protects the
        /// connection).
        case securityLayerRequired
        /// The server sent more than the conversation has steps for.
        case unexpectedMessage
    }

    /// RFC 4752's bit for "no security layer".
    static let noSecurityLayer: UInt8 = 1

    private enum Stage {
        case establishing
        case securityLayer
        case finished
    }

    private let context: any KerberosContext
    private let authorizationID: String
    private var stage = Stage.establishing

    init(context: any KerberosContext, authorizationID: String) {
        self.context = context
        self.authorizationID = authorizationID
    }

    /// The context's first token, for `saslStart`.
    func start() throws(Failure) -> [UInt8] {
        let token = try kerberos { () throws(KerberosError) in try context.step(nil) }
        if context.isComplete { stage = .securityLayer }
        return token
    }

    /// The answer to the server's next message, for `saslContinue`.
    func respond(to serverMessage: [UInt8]) throws(Failure) -> [UInt8] {
        switch stage {
        case .establishing:
            let token = try kerberos { () throws(KerberosError) in try context.step(serverMessage) }
            if context.isComplete { stage = .securityLayer }
            return token
        case .securityLayer:
            let offer = try kerberos { () throws(KerberosError) in try context.unwrap(serverMessage) }
            guard offer.count == 4 else { throw .malformedSecurityLayer }
            guard offer[0] & Self.noSecurityLayer != 0 else { throw .securityLayerRequired }
            let reply = [Self.noSecurityLayer, 0, 0, 0] + Array(authorizationID.utf8)
            let wrapped = try kerberos { () throws(KerberosError) in try context.wrap(reply) }
            stage = .finished
            return wrapped
        case .finished:
            throw .unexpectedMessage
        }
    }

    /// The server has proved who it is and the security layer is settled, so the server may say it's done.
    var isFinished: Bool { stage == .finished }

    private func kerberos<T>(_ body: () throws(KerberosError) -> T) throws(Failure) -> T {
        do {
            return try body()
        } catch {
            throw .kerberos(error)
        }
    }
}

/// Runs a blocking call (Kerberos, DNS) on a thread of its own instead of one of Swift's few shared ones, so a slow
/// Kerberos server or DNS lookup doesn't hold up other work.
enum BlockingWork {
    private static let queue = DispatchQueue(label: "PuggleDB.blocking", qos: .userInitiated, attributes: .concurrent)

    static func run<T: Sendable, E: Error>(_ body: @escaping @Sendable () throws(E) -> T) async throws(E) -> T {
        let result: Result<T, E> = await withCheckedContinuation { continuation in
            queue.async {
                do throws(E) {
                    continuation.resume(returning: .success(try body()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        return try result.get()
    }
}
