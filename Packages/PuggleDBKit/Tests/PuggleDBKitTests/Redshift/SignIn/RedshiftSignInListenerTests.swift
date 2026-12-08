import Foundation
import Testing
@testable import PuggleDBKit

private typealias Support = RedshiftSignInTestSupport

@Suite("Redshift sign-in PKCE and tokens")
struct RedshiftPKCETests {
    @Test("The S256 challenge is RFC 7636's for its verifier, and fresh verifiers are 80 URL-safe characters: catches padding or + and / in the challenge")
    func challenge() {
        #expect(RedshiftPKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let first = RedshiftPKCE()
        let second = RedshiftPKCE()
        #expect(first.verifier.count == 80 && first.verifier != second.verifier)
        #expect(first.verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(!first.challenge.contains("=") && first.challenge.count == 43)
        #expect(RedshiftPKCE.randomText() != RedshiftPKCE.randomText())
    }

    @Test("A JSON Web Token's claims give its expiry and its person, and anything else isn't one: catches an access token without exp kept forever")
    func claims() throws {
        let token = Support.jwt(["sub": "00u1", "preferred_username": "alice", "email": "alice@example.test", "exp": 1_900_000_000, "nonce": "n-1"])
        let claims = try #require(RedshiftJWTClaims(token))
        #expect(claims.expiration == Date(timeIntervalSince1970: 1_900_000_000) && claims.person == "alice@example.test" && claims.string("nonce") == "n-1")
        #expect(RedshiftJWTClaims(Support.jwt(["sub": "00u2"]))?.person == "00u2")
        #expect(RedshiftJWTClaims("opaque-access-token") == nil && RedshiftJWTClaims("a.b.c") == nil)
        #expect(RedshiftPKCE.decodeBase64URL(RedshiftPKCE.base64URL(Data([0xfb, 0xff, 0x01]))) == Data([0xfb, 0xff, 0x01]))
    }
}

@Suite("Redshift sign-in listener", .timeLimit(.minutes(1)))
struct RedshiftSignInListenerTests {
    /// A listener on a free port of 127.0.0.1, and its address.
    private static func started(_ expected: RedshiftSignInListener.Expected) async throws -> (listener: RedshiftSignInListener, base: String) {
        let listener = RedshiftSignInListener(port: 0, expecting: expected)
        let port = try await listener.start()
        return (listener, "http://127.0.0.1:\(port)")
    }

    @Test("The identity provider's SAML response posted to /redshift/ ends the wait and gets a page saying so; other paths, methods and empty posts are turned away: catches another page ending the sign-in")
    func samlResponse() async throws {
        let (listener, base) = try await Self.started(.samlResponse)
        defer { listener.stop() }
        #expect(try await Support.visit(URL(string: base + "/elsewhere")!, form: [("SAMLResponse", "x")]).status == 404)
        #expect(try await Support.visit(URL(string: base + "/redshift/")!).status == 405)
        #expect(try await Support.visit(URL(string: base + "/redshift/")!, form: [("RelayState", "r")]).status == 400)

        let posted = Support.samlResponse()
        let reply = try await Support.visit(URL(string: base + "/redshift/")!, form: [("SAMLResponse", posted), ("RelayState", "")])
        #expect(reply.status == 200 && reply.page.contains("You can close this window"))
        let received = try await listener.received(within: .seconds(5))
        #expect(received.samlResponse == posted)
    }

    @Test("A code comes back in a GET's query or a form post, only with the sign-in's state; an error comes back as one: catches a code from another sign-in accepted")
    func authorizationCode() async throws {
        let (listener, base) = try await Self.started(.authorizationCode(state: "state-1", path: "/redshift/"))
        defer { listener.stop() }
        let wrong = try await Support.visit(URL(string: base + "/redshift/?code=stolen&state=state-2")!)
        #expect(wrong.status == 400)
        #expect(try await Support.visit(URL(string: base + "/favicon.ico")!).status == 404)
        let good = try await Support.visit(URL(string: base + "/redshift?code=code-1&state=state-1")!)
        #expect(good.status == 200 && good.page.contains("signed in"))
        let received = try await listener.received(within: .seconds(5))
        #expect(received.code == "code-1" && received.error == nil)
        // Once the code is in, the listener stops taking connections.
        let late = try? await Support.visit(URL(string: base + "/redshift/")!, form: [("code", "late"), ("state", "state-1")])
        #expect(late?.status != 200)

        let (posting, postBase) = try await Self.started(.authorizationCode(state: "s", path: "/redshift/"))
        defer { posting.stop() }
        let refused = try await Support.visit(URL(string: postBase + "/redshift/")!, form: [("error", "access_denied"), ("error_description", "No."), ("state", "s")])
        #expect(refused.status == 200 && refused.page.contains("didn’t work"))
        let error = try await posting.received(within: .seconds(5))
        #expect(error.code == nil && error.error == "access_denied" && error.errorDescription == "No.")
    }

