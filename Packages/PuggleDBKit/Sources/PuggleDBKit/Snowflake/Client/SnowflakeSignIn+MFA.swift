import Foundation

/// What every login request of one sign-in shares: who signs in, where the session starts, the session parameters and
/// the client that sends it.
struct SnowflakeLoginRequest {
    var user: String
    var account: String
    var start: SnowflakeSessionContext
    var sessionParameters: [String: Any]
    var http: SnowflakeHTTPClient

    /// The same request with one more session parameter.
    func with(_ name: String, _ value: Any) -> SnowflakeLoginRequest {
        var copy = self
        copy.sessionParameters[name] = value
        return copy
    }
}

extension SnowflakeSignIn {
    /// Password and MFA: with a kept MFA token while Snowflake takes it, else a push the person approves or a passcode
    /// they type (asked again, with the reason, when it's wrong). MFA tokens are asked for (`CLIENT_REQUEST_MFA_TOKEN`);
    /// Snowflake gives one only where the account allows it (`ALLOW_CLIENT_MFA_CACHING`), and it's kept. Only one sign-in
    /// of a connection asks the person at a time; one that waited tries the token the other was given.
    func signInWithMFA(_ method: SnowflakeMFAMethod, _ request: SnowflakeLoginRequest) async throws -> SnowflakeLoginResult {
        let password = try password()
        let request = request.with("CLIENT_REQUEST_MFA_TOKEN", true)
        let fields: [String: Any] = ["AUTHENTICATOR": "USERNAME_PASSWORD_MFA", "PASSWORD": password]
        if let result = try await signInWithKeptMFAToken(fields, request) { return result }
        guard let interaction else {
            throw SnowflakeError(.mfa, message: "This connection signs in with MFA, which needs someone to approve the sign-in: it can’t sign in here.")
        }
        return try await tokens.takingTurn {
            if let result = try await signInWithKeptMFAToken(fields, request) { return result }
            switch method {
            case .push:
                return try await signInWithPush(fields, request, interaction: interaction)
            case .passcode:
                return try await signInWithPasscode(fields, request, interaction: interaction, problem: nil)
            }
        }
    }

    /// The sign-in with the kept MFA token, when there is one; nil when there's none or Snowflake no longer takes it
    /// (then it's forgotten). A wrong password, a network failure and a cancel still throw.
    private func signInWithKeptMFAToken(_ fields: [String: Any], _ request: SnowflakeLoginRequest) async throws -> SnowflakeLoginResult? {
        guard let kept = tokens.token(.mfaToken) else { return nil }
        var withToken = fields
        withToken["TOKEN"] = kept
        let reply = try await loginReply(fields: withToken, request)
        if reply.success, let data = reply.data, data.token?.isEmpty == false {
            // Snowflake usually gives no new token for a kept one: the kept one stays.
            if let renewed = data.mfaToken, !renewed.isEmpty, renewed != kept { await keep(renewed, as: .mfaToken) }
            return try Self.result(of: data)
        }
        if !reply.success, reply.codeNumber == 390100 {
            throw Self.refusal(code: 390100, message: reply.message, authentication: profile.authentication, user: request.user)
        }
        await keep(nil, as: .mfaToken)
        return nil
    }

    /// The sign-in by push: Snowflake holds the request until the person approves it on their phone (or denies it, or
    /// lets it time out). Where the user can't get a push, the passcode is asked for instead.
    private func signInWithPush(_ fields: [String: Any], _ request: SnowflakeLoginRequest, interaction: any SnowflakeSignInInteraction) async throws
        -> SnowflakeLoginResult {
        var push = fields
        push["EXT_AUTHN_DUO_METHOD"] = "push"
        await interaction.signInWaiting(.push, for: context)
        do {
            let data = try await mfaLogin(push, request, timeout: loginTimeout + 120)
            await interaction.signInWaiting(nil, for: context)
            return try await keepingMFAToken(of: data)
        } catch let error as SnowflakeError where error.code == 390132 || error.code == 394508 {
            // No push for this user (its MFA is an authenticator app's passcode): ask for that.
            await interaction.signInWaiting(nil, for: context)
            return try await signInWithPasscode(fields, request, interaction: interaction,
                                                problem: "Snowflake can’t send a push for this user: type the passcode from the authenticator app.")
        } catch {
            await interaction.signInWaiting(nil, for: context)
            throw error
        }
    }

