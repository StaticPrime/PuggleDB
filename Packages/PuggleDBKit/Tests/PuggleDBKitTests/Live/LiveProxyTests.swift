import Foundation
import Testing
@testable import PuggleDBKit

/// MongoDB through real SOCKS5 and HTTP proxies, to a server only the proxies can reach (see LiveSupport).
@Suite("Live: proxies", .enabled(if: Live.proxyMongoURI != nil), .timeLimit(.minutes(3)))
struct LiveProxyTests {
    private var uri: String { Live.proxyMongoURI ?? "" }

    /// "user:password@host:port" or "host:port".
    struct ProxyAddress {
        var host: HostAddress
        var username = ""
        var password: String?

        init?(_ text: String?) {
            guard let text else { return nil }
            var rest = Substring(text)
            if let at = rest.lastIndex(of: "@") {
                let credentials = rest[..<at]
                rest = rest[rest.index(after: at)...]
                guard let colon = credentials.firstIndex(of: ":") else { return nil }
                username = String(credentials[..<colon])
                password = String(credentials[credentials.index(after: colon)...])
            }
            guard let host = HostAddress(hostPort: String(rest)) else { return nil }
            self.host = host
        }
    }

    private func request(_ kind: ProxySettings.Kind, _ proxy: ProxyAddress, uri: String? = nil, password: String? = nil) throws -> ConnectionRequest {
        try Live.request(uri ?? self.uri, secrets: ConnectionSecrets(proxyPassword: password ?? proxy.password)) { profile in
            profile.proxy = ProxySettings(kind: kind, host: proxy.host.host, port: proxy.host.effectivePort, username: proxy.username)
        }
    }

    static var proxies: [(ProxySettings.Kind, String?)] {
        [(.socks5, Live.socks), (.socks5, Live.socksWithCredentials), (.httpConnect, Live.httpProxy), (.httpConnect, Live.httpProxyWithCredentials)]
    }

    @Test("Without a proxy the server can't be reached at all, so the other tests prove the proxy carried them")
    func unreachableDirectly() async {
        await #expect(throws: DatabaseError.self) { _ = try await Live.connect(uri) }
    }

    @Test("SOCKS5 and HTTP proxies, with and without credentials, carry a whole session to a host only they can reach")
    func sessions() async throws {
        var tried = 0
        for (kind, address) in Self.proxies {
            guard let proxy = ProxyAddress(address) else { continue }
            tried += 1
            let steps = StepLog()
            let result = try await Live.connector.test(try request(kind, proxy)) { steps.append($0) }
            #expect(result.server.version.hasPrefix("8."))
            let session = try await Live.connector.connect(try request(kind, proxy))
            let database = Live.uniqueDatabase()
            let namespace = CollectionNamespace(database: database, collection: "items")
            var batch = RawDocumentBatch()
            for index in 0..<50 { try batch.append(["_id": .int32(Int32(index))]) }
            #expect(try await session.insert(batch, into: namespace, options: WriteOptions()).inserted == 50)
            #expect(try await session.count(of: namespace, spec: QuerySpec()) == 50)
            try await session.dropDatabase(database)
            await session.disconnect()
        }
        #expect(tried > 0)
    }

    @Test("A wrong or missing proxy password reads as the proxy refusing it, naming the proxy")
    func credentials() async throws {
        if let proxy = ProxyAddress(Live.socksWithCredentials) {
            let refused = await #expect(throws: DatabaseError.self) {
                _ = try await Live.connector.connect(try request(.socks5, proxy, password: "not-the-password"))
            }
            #expect(refused?.errorDescription?.hasSuffix("the SOCKS5 proxy \(proxy.host.displayString) refused the user name or password.") == true)
            var anonymous = proxy
            anonymous.username = ""
            let missing = await #expect(throws: DatabaseError.self) { _ = try await Live.connector.connect(try request(.socks5, anonymous)) }
            #expect(missing?.errorDescription?.contains("It may need a user name and password.") == true)
        }
        if let proxy = ProxyAddress(Live.httpProxyWithCredentials) {
            let refused = await #expect(throws: DatabaseError.self) {
                _ = try await Live.connector.connect(try request(.httpConnect, proxy, password: "not-the-password"))
            }
            // A proxy that answers 407 is known to have refused them; one that just closes is told from no other failure.
            let sentence = refused?.errorDescription ?? ""
            #expect(sentence.hasSuffix("the HTTP proxy \(proxy.host.displayString) refused the user name or password.")
                || (sentence.contains("through the HTTP proxy \(proxy.host.displayString)") && sentence.contains("Check the proxy’s user name and password too.")),
                    "\(sentence)")
        }
    }

    @Test("TLS through a proxy checks the real server's certificate and name", .enabled(if: Live.proxyTLSURI != nil && Live.proxyTLSCAPath != nil))
    func tls() async throws {
        let ca = try Live.pem(at: Live.proxyTLSCAPath ?? "")
        for (kind, address) in Self.proxies {
            guard let proxy = ProxyAddress(address) else { continue }
            var tlsRequest = try request(kind, proxy, uri: Live.proxyTLSURI)
            tlsRequest.profile.tls.caCertificate = ca
            let steps = StepLog()
            _ = try await Live.connector.test(tlsRequest) { steps.append($0) }
            #expect(steps.entries.contains { $0.kind == .connecting && $0.outcome == .succeeded && $0.detail.contains("with TLS 1.") })
        }
    }
}
