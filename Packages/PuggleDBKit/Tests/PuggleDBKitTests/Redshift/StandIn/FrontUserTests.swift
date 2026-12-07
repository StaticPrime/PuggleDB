import Foundation
import Testing
import os
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Users SQL made, or whose password SQL changed, signing in at the fronts with the password form the stand-in's SQL
/// keeps on the server (the role setting `pg_standin.password`), in front of a scripted PostgreSQL server; and what a
/// client is told when the server refuses the session after the front's sign-in.
@Suite("Redshift stand-in front: users SQL made", .timeLimit(.minutes(2)))
struct RedshiftStandInFrontUserTests {
    typealias Harness = RedshiftStandInFrontHarness
    typealias Client = RedshiftStandInTestClient

    /// A scripted server keeping `forms` as the stand-in's SQL keeps password forms, which refuses each new connection
    /// with what `refusal` holds at the moment.
    static func scripted(_ forms: [String: String], refusal: OSAllocatedUnfairLock<PGNotice?>? = nil) -> (inout ScriptedPostgresServer.Settings) -> Void {
        { settings in
            settings.respond = { sql, _ in
                if let types = RedshiftStandInScriptedTypes.reply(sql) { return types }
                guard sql.contains("pg_db_role_setting") else { return .command("SELECT 0") }
                let form = forms.first { sql.contains("r.rolname = '\($0.key)'") }?.value
                return .text(["substr"], form.map { [[$0]] } ?? [])
            }
            if let refusal {
                settings.startupRefusal = { refusal.withLock { $0 } }
            }
        }
    }

    /// The statements the scripted server received that give `role` a password.
    static func passwordChanges(of role: String, in harness: Harness) -> [String] {
        harness.server.events.compactMap { event in
            guard case .query(let sql) = event, sql.contains("ALTER ROLE \"\(role)\" PASSWORD") else { return nil }
            return sql
        }
    }

    @Test("Password forms read as the stand-in's SQL keeps them: md5 and its hex digits, sha256 with its digest and salt in hex, disabled; anything else isn't one")
    func storedForms() throws {
        let md5 = RedshiftStandInPasswordVerifier.md5(password: "Jane-Pass-1", user: "jane")
        #expect(RedshiftStandInPasswordVerifier(storedForm: md5.storedForm) == md5)
        let sha = RedshiftStandInPasswordVerifier.sha256(password: "Jane-Pass-1", salt: Array(0..<32))
        #expect(sha.storedForm == "sha256|" + RedshiftStandInDigest.hex(RedshiftStandInDigest.sha256(Array("Jane-Pass-1".utf8) + Array(0..<32)))
            + "|000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
        #expect(RedshiftStandInPasswordVerifier(storedForm: sha.storedForm) == sha)
        #expect(RedshiftStandInPasswordVerifier(storedForm: sha.storedForm.uppercased().replacingOccurrences(of: "SHA256", with: "sha256")) == sha)
        #expect(RedshiftStandInPasswordVerifier(storedForm: "disabled") == .disabled)
        #expect(RedshiftStandInPasswordVerifier.disabled.storedForm == "disabled")
        #expect(RedshiftStandInPasswordVerifier(storedForm: "md5" + String(repeating: "AB", count: 16)) == .md5("md5" + String(repeating: "ab", count: 16)))

        for text in ["", "Jane-Pass-1", "md5abc", "md5" + String(repeating: "g", count: 32), "sha256|Jane-Pass-1",
                     "sha256|" + String(repeating: "00", count: 31) + "|00", "sha256|" + String(repeating: "00", count: 32) + "|",
                     "sha256|" + String(repeating: "00", count: 32) + "|0", "DISABLED"] {
            #expect(RedshiftStandInPasswordVerifier(storedForm: text) == nil, "\(text)")
        }
        #expect(RedshiftStandInDigest.bytes(hex: "00ff7Fa0") == [0, 255, 127, 160])
        #expect(RedshiftStandInDigest.bytes(hex: "abc") == nil)
        #expect(RedshiftStandInDigest.bytes(hex: "") == [])
    }

    @Test("A user SQL made with a SHA-256 password signs in with code 13 as the stand-in's SQL keeps it; the front gives its role the password it works out first, and a wrong password is refused")
    func sha256User() async throws {
        let form = RedshiftStandInPasswordVerifier.sha256(password: "Jane-Pass-1").storedForm
        try await Harness.with(server: Self.scripted(["jane": form])) { harness in
            let (client, greeting) = try await harness.signedIn(.init(user: "jane", password: "Jane-Pass-1"))
            client.close()
            #expect(greeting.requests == [13, 0])
            #expect(greeting.parameter("session_authorization") == "jane")
            #expect(harness.server.startups.contains { $0["user"] == "jane" })
            let derived = harness.standIn.state.backendPassword(for: "jane")
            let changes = Self.passwordChanges(of: "jane", in: harness)
            #expect(changes.count == 1 && changes.allSatisfy { $0.contains("PASSWORD '\(derived)'") && $0.contains("IF EXISTS") })
            // The stand-in doesn't keep the user: the server's form decides each time.
            #expect(await harness.standIn.state.user(named: "jane") == nil)
            #expect(await harness.waitFor { $0 == .signIn(endpoint: harness.cluster, user: "jane", method: "sha256", outcome: "ok") })

            let wrong = try await harness.client()
            defer { wrong.close() }
            let refused = try await wrong.signIn(.init(user: "jane", password: "Not-The-Password-1"))
            #expect(refused.requests == [13])
            #expect(refused.refusal?.value("C") == "28000" && refused.refusal?.value("M") == "password authentication failed for user \"jane\"")
            #expect(Self.passwordChanges(of: "jane", in: harness).count == 1)
        }
    }

