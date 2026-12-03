import Foundation
import Network

/// A proxy to open connections through, with its password already read: SOCKS5, or an HTTP proxy's CONNECT, both
/// through Network.framework's own proxy support. The proxy looks up the target's host name itself, so a host only
/// the proxy's network knows still works. Connections never fall back to going direct when the proxy fails.
///
/// Printing or dumping it never shows the password.
public struct ProxyOptions: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var kind: ProxySettings.Kind
    public var host: String
    public var port: Int
    /// Empty when the proxy doesn't ask for credentials.
    public var username: String
    private var password: String

    /// SOCKS5 sends the user name and password with a one-byte length each (RFC 1929).
    static let socksCredentialLimit = 255

    /// The profile's proxy, with `secrets.proxyPassword` when it has a user name. Throws
    /// `DatabaseError.configuration` for a missing host or password, or a port out of range.
    public init(settings: ProxySettings, secrets: ConnectionSecrets) throws(DatabaseError) {
        let host = settings.host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { throw .configuration(message: "Enter the proxy’s host name, or turn the proxy off.") }
        guard (1...65_535).contains(settings.port) else {
            throw .configuration(message: "\(settings.port) isn’t a valid port for the proxy \(host). Use a number from 1 to 65535.")
        }
        var password = ""
        if !settings.username.isEmpty {
            guard let secret = secrets.proxyPassword, !secret.isEmpty else {
                throw .configuration(message: "Enter the password for the proxy’s user \(settings.username).")
            }
            if settings.kind == .socks5, settings.username.utf8.count > Self.socksCredentialLimit || secret.utf8.count > Self.socksCredentialLimit {
                throw .configuration(message: "A SOCKS5 proxy takes a user name and password of at most \(Self.socksCredentialLimit) bytes each.")
            }
            password = secret
        }
        kind = settings.kind
        self.host = host
        port = settings.port
        username = settings.username
        self.password = password
    }

    /// The password, for a handshake PuggleDB makes itself (`SOCKS5Handshake`); never printed.
    var handshakePassword: String { password }

    /// "the SOCKS5 proxy proxy.example.com:1080", for error messages.
    var displayName: String {
        let address = HostAddress(host: host, port: port).displayString
        return kind == .socks5 ? "the SOCKS5 proxy \(address)" : "the HTTP proxy \(address)"
    }

    /// Routes connections made with `parameters` through the proxy, in a privacy context of their own.
    func apply(to parameters: NWParameters) {
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? .any)
        var configuration = kind == .socks5
            ? ProxyConfiguration(socksv5Proxy: endpoint)
            : ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        configuration.allowFailover = false
        if !username.isEmpty {
            configuration.applyCredential(username: username, password: password)
        }
        let context = NWParameters.PrivacyContext(description: "PuggleDB proxy")
        context.proxyConfigurations = [configuration]
        parameters.setPrivacyContext(context)
    }

    public var description: String {
        let credentials = username.isEmpty ? "" : ", username: \(username), password: \(ConnectionString.redactionMark)"
        return "ProxyOptions(\(kind.rawValue), \(HostAddress(host: host, port: port).displayString)\(credentials))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}
