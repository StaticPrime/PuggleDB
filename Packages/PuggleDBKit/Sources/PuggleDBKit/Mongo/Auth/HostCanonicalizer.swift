import Darwin
import Foundation

/// Turns a server's host name into the one its Kerberos service principal uses (`CANONICALIZE_HOST_NAME`).
protocol HostCanonicalizing: Sendable {
    /// The canonical name, in lowercase; the host as given for `.none`, and whenever a lookup fails or finds nothing
    /// (the authentication spec's fallback).
    func canonicalize(_ host: String, mode: HostNameCanonicalization) async -> String
}

/// The system's resolver, as the authentication spec's algorithm has it: `getaddrinfo` with `AI_CANONNAME` gives the
/// name CNAMEs lead to and the first address; for `forwardAndReverse`, `getnameinfo` then looks that address up again.
/// Both block, so they run off Swift's shared threads.
struct SystemHostCanonicalizer: HostCanonicalizing {
    func canonicalize(_ host: String, mode: HostNameCanonicalization) async -> String {
        guard mode != .none else { return host }
        return await BlockingWork.run { () -> String in
            Self.canonicalName(host, mode: mode) ?? host
        }
    }

    /// The canonical name, or nil when a lookup fails.
    static func canonicalName(_ host: String, mode: HostNameCanonicalization) -> String? {
        var hints = addrinfo()
        hints.ai_flags = AI_CANONNAME
        hints.ai_family = AF_UNSPEC
        hints.ai_protocol = IPPROTO_TCP
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &results) == 0, let first = results else { return nil }
        defer { freeaddrinfo(results) }
        let forward = first.pointee.ai_canonname.map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        guard mode == .forwardAndReverse else { return forward?.lowercased() }
        if let address = first.pointee.ai_addr, let reversed = reverseName(address, length: first.pointee.ai_addrlen) {
            return reversed.lowercased()
        }
        return forward?.lowercased()
    }

    /// The name a reverse lookup gives for an address, or nil when there's none (`NI_NAMEREQD`).
    private static func reverseName(_ address: UnsafeMutablePointer<sockaddr>, length: socklen_t) -> String? {
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, length, &name, socklen_t(name.count), nil, 0, NI_NAMEREQD) == 0 else { return nil }
        let text = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return text.isEmpty ? nil : text
    }
}
