import Foundation
import Network
import Security
import Testing
@testable import PuggleDBKit

/// `ConnectionSends`, which the streams of MySQL, MongoDB, PostgreSQL and Redis send through: a send ends when
/// Network.framework reports it done, or when the connection fails first, which it may then never report (after a TLS 1.3
/// server refuses the client certificate, say).
@Suite("Sends that end with their connection", .timeLimit(.minutes(1)))
struct TransportSendTests {
    private static func sends() -> ConnectionSends {
        ConnectionSends { DatabaseError.connection(message: "failed: \($0)") }
    }

    @Test("A send the connection’s failure ends throws that failure, later sends throw it without starting, and a completion that comes after changes nothing: catches a sign-in that waits out its time limit for a send never reported done")
    func failureEndsSends() async throws {
        let sends = Self.sends()
        let started = LockedValue<(@Sendable (NWError?) -> Void)?>(nil)
        let pending = Task { try await sends.send { done in started.set(done) } }
        while started.value == nil { try await Task.sleep(for: .milliseconds(5)) }
        sends.connectionChanged(.preparing)
        sends.connectionChanged(.ready)
        sends.connectionChanged(.failed(.tls(errSSLPeerUnknownCA)))
        await #expect(throws: DatabaseError.connection(message: "failed: \(NWError.tls(errSSLPeerUnknownCA))")) { try await pending.value }
        started.value?(nil)
        let begun = LockedValue(false)
        await #expect(throws: DatabaseError.connection(message: "failed: \(NWError.tls(errSSLPeerUnknownCA))")) {
            try await sends.send { _ in begun.set(true) }
        }
        #expect(!begun.value)
    }

    @Test("Sends reported done return, and one reported failed throws its own failure: catches a send that waits for its connection to fail")
    func completions() async throws {
        let sends = Self.sends()
        try await sends.send { done in done(nil) }
        try await sends.send { done in DispatchQueue.global().async { done(nil) } }
        await #expect(throws: DatabaseError.connection(message: "failed: \(NWError.posix(.ECONNRESET))")) {
            try await sends.send { done in done(.posix(.ECONNRESET)) }
        }
        sends.connectionChanged(.failed(.posix(.ECONNRESET)))
        await #expect(throws: DatabaseError.self) { try await sends.send { done in done(nil) } }
    }
}
