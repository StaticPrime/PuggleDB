import Foundation
import Network
import Security
@testable import PuggleDBKit

/// TLS sessions for the suites that check that no connection takes over another’s trust. Network.framework uses each TLS
/// 1.2 session it keeps once, so those suites leave a new one before each connection they check: one connection, which the
/// server answers (the session comes at the end of the handshake, sometimes after the connection is ready).
enum TLSSessionSupport {
    /// The newest TLS version each test’s server takes: sessions are handed out under 1.2, and Network.framework resumes
    /// none under 1.3.
    static let versions: [tls_protocol_version_t] = [.TLSv12, .TLSv13]

    /// "TLS 1.2", as sessions and Test Connection name a version.
    static func name(_ version: tls_protocol_version_t) -> String {
        version == .TLSv12 ? "TLS 1.2" : "TLS 1.3"
    }

    static let untrusted = "The server’s certificate isn’t trusted: it isn’t signed by a certificate authority this Mac trusts. Add the server’s CA certificate in the TLS settings."
    static let otherAuthority = "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings."

    /// The second line’s refusal of a connection to localhost that came up without its check.
    static func unchecked(port: UInt16) -> String {
        "The secure connection to localhost:\(port) was made without checking the server’s certificate, which the connection’s settings ask for, so PuggleDB closed it."
    }

    /// TLS as a connection PuggleDB’s clients didn’t make could do it: it keeps sessions and takes any certificate.
    static func tlsKeepingSessions() -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_tls_server_name(security, "localhost")
        sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, DispatchQueue(label: "TLSSessionSupport"))
        return tls
    }

    /// TCP as PuggleDB’s clients set it up for a connect timeout of 30 seconds: Network.framework keeps the sessions of
    /// connections with other TCP settings apart.
    static func tcp() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = NetworkTransport.keepaliveIdleSeconds
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 6
        tcp.connectionTimeout = 30
        return tcp
    }

    /// Leaves a TLS session for localhost and `port`, by a connection with TLS from the first byte, or one with
    /// `parameters`. The next connection PuggleDB makes there resumes it under TLS 1.2, though it asks for no resumption
    /// itself.
    static func leaveSession(port: UInt16, _ parameters: NWParameters = NWParameters(tls: tlsKeepingSessions(), tcp: tcp())) async throws {
        let connection = NWConnection(host: "localhost", port: NWEndpoint.Port(rawValue: port) ?? .any, using: parameters)
        try await NetworkTransport.start(connection, queue: DispatchQueue(label: "TLSSessionSupport.connection"), timeout: .seconds(30))
        // The session comes with the end of the handshake, which a first byte waits for.
        connection.send(content: Data([0]), completion: .contentProcessed { _ in })
        try await Task.sleep(for: .milliseconds(200))
        connection.forceCancel()
    }
}