    /// The sign-in by passcode, asked again with the reason when Snowflake refuses it, three times at most.
    private func signInWithPasscode(_ fields: [String: Any], _ request: SnowflakeLoginRequest, interaction: any SnowflakeSignInInteraction,
                                    problem first: String?) async throws -> SnowflakeLoginResult {
        var problem = first
        for attempt in 1...3 {
            let passcode = try await interaction.passcode(for: context, problem: problem).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !passcode.isEmpty else { throw CancellationError() }
            var withPasscode = fields
            withPasscode["EXT_AUTHN_DUO_METHOD"] = "passcode"
            withPasscode["PASSCODE"] = passcode
            do {
                return try await keepingMFAToken(of: try await mfaLogin(withPasscode, request, timeout: loginTimeout))
            } catch let error as SnowflakeError where Self.asksForPasscodeAgain(error) {
                guard attempt < 3 else {
                    throw SnowflakeError(.mfa, code: error.code, message: "Snowflake refused the passcode three times. Sign in again with a new one.",
                                         detail: error.serverMessage.detail)
                }
                // 394508 asks for an authenticator app's passcode, which this was meant to be.
                problem = error.code == 394508 ? Self.refusal(code: 390127, message: nil).serverMessage.message : error.serverMessage.message
            }
        }
        throw CancellationError()
    }

    /// Whether a refused passcode is worth asking for again: not when the password is wrong, the user isn't enrolled
    /// or MFA is locked, nor when Snowflake couldn't be reached.
    static func asksForPasscodeAgain(_ error: SnowflakeError) -> Bool {
        guard error.reason == .mfa || error.reason == .signInRefused else { return false }
        return ![390100, 390122, 390123].contains(error.code ?? 0)
    }

    /// A login request of an MFA sign-in, followed where Snowflake asks for the next step: a reply that wants the
    /// second factor is sent again with its context and the method, and one that says the factor was approved is sent
    /// once more for the session's tokens.
    private func mfaLogin(_ fields: [String: Any], _ request: SnowflakeLoginRequest, timeout: TimeInterval) async throws -> SnowflakeLoginData {
        var inFlight: JSONValue?
        var sent = fields
        for _ in 0..<3 {
            let reply = try await loginReply(fields: sent, inFlightContext: inFlight, request, timeout: timeout)
            if reply.success, let data = reply.data, data.token?.isEmpty == false { return data }
            switch reply.data?.nextAction {
            case "EXT_AUTHN_DUO_ALL", "EXT_AUTHN_DUO_PUSH_N_PASSCODE":
                guard let context = reply.data?.inFlightContext else { break }
                inFlight = context
                if sent["EXT_AUTHN_DUO_METHOD"] == nil { sent["EXT_AUTHN_DUO_METHOD"] = "push" }
                continue
            case "EXT_AUTHN_SUCCESS":
                guard let context = reply.data?.inFlightContext else { break }
                inFlight = context
                sent = fields.filter { $0.key != "EXT_AUTHN_DUO_METHOD" && $0.key != "PASSCODE" }
                continue
            default:
                break
            }
            if !reply.success {
                throw Self.refusal(code: reply.codeNumber ?? reply.data?.errorCode.flatMap { Int($0) }, message: reply.message,
                                   authentication: profile.authentication, user: request.user)
            }
            throw SnowflakeError(.invalidReply, message: "Snowflake’s reply to the sign-in had no session token.")
        }
        throw SnowflakeError(.mfa, message: "Snowflake kept asking for the second factor without signing in. Sign in again.")
    }

    /// The result, keeping the MFA token Snowflake gave, when it gave one.
    private func keepingMFAToken(of data: SnowflakeLoginData) async throws -> SnowflakeLoginResult {
        let result = try Self.result(of: data)
        if let token = data.mfaToken, !token.isEmpty { await keep(token, as: .mfaToken) }
        return result
    }
}

extension JSONValue {
    /// The value as `JSONSerialization` writes it.
    var snowflakeJSONObject: Any {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.snowflakeJSONObject)
        case .object(let values): values.mapValues(\.snowflakeJSONObject)
        }
    }
}
