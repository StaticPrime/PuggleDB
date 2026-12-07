import Foundation
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer

@Suite("Snowflake MFA sign-in, scripted", .serialized, .timeLimit(.minutes(1)))
struct SnowflakeMFASignInTests {
    private static func sessionParameters(_ request: Server.Request) -> [String: Any] {
        Server.loginData(request)["SESSION_PARAMETERS"] as? [String: Any] ?? [:]
    }

    @Test("A passcode goes with the password and its method; a wrong one is asked for again with the reason, and the MFA token is kept")
    func passcode() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { request in
            let data = Server.loginData(request)
            guard data["AUTHENTICATOR"] as? String == "USERNAME_PASSWORD_MFA", data["PASSWORD"] as? String == "secret",
                  data["EXT_AUTHN_DUO_METHOD"] as? String == "passcode" else {
                return Server.failure("390100", "Incorrect username or password was specified.")
            }
            return data["PASSCODE"] as? String == "222222" ? Server.login(extra: ["mfaToken": "mfa-1", "mfaTokenValidityInSeconds": 14_400])
                : Server.failure("390127", "Incorrect passcode was specified.")
        }
        let person = SnowflakeFakePerson(passcodes: ["111111", " 222222 "])
        let session = try await SnowflakeConnector(interaction: person).open(server.profile(authentication: .passwordWithMFA(.passcode)),
                                                                              secrets: ConnectionSecrets(password: "secret"))
        await session.disconnect()
        #expect(person.problems.value == [nil, "Snowflake refused the passcode: it’s wrong or it expired."])
        #expect(person.keeps.value == ["mfaToken=mfa-1"])
        let requests = server.requests(to: Server.loginPath)
        #expect(requests.count == 2)
        #expect(Self.sessionParameters(requests[0])["CLIENT_REQUEST_MFA_TOKEN"] as? Bool == true)
        #expect(Server.loginData(requests[1])["PASSCODE"] as? String == "222222")
    }

    @Test("Three wrong passcodes end the sign-in, a wrong password isn't asked again, and an empty passcode cancels")
    func passcodeLimits() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { request in
            Server.loginData(request)["PASSWORD"] as? String == "secret" ? Server.failure("390127", "Incorrect passcode was specified.")
                : Server.failure("390100", "Incorrect username or password was specified.")
        }
        let profile = server.profile(authentication: .passwordWithMFA(.passcode))
        let three = SnowflakeFakePerson(passcodes: ["1", "2", "3", "4"])
        let error = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector(interaction: three).open(profile, secrets: ConnectionSecrets(password: "secret"))
        }
        #expect(error?.reason == .mfa)
        #expect(error?.serverMessage.message == "Snowflake refused the passcode three times. Sign in again with a new one.")
        #expect(three.problems.value.count == 3)
        let wrongPassword = SnowflakeFakePerson(passcodes: ["1", "2"])
        let refused = await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector(interaction: wrongPassword).open(profile, secrets: ConnectionSecrets(password: "wrong"))
        }
        #expect(refused?.code == 390100)
        #expect(wrongPassword.problems.value.count == 1)
        await #expect(throws: CancellationError.self) {
            try await SnowflakeConnector(interaction: SnowflakeFakePerson()).open(profile, secrets: ConnectionSecrets(password: "secret"))
        }
        await #expect(throws: SnowflakeError.self) {
            try await SnowflakeConnector().open(profile, secrets: ConnectionSecrets(password: "secret"))
        }
    }

    @Test("A push waits for the person, and a denied or unanswered push is said in a sentence")
    func push() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        let answer = LockedValue("approve")
        server.on(Server.loginPath) { request in
            guard Server.loginData(request)["EXT_AUTHN_DUO_METHOD"] as? String == "push" else { return Server.failure("390100", "No.") }
            try? await Task.sleep(for: .milliseconds(30))
            switch answer.value {
            case "deny": return Server.failure("390120", "The sign-in was denied on the phone.")
            case "timeout": return Server.failure("390126", "Timed out waiting for the sign-in to be approved.")
            default: return Server.login()
            }
        }
        let profile = server.profile(authentication: .passwordWithMFA(.push))
        let person = SnowflakeFakePerson()
        let session = try await SnowflakeConnector(interaction: person).open(profile, secrets: ConnectionSecrets(password: "secret"))
        await session.disconnect()
        #expect(person.waits.value == [.push, nil])
        #expect(person.keeps.value.isEmpty)
        for (setting, sentence) in [("deny", "The sign-in was denied on the phone, so Snowflake refused it."),
                                    ("timeout", "The sign-in wasn’t approved on the phone in time. Sign in again, and approve it when the notification comes.")] {
            answer.set(setting)
            let denied = SnowflakeFakePerson()
            let error = await #expect(throws: SnowflakeError.self) {
                try await SnowflakeConnector(interaction: denied).open(profile, secrets: ConnectionSecrets(password: "secret"))
            }
            #expect(error?.reason == .mfa)
            #expect(error?.serverMessage.message == sentence)
            #expect(denied.waits.value == [.push, nil])
        }
    }

    @Test("A user who can't get a push is asked for the passcode instead")
    func pushUnavailable() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { request in
            let data = Server.loginData(request)
            if data["EXT_AUTHN_DUO_METHOD"] as? String == "push" {
                return Server.failure("394508", "Failed to authenticate: MFA with TOTP is required.", data: ["nextAction": "RETRY_LOGIN"])
            }
            return data["PASSCODE"] as? String == "123456" ? Server.login() : Server.failure("390127", "Incorrect passcode was specified.")
        }
        let person = SnowflakeFakePerson(passcodes: ["123456"])
        let session = try await SnowflakeConnector(interaction: person).open(server.profile(authentication: .passwordWithMFA(.push)),
                                                                              secrets: ConnectionSecrets(password: "secret"))
        await session.disconnect()
        #expect(person.problems.value == ["Snowflake can’t send a push for this user: type the passcode from the authenticator app."])
        #expect(person.waits.value == [.push, nil])
    }

    @Test("Snowflake's next steps are followed: the second factor sent again with the sign-in's context, then the tokens asked for")
    func nextActions() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { request in
            let body = Server.json(request)
            switch body["inFlightCtx"] as? String {
            case nil: return Server.success(["nextAction": "EXT_AUTHN_DUO_ALL", "inFlightCtx": "ctx-1"])
            case "ctx-1": return Server.success(["nextAction": "EXT_AUTHN_SUCCESS", "inFlightCtx": "ctx-2"])
            default: return Server.login()
            }
        }
        let person = SnowflakeFakePerson()
        let session = try await SnowflakeConnector(interaction: person).open(server.profile(authentication: .passwordWithMFA(.push)),
                                                                              secrets: ConnectionSecrets(password: "secret"))
        await session.disconnect()
        let requests = server.requests(to: Server.loginPath)
        #expect(requests.compactMap { Server.json($0)["inFlightCtx"] as? String } == ["ctx-1", "ctx-2"])
        #expect(Server.loginData(requests[1])["EXT_AUTHN_DUO_METHOD"] as? String == "push")
        #expect(Server.loginData(requests[2])["EXT_AUTHN_DUO_METHOD"] == nil)
        #expect(Server.loginData(requests[2])["PASSWORD"] as? String == "secret")
    }

    @Test("A kept MFA token goes with the password and skips the person; one Snowflake refuses is forgotten and the person asked")
    func keptToken() async throws {
        let server = try await Server.start()
        defer { server.stop() }
        server.on(Server.loginPath) { request in
            let data = Server.loginData(request)
            switch (data["TOKEN"] as? String, data["PASSCODE"] as? String) {
            case ("mfa-good", nil): return data["EXT_AUTHN_DUO_METHOD"] == nil ? Server.login(extra: ["mfaToken": NSNull()]) : Server.failure("390100", "No.")
            case ("mfa-stale", nil): return Server.failure("390127", "MFA token is invalid.")
            case ("mfa-new", nil): return Server.login()
            case (nil, "654321"): return Server.login(extra: ["mfaToken": "mfa-new"])
            default: return Server.failure("390100", "Incorrect username or password was specified.")
            }
        }
        let profile = server.profile(authentication: .passwordWithMFA(.passcode))
        let quiet = SnowflakeFakePerson()
        let session = try await SnowflakeConnector(interaction: quiet).open(profile, secrets: ConnectionSecrets(password: "secret", mfaToken: "mfa-good"))
        // A console's own session signs in with the token too, without the person.
        let console = try await session.openSnowflakeConnection(to: "")
        await console.close()
        await session.disconnect()
        #expect(quiet.problems.value.isEmpty)
        #expect(quiet.keeps.value.isEmpty)
        #expect(server.requests(to: Server.loginPath).allSatisfy { Server.loginData($0)["TOKEN"] as? String == "mfa-good" })

        var stale = profile
        stale.id = SnowflakeProfile.ID(UUID())
        let asked = SnowflakeFakePerson(passcodes: ["654321"])
        let again = try await SnowflakeConnector(interaction: asked).open(stale, secrets: ConnectionSecrets(password: "secret", mfaToken: "mfa-stale"))
        await again.disconnect()
        #expect(asked.keeps.value == ["mfaToken=nil", "mfaToken=mfa-new"])
        #expect(asked.problems.value == [nil])
        // The next window of the connection, opened with the secrets it had, uses the new token.
        let later = SnowflakeFakePerson()
        let third = try await SnowflakeConnector(interaction: later).open(stale, secrets: ConnectionSecrets(password: "secret", mfaToken: "mfa-stale"))
        await third.disconnect()
        #expect(later.problems.value.isEmpty)
        #expect(Server.loginData(try #require(server.requests(to: Server.loginPath).last))["TOKEN"] as? String == "mfa-new")
    }
}
