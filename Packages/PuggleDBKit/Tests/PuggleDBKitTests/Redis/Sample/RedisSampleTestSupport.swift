import Foundation
import Testing
@testable import PuggleDBKit

/// Helpers for the sample Redis server's suites: servers on a clock tests move by hand, command lines written as
/// Redis's own command line writes them, and expected replies.
enum RedisSampleTest {
    /// 2026-11-28T14:00:00Z.
    static let start = Date(timeIntervalSince1970: 1_795_888_800)

    /// An empty server on a manual clock.
    static func server() -> RedisSampleServer {
        RedisSampleServer(configuration: RedisSampleServer.Configuration(clock: RedisSampleClock(fixedAt: start)))
    }

    /// A server holding the sample data, on a manual clock.
    static func sampleServer() -> RedisSampleServer {
        RedisSampleData.makeServer(configuration: RedisSampleServer.Configuration(clock: RedisSampleClock(fixedAt: start)))
    }

    static func command(_ line: String) -> RedisCommand {
        RedisCommand(arguments: (try? RedisCommandLine.split(line)) ?? [])
    }

    static func error(_ message: String) -> RedisValue { .error(RedisError(message: message)) }

    static func integers(_ values: Int...) -> RedisValue { .array(values.map { .integer(Int64($0)) }) }

    /// Runs each line and checks its reply.
    static func expect(_ server: RedisSampleServer, client: Int64? = nil, _ steps: [(String, RedisValue)],
                       sourceLocation: SourceLocation = #_sourceLocation) {
        for (line, expected) in steps {
            let reply = client.map { server.run(command(line), client: $0).first ?? .null } ?? server.run(command(line))
            #expect(reply == expected, "\(line)", sourceLocation: sourceLocation)
        }
    }
}

extension RedisSampleServer {
    /// Runs one command line on the server's own client.
    @discardableResult
    func line(_ text: String) -> RedisValue { run(RedisSampleTest.command(text)) }

    /// Runs one command line for a client and returns its first reply.
    @discardableResult
    func line(_ text: String, client: Int64) -> RedisValue { run(RedisSampleTest.command(text), client: client).first ?? .null }
}

extension RedisValue {
    /// The bulk strings of an array reply as text, in order.
    var texts: [String] { elements?.compactMap(\.string) ?? [] }
}
