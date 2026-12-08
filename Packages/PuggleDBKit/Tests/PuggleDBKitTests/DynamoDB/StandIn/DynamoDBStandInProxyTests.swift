import AuroraStandIn
@testable import DynamoDBStandIn
import Foundation
import Network
import Testing

/// The stand-in's HTTPS proxy on its own, in front of a plain listener: what it tunnels, what it refuses and with
/// which status, and the events it records.
@Suite("DynamoDB stand-in proxy", .timeLimit(.minutes(1)))
struct DynamoDBStandInProxyTests {
    /// A plain listener that answers every request with 200 and "path <path>", as the TLS listener's stand-in, and the
    /// proxy in front of it.
    static func withProxy(credentials: String? = nil, endpointHosts: [String] = [],
                          _ body: (DynamoDBStandInProxy, DynamoDBStandInEvents) async throws -> Void) async throws {
        let target = try await StandInHTTPServer.start(label: "dynamodb-standin.proxy-tests") { request in
            StandInHTTPServer.Response(status: 200, headers: [("Content-Type", "text/plain")], body: Data("path \(request.path)".utf8))
        }
        let events = DynamoDBStandInEvents()
        let proxy: DynamoDBStandInProxy
        do {
            proxy = try await DynamoDBStandInProxy.start(targetPort: target.port, credentials: credentials, endpointHosts: endpointHosts, events: events)
        } catch {
            target.stop()
            throw error
        }
        do {
            try await body(proxy, events)
        } catch {
            proxy.stop()
            target.stop()
            throw error
        }
        proxy.stop()
        target.stop()
    }

