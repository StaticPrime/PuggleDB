import Foundation

/// Why a connection string didn't parse. Messages never quote the username or password;
/// they may quote a host, database or option, which can't hold credentials once
/// the user info is split off. They never quote a port: with the `@host` missing,
/// `user:password` reads as a host and port.
public enum ConnectionStringError: Error, Hashable, Sendable, LocalizedError {
    case empty
    case invalidScheme
    case missingHost
    case emptyHost
    /// The host as typed, never its port. Empty when nothing comes before the colon.
    case invalidHost(String)
    /// The host whose port isn't a valid number, without the port (which may be a password).
    case invalidPort(String)
    case unixSocketNotSupported
    case srvWithMultipleHosts
    case srvWithPort
    /// The password holds whitespace, `/` or `?` (which cut it short), or an `@` follows the hosts:
    /// cases that can be read more than one way, so nothing is guessed.
    case unescapedUserInfo
    case missingUsername
    case invalidPercentEncoding(part: String)
    case invalidDatabaseName(String)
    case incompleteOption(String)
    case invalidOptionValue(key: String, value: String, expected: String)
    case conflictingOptions(String, String)
    case unsupportedAuthMechanism(String)
    case mechanismNeedsUsername(String)
    /// MONGODB-X509 signs in with the client certificate, so a password in the string is a mistake.
    case mechanismTakesNoPassword(String)
    /// `directConnection=true` with a `mongodb+srv://` string, which names a whole deployment.
    case directConnectionWithSRV
    /// `directConnection=true` with more than one host.
    case directConnectionWithMultipleHosts
    /// Options that carry a secret or need an unsupported feature, which the profile can't keep.
    case unsupportedSecretOption(String)
    // DNS seed lists (Initial DNS Seedlist Discovery)
    case noSRVRecords(String)
    case srvHostOutsideDomain(host: String, domain: String)
    case multipleTXTRecords
    case unsupportedTXTOption(String)

    public var errorDescription: String? {
        switch self {
        case .empty: "Enter a connection string that starts with mongodb:// or mongodb+srv://."
        case .invalidScheme: "A connection string starts with mongodb:// or mongodb+srv://."
        case .missingHost: "Add at least one host, like mongodb://localhost:27017."
        case .emptyHost: "A host is empty. Check for a stray comma."
        case .invalidHost(let host):
            host.isEmpty ? "A host is missing before the port, like localhost:27017." : "“\(host)” isn’t a valid host."
        case .invalidPort(let host):
            Self.withoutPort(host).isEmpty
                ? "The port must be a number from 1 to 65535."
                : "The port after “\(Self.withoutPort(host))” must be a number from 1 to 65535."
        case .unixSocketNotSupported: "Unix domain sockets aren’t supported. Use a host and port."
        case .srvWithMultipleHosts: "A mongodb+srv:// string takes exactly one hostname."
        case .srvWithPort: "A mongodb+srv:// hostname can’t have a port."
        case .unescapedUserInfo:
            "Part of the username or password can’t be read. Type the password in the Password field instead, or "
                + "percent-encode it (a space as %20, / as %2F, ? as %3F). An @ in a database name or option is written %40."
        case .missingUsername: "The connection string has a password but no username."
        case .invalidPercentEncoding(let part): "The \(part) has a % that isn’t followed by two hex digits."
        case .invalidDatabaseName(let name): "“\(name)” isn’t a valid database name. Database names can’t contain / \\ . \" $ or spaces."
        case .incompleteOption(let key): "The option “\(key)” needs a value, like \(key)=value."
        case let .invalidOptionValue(key, value, expected): "“\(value)” isn’t a valid value for \(key). Use \(expected)."
        case let .conflictingOptions(first, second): "\(first) and \(second) can’t be used together or with different values."
        case .unsupportedAuthMechanism(let mechanism):
            "\(mechanism) authentication isn’t supported. PuggleDB supports SCRAM-SHA-1, SCRAM-SHA-256, MONGODB-X509 and PLAIN."
        case .mechanismNeedsUsername(let mechanism): "\(mechanism) authentication needs a username."
        case .mechanismTakesNoPassword(let mechanism):
            "\(mechanism) authentication uses the client certificate, not a password. Remove the password from the connection string."
        case .directConnectionWithSRV: "directConnection=true can’t be used with a mongodb+srv:// string, which names a whole deployment."
        case .directConnectionWithMultipleHosts: "directConnection=true takes exactly one host."
        case .unsupportedSecretOption(let key): "\(key) isn’t supported. Remove it; PuggleDB keeps secrets only in the keychain."
        case .noSRVRecords(let name): "DNS has no SRV records for \(name)."
        case let .srvHostOutsideDomain(host, domain): "The DNS seed list returned \(host), which isn’t in \(domain)."
        case .multipleTXTRecords: "DNS returned more than one TXT record for the seed list."
        case .unsupportedTXTOption(let key): "The seed list’s TXT record sets \(key), which a TXT record isn’t allowed to set."
        }
    }

    /// `host` from `host:port` or `[ipv6]` from `[ipv6]:port`, so the message is safe even when
    /// a caller passes the whole piece: what follows the colon may be a password.
    private static func withoutPort(_ piece: String) -> String {
        if piece.hasPrefix("["), let close = piece.firstIndex(of: "]") { return String(piece[...close]) }
        return String(piece.prefix { $0 != ":" })
    }
}