    @Test("A browser that never comes back ends the wait after the time allowed, and cancelling ends it at once and frees the port: catches a sign-in waiting forever")
    func waits() async throws {
        let (listener, _) = try await Self.started(.samlResponse)
        let error = try await #require(throws: RedshiftSignInError.self) { try await listener.received(within: .milliseconds(200)) }
        #expect(error.reason == .timedOut)
        listener.stop()

        // A port a connection's settings name, as a person's would be: another one when another process takes it first.
        let (port, startedAgain) = try await Support.withFreePort { port -> (Int, UInt16) in
            let waiting = RedshiftSignInListener(port: UInt16(port), expecting: .samlResponse)
            defer { waiting.stop() }
            _ = try await waiting.start()
            let task = Task { try await waiting.received(within: .seconds(30)) }
            try await Task.sleep(for: .milliseconds(100))
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            // The port is free again once the cancelled listener has closed, which a busy Mac can take more than a
            // moment to do: a listener is started on it until it isn't taken, for at most five seconds.
            let deadline = ContinuousClock.now + .seconds(5)
            while true {
                let again = RedshiftSignInListener(port: UInt16(port), expecting: .samlResponse)
                defer { again.stop() }
                do {
                    return (port, try await again.start())
                } catch let error where Support.isTaken(port, by: error) && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        #expect(startedAgain == UInt16(port))
    }

    @Test("A port another listener holds fails with a sentence naming the problem: catches a sign-in that waits on a port it never got")
    func busyPort() async throws {
        let first = RedshiftSignInListener(port: 0, expecting: .samlResponse)
        let port = try await first.start()
        defer { first.stop() }
        let second = RedshiftSignInListener(port: port, expecting: .samlResponse)
        let error = try await #require(throws: RedshiftSignInError.self) { try await second.start() }
        #expect(error.reason == .configuration && error.message.contains("\(port)"))
    }

    @Test("While it listens on 127.0.0.1, the listener holds its port on ::1, where a browser may go first for localhost, so no other app can listen there; stopping lets it go: catches a SAML response or code taken by whatever else listens on ::1")
    func holdsIPv6Loopback() async throws {
        let listener = RedshiftSignInListener(port: 0, expecting: .samlResponse)
        defer { listener.stop() }
        let port = Int(try await listener.start())
        #expect(throws: POSIXError(.EADDRINUSE)) { _ = try Support.boundToIPv6Loopback(port: port, listens: true) }
        #expect(throws: POSIXError(.EADDRINUSE)) { _ = try Support.boundToIPv6Loopback(port: port, listens: true, reuses: true) }
        let posted = Support.samlResponse()
        let reply = try await Support.visit(URL(string: "http://127.0.0.1:\(port)/redshift/")!, form: [("SAMLResponse", posted), ("RelayState", "")])
        #expect(reply.status == 200)
        #expect(try await listener.received(within: .seconds(5)).samlResponse == posted)
        // Once the browser has come back, the port is let go on both addresses.
        try await Task.sleep(for: .milliseconds(100))
        let other = try Support.boundToIPv6Loopback(port: port, listens: true)
        close(other.fd)

        let waiting = RedshiftSignInListener(port: 0, expecting: .samlResponse)
        defer { waiting.stop() }
        let waitingPort = Int(try await waiting.start())
        #expect(throws: POSIXError(.EADDRINUSE)) { _ = try Support.boundToIPv6Loopback(port: waitingPort) }
        waiting.stop()
        try await Task.sleep(for: .milliseconds(100))
        let freed = try Support.boundToIPv6Loopback(port: waitingPort)
        close(freed.fd)
    }

    @Test("A port another app holds on ::1 alone fails with the sentence naming the port, and keeps nothing on 127.0.0.1: catches a sign-in whose browser may go to that app for localhost")
    func busyOnIPv6Loopback() async throws {
        // Another port when another process takes this one first, before the test's own socket or the last listener binds it.
        let (port, startedAgain) = try await Support.withFreePort { port -> (Int, UInt16) in
            let other = try Support.boundToIPv6Loopback(port: port, listens: true)
            var holdsPort = true
            defer { if holdsPort { close(other.fd) } }
            let listener = RedshiftSignInListener(port: UInt16(port), expecting: .samlResponse)
            defer { listener.stop() }
            let error = try await #require(throws: RedshiftSignInError.self) { try await listener.start() }
            #expect(error.reason == .configuration && error.message.contains("Port \(port) on this Mac is taken by another app"))
            // Once the other app lets the port go, a sign-in takes it on both addresses: the start that failed kept nothing.
            close(other.fd)
            holdsPort = false
            try await Task.sleep(for: .milliseconds(100))
            let again = RedshiftSignInListener(port: UInt16(port), expecting: .samlResponse)
            defer { again.stop() }
            return (port, try await again.start())
        }
        #expect(startedAgain == UInt16(port))
    }
}