    /// Sends `text` to the proxy and returns everything it sends back until it closes, or once `enough` holds for what
    /// came (at most 5 seconds).
    static func exchange(_ proxy: DynamoDBStandInProxy, _ text: String, until enough: @escaping (String) -> Bool = { _ in false }) async -> String {
        let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: proxy.port) ?? .any, using: .tcp)
        connection.start(queue: DispatchQueue(label: "dynamodb-standin.proxy-tests.client"))
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        var received = Data()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let more: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(returning: isComplete || error != nil ? nil : Data())
                    }
                }
            }
            guard let more else { break }
            received += more
            if enough(String(decoding: received, as: UTF8.self)) { break }
        }
        connection.cancel()
        return String(decoding: received, as: UTF8.self)
    }

    static func connects(_ events: DynamoDBStandInEvents) -> [(host: String, allowed: Bool)] {
        events.recorded.filter { $0.name == "proxyConnect" }.map { ($0.text("host") ?? "", $0.flag("allowed") ?? false) }
    }

    @Test("CONNECT to an AWS name on 443 opens a tunnel to the TLS listener: bytes sent with the CONNECT and after it reach the listener, and its reply comes back; the CONNECT is an allowed proxyConnect event: catches a proxy that loses the bytes after the CONNECT's head")
    func tunnel() async throws {
        try await Self.withProxy { proxy, events in
            let request = "CONNECT dynamodb.us-east-1.amazonaws.com:443 HTTP/1.1\r\nHost: dynamodb.us-east-1.amazonaws.com:443\r\n\r\n"
                + "GET /through HTTP/1.1\r\nHost: dynamodb.us-east-1.amazonaws.com\r\nConnection: close\r\n\r\n"
            let reply = await Self.exchange(proxy, request, until: { $0.contains("path /through") })
            #expect(reply.hasPrefix("HTTP/1.1 200 Connection established\r\n\r\n"), "\(reply)")
            #expect(reply.contains("path /through"), "\(reply)")
            #expect(Self.connects(events).map(\.host) == ["dynamodb.us-east-1.amazonaws.com:443"])
            #expect(Self.connects(events).map(\.allowed) == [true])
        }
    }

    @Test("Names under amazonaws.com, amazonaws.com.cn, api.aws and api.amazonwebservices.com.cn, and the configuration's endpoint hosts, are tunneled; other names, look-alikes and ports other than 443 get 403: catches a proxy that would carry a request off the Mac")
    func admits() async throws {
        for host in ["dynamodb.us-east-1.amazonaws.com", "123456789012.ddb.us-west-2.api.aws", "dynamodb.cn-north-1.amazonaws.com.cn",
                     "dynamodb.cn-north-1.api.amazonwebservices.com.cn", "STS.AMAZONAWS.COM", "vpce-1-a.dynamodb.eu-west-1.vpce.amazonaws.com"] {
            #expect(DynamoDBStandInProxy.admits(host, endpointHosts: []), "\(host)")
        }
        for host in ["example.com", "amazonaws.com", "dynamodb.amazonaws.com.example.com", "evilamazonaws.com", "api.aws.example", ""] {
            #expect(!DynamoDBStandInProxy.admits(host, endpointHosts: []), "\(host)")
        }
        #expect(DynamoDBStandInProxy.admits("ddb.internal.example", endpointHosts: ["DDB.internal.example"]))
        #expect(DynamoDBStandInProxy.split("dynamodb.us-east-1.amazonaws.com:443") == ("dynamodb.us-east-1.amazonaws.com", 443))
        #expect(DynamoDBStandInProxy.split("[::1]:443") == ("::1", 443))
        #expect(DynamoDBStandInProxy.split("dynamodb.us-east-1.amazonaws.com") == ("dynamodb.us-east-1.amazonaws.com", 0))

        try await Self.withProxy(endpointHosts: ["ddb.internal.example"]) { proxy, events in
            for target in ["example.com:443", "dynamodb.us-east-1.amazonaws.com:80", "dynamodb.us-east-1.amazonaws.com"] {
                let reply = await Self.exchange(proxy, "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n")
                #expect(reply.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), "\(target): \(reply)")
            }
            let custom = await Self.exchange(proxy, "CONNECT ddb.internal.example:443 HTTP/1.1\r\n\r\n", until: { $0.contains("\r\n\r\n") })
            #expect(custom.hasPrefix("HTTP/1.1 200 "), "\(custom)")
            #expect(Self.connects(events).map(\.allowed) == [false, false, false, true])
        }
    }

    @Test("A request that isn't a CONNECT gets 405, and with credentials set a CONNECT without them or with the wrong ones gets 407 with a Basic challenge, while the right ones open the tunnel: catches a proxy that serves plain requests or skips its sign-in")
    func refusals() async throws {
        try await Self.withProxy(credentials: "puggle:hopscotch") { proxy, events in
            let plain = await Self.exchange(proxy, "GET http://dynamodb.us-east-1.amazonaws.com/ HTTP/1.1\r\nHost: dynamodb.us-east-1.amazonaws.com\r\n\r\n")
            #expect(plain.hasPrefix("HTTP/1.1 405 Method Not Allowed\r\n"), "\(plain)")

            let target = "dynamodb.us-east-1.amazonaws.com:443"
            let missing = await Self.exchange(proxy, "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n")
            #expect(missing.hasPrefix("HTTP/1.1 407 Proxy Authentication Required\r\n"), "\(missing)")
            #expect(missing.contains("Proxy-Authenticate: Basic realm=\"dynamodb-standin\"\r\n"))
            let wrong = Data("puggle:leapfrog".utf8).base64EncodedString()
            let refused = await Self.exchange(proxy, "CONNECT \(target) HTTP/1.1\r\nProxy-Authorization: Basic \(wrong)\r\n\r\n")
            #expect(refused.hasPrefix("HTTP/1.1 407 "), "\(refused)")
            let right = Data("puggle:hopscotch".utf8).base64EncodedString()
            let opened = await Self.exchange(proxy, "CONNECT \(target) HTTP/1.1\r\nproxy-authorization:   Basic \(right)\r\n\r\n",
                                             until: { $0.contains("\r\n\r\n") })
            #expect(opened.hasPrefix("HTTP/1.1 200 Connection established\r\n"), "\(opened)")
            #expect(Self.connects(events).map(\.allowed) == [false, false, false, true])
        }
    }
}