    @Test("A user SQL made with a plain or MD5 password signs in with code 5; one whose password SQL disabled, or whose form the front can't read, is asked the same way and refused")
    func md5AndDisabledUsers() async throws {
        let forms = ["joan": RedshiftStandInPasswordVerifier.md5(password: "Joan-Pass-1", user: "joan").storedForm, "jill": "disabled",
                     "jack": "sha256|not-hex|00"]
        try await Harness.with(server: Self.scripted(forms)) { harness in
            let (client, greeting) = try await harness.signedIn(.init(user: "joan", password: "Joan-Pass-1"))
            client.close()
            #expect(greeting.requests == [5, 0])
            #expect(Self.passwordChanges(of: "joan", in: harness).count == 1)

            for user in ["jill", "jack"] {
                let refusedClient = try await harness.client()
                let refused = try await refusedClient.signIn(.init(user: user, password: "Jill-Pass-1"))
                refusedClient.close()
                #expect(refused.requests == [5], "\(user)")
                #expect(refused.refusal?.value("M") == "password authentication failed for user \"\(user)\"", "\(user)")
                #expect(await harness.waitFor { $0 == .signIn(endpoint: harness.cluster, user: user, method: "md5", outcome: "the user's password is disabled") })
            }
            #expect(Self.passwordChanges(of: "jill", in: harness).isEmpty && Self.passwordChanges(of: "jack", in: harness).isEmpty)
        }
    }

    @Test("A password SQL changed for a seeded user wins over the one the stand-in was seeded with; seeded users SQL never changed sign in as before, without a password change on the server")
    func storedFormWinsOverSeeded() async throws {
        let form = RedshiftStandInPasswordVerifier.md5(password: "Changed-Pass-1", user: "puggle").storedForm
        try await Harness.with(server: Self.scripted(["puggle": form])) { harness in
            let (client, _) = try await harness.signedIn(.init(user: "puggle", password: "Changed-Pass-1"))
            client.close()
            let old = try await harness.client()
            defer { old.close() }
            #expect(try await old.signIn(.init(user: "puggle", password: "Puggle-Test-1")).refusal?.value("C") == "28000")

            let (admin, adminGreeting) = try await harness.signedIn(.init(user: "puggle_admin", password: "Puggle-Admin-1"))
            admin.close()
            #expect(adminGreeting.parameter("is_superuser") == "on")
            #expect(Self.passwordChanges(of: "puggle_admin", in: harness).isEmpty)
            #expect(Self.passwordChanges(of: "puggle", in: harness).count == 1)
        }
    }

    @Test("When the server refuses the session after the front's sign-in, a user it doesn't have or won't sign in is refused as a wrong password is; other refusals keep the server's words")
    func serverRefusals() async throws {
        let refusal = OSAllocatedUnfairLock<PGNotice?>(initialState: nil)
        try await Harness.with(server: Self.scripted([:], refusal: refusal)) { harness in
            /// What signing in as puggle gets while the server refuses new connections with `notice`.
            func signIn(refusedWith notice: PGNotice) async throws -> RedshiftStandInWireNotice? {
                refusal.withLock { $0 = notice }
                defer { refusal.withLock { $0 = nil } }
                let client = try await harness.client()
                defer { client.close() }
                return try await client.signIn(.init(user: "puggle", password: "Puggle-Test-1")).refusal
            }
            for (code, message) in [("28P01", "password authentication failed for user \"puggle\""), ("28000", "role \"puggle\" is not permitted to log in"),
                                    ("28000", "role \"puggle\" does not exist")] {
                let refused = try await signIn(refusedWith: PGNotice(severity: "FATAL", code: code, message: message))
                #expect(refused?.value("C") == "28000" && refused?.value("M") == "password authentication failed for user \"puggle\"", "\(message)")
            }
            let limited = try await signIn(refusedWith: PGNotice(severity: "FATAL", code: "53300", message: "too many connections for role \"puggle\""))
            #expect(limited?.value("C") == "53300" && limited?.value("M") == "too many connections for role \"puggle\"")
            #expect(await harness.waitFor { $0 == .signIn(endpoint: harness.cluster, user: "puggle", method: "md5", outcome: "role \"puggle\" is not permitted to log in") })

            // The server takes connections again.
            let (client, _) = try await harness.signedIn()
            client.close()
        }
    }

    @Test("The server's refusals are reshaped: sign-in refusals as a wrong password's, others with PostgreSQL 8.0's fields")
    func sessionRefusal() throws {
        let missing = RedshiftStandInWireNotice(severity: "FATAL", code: "28P01", message: "password authentication failed for user \"gone\"")
        #expect(RedshiftStandInSession.sessionRefusal(missing, user: "Gone") == RedshiftStandInSignIn.failure(user: "Gone"))
        var unknown = RedshiftStandInWireNotice(severity: "FATAL", code: "3D000", message: "database \"nowhere\" does not exist")
        unknown.set("V", "FATAL")
        unknown.set("R", "InitPostgres")
        let reshaped = RedshiftStandInSession.sessionRefusal(unknown, user: "puggle")
        #expect(reshaped.value("C") == "3D000" && reshaped.value("M") == "database \"nowhere\" does not exist")
        // PostgreSQL 8.0 had the routine's name, not the severity's unlocalized copy.
        #expect(reshaped.value("V") == nil && reshaped.value("R") == "InitPostgres")
    }
}
