import Foundation

/// Carries whole wire-protocol messages to and from one server: a TCP (and TLS) connection, or an
/// in-process server. The client sends one request and reads its reply before sending the next,
/// so a transport never has two sends or two receives in flight at once.
///
/// Transports throw `DatabaseError` with a sentence that names the server (`.connection`, or
/// `.configuration` for a certificate the profile's settings refuse), or `CancellationError`.
public protocol MongoTransport: AnyObject, Sendable {
    /// Sends one whole message.
    func send(_ message: [UInt8]) async throws
    /// Receives one whole message: its 4-byte length, then the rest. Throws when the length is
    /// under 16 bytes or over `maxSize`.
    func receive(maxSize: Int) async throws -> [UInt8]
    /// Closes the connection at once, without a graceful TLS shutdown, so the server notices and
    /// stops what it's running for it. Sends and receives in flight fail. Safe to call more than
    /// once, from any thread.
    func close()
    /// The negotiated TLS version ("TLS 1.3"), or nil without TLS.
    var tlsVersion: String? { get }
}

/// Opens transports: `NetworkTransportFactory` for real servers, `InMemoryTransportFactory` for a
/// server in the app's own process.
public protocol MongoTransportFactory: Sendable {
    func connect(to address: HostAddress, options: TransportOptions) async throws -> any MongoTransport
}

/// How to open one connection.
public struct TransportOptions: Sendable {
    /// Nil means no limit.
    public var connectTimeout: Duration?
    /// Nil means a plain TCP connection.
    public var tls: TLSOptions?
    /// A proxy to connect through, or nil to connect directly.
    public var proxy: ProxyOptions?
    /// Set for connections through an SSH tunnel: the TCP connection goes to the tunnel's local port instead of the
    /// address, from the source port the tunnel expects. TLS still sends and checks the address's own host name, and
    /// errors still name the address.
    var localForward: LocalForward?

    public init(connectTimeout: Duration? = nil, tls: TLSOptions? = nil, proxy: ProxyOptions? = nil) {
        self.connectTimeout = connectTimeout
        self.tls = tls
        self.proxy = proxy
    }
}

/// Where an SSH tunnel takes one connection on this Mac: its listener's port on 127.0.0.1, and the port the
/// connection must come from, which is how the tunnel tells this connection from any other program's.
struct LocalForward: Hashable, Sendable {
    var listenerPort: UInt16
    var sourcePort: UInt16
}

/// A connection's TLS settings, with the CA certificate already read and the client certificate
/// already opened, so each connection reuses them.
public struct TLSOptions: Sendable {
    /// Skips every certificate check.
    public var allowsInvalidCertificates: Bool
    /// Accepts a trusted certificate issued for another host name.
    public var allowsInvalidHostnames: Bool
    /// The only certificate authorities to trust, or nil for the system's.
    let trustedCertificates: CertificateList?
    /// The certificate and key presented to the server, if any.
    let clientIdentity: ClientIdentity?

    /// Reads the profile's CA certificate and opens the client certificate (when the profile uses
    /// one) with its password. Throws `DatabaseError.configuration` when either can't be read.
    public init(settings: TLSSettings, secrets: ConnectionSecrets) throws(DatabaseError) {
        allowsInvalidCertificates = settings.allowsInvalidCertificates
        allowsInvalidHostnames = settings.allowsInvalidHostnames
        if let ca = settings.caCertificate {
            trustedCertificates = try CertificateList(pem: ca.pem, fileName: ca.fileName)
        } else {
            trustedCertificates = nil
        }
        if settings.usesClientCertificate {
            guard let data = secrets.clientCertificate, !data.isEmpty else {
                throw .configuration(message: "The connection uses a client certificate, but none was chosen. Choose its .p12 file in the TLS settings.")
            }
            clientIdentity = try ClientIdentity(pkcs12: data, password: secrets.clientCertificatePassword ?? "")
        } else {
            clientIdentity = nil
        }
    }

    /// A summary of the client certificate's subject (usually its common name), if there is one.
    public var clientCertificateSubject: String? { clientIdentity?.subjectSummary }
}
