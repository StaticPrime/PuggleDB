import Foundation

extension SnowflakeSignIn {
    /// Single sign-on in the browser (`EXTERNALBROWSER`): with a kept ID token while Snowflake takes it (`ID_TOKEN`);
    /// else Snowflake gives the address to sign in at and a proof key (`/session/authenticator-request`), the browser
    /// signs in through the company's identity provider and comes back to a listener on 127.0.0.1 with a token, and
    /// PuggleDB signs in with the token and the proof key. ID tokens are asked for (`CLIENT_STORE_TEMPORARY_CREDENTIAL`);
    /// Snowflake gives one only where the account allows it (`ALLOW_ID_TOKEN`), and it's kept unless the person said no.
    /// Only one sign-in of a connection opens the browser at a time; one that waited tries the ID token the other got.
    func signInWithBrowser(_ request: SnowflakeLoginRequest) async throws -> SnowflakeLoginResult {
        let request = request.with("CLIENT_STORE_TEMPORARY_CREDENTIAL", true)
        if let result = try await signInWithKeptIDToken(request) { return result }
        guard let interaction else {
            throw SnowflakeError(.signInRefused,
                                 message: "This connection signs in with single sign-on in the browser, which needs someone at the Mac: it can’t sign in here.")
        }
        return try await tokens.takingTurn {
            if let result = try await signInWithKeptIDToken(request) { return result }
            return try await signInInBrowser(request, interaction: interaction)
        }
    }

    /// The sign-in with the kept ID token, when there is one; nil when there's none or Snowflake no longer takes it
    /// (390195; then it's forgotten). A network failure and a cancel still throw.
    private func signInWithKeptIDToken(_ request: SnowflakeLoginRequest) async throws -> SnowflakeLoginResult? {
        guard let kept = tokens.token(.idToken) else { return nil }
        let reply = try await loginReply(fields: ["AUTHENTICATOR": "ID_TOKEN", "TOKEN": kept], request)
        if reply.success, let data = reply.data, data.token?.isEmpty == false {
            if let renewed = data.idToken, !renewed.isEmpty, renewed != kept { await keep(renewed, as: .idToken) }
            return try Self.result(of: data)
        }
        await keep(nil, as: .idToken)
        return nil
    }

    /// Signs in through the browser: the listener first (its port goes to Snowflake), then the address Snowflake gives
    /// opened, with the person told what the sign-in waits for until the browser comes back.
    private func signInInBrowser(_ request: SnowflakeLoginRequest, interaction: any SnowflakeSignInInteraction) async throws -> SnowflakeLoginResult {
        let listener = SnowflakeRedirectListener(expecting: .token(accountOrigin: profile.baseURL))
        defer { listener.stop() }
        let port = try await listener.start()
        let (address, proofKey) = try await singleSignOnAddress(port: port, request)
        let received = try await waitForBrowser(at: address, listener: listener, interaction: interaction)
        guard let token = received.token else {
            throw SnowflakeError(.invalidReply, message: "The browser came back without Snowflake’s token. Sign in again.")
        }
        let data = try await login(fields: ["AUTHENTICATOR": "EXTERNALBROWSER", "TOKEN": token, "PROOF_KEY": proofKey], request)
        let result = try Self.result(of: data)
        if received.consents, let idToken = data.idToken, !idToken.isEmpty { await keep(idToken, as: .idToken) }
        return result
    }

    /// Opens `address` in the browser and waits for it to come back to `listener`, telling the person meanwhile.
    func waitForBrowser(at address: URL, listener: SnowflakeRedirectListener, interaction: any SnowflakeSignInInteraction) async throws
        -> SnowflakeRedirectListener.Received {
        await interaction.signInWaiting(.browser(address), for: context)
        do {
            try await interaction.openInBrowser(address, for: context)
            let received = try await listener.received(within: browserTimeout)
            await interaction.signInWaiting(nil, for: context)
            return received
        } catch {
            await interaction.signInWaiting(nil, for: context)
            throw Task.isCancelled ? CancellationError() : error
        }
    }

    /// Asks Snowflake where the browser signs in, for a listener on `port`: the address and the sign-in's proof key.
    private func singleSignOnAddress(port: UInt16, _ request: SnowflakeLoginRequest) async throws -> (URL, String) {
        var data = clientData(account: request.account, user: request.user)
        data["AUTHENTICATOR"] = "EXTERNALBROWSER"
        data["BROWSER_MODE_REDIRECT_PORT"] = String(port)
        let body = try JSONSerialization.data(withJSONObject: ["data": data])
        let httpRequest = SnowflakeHTTPRequest(method: "POST", path: "/session/authenticator-request",
                                               query: [("requestId", UUID().uuidString.lowercased()), ("request_guid", UUID().uuidString.lowercased())],
                                               headers: [("Content-Type", "application/json"), ("Accept", "application/json")], body: body,
                                               timeout: loginTimeout)
        let reply = try SnowflakeSessionLink.decode(SnowflakeLoginData.self, from: try await request.http.send(httpRequest), during: "starting single sign-on")
        guard reply.success else {
            throw Self.refusal(code: reply.codeNumber, message: reply.message, authentication: profile.authentication, user: request.user)
        }
        guard let text = reply.data?.ssoURL, let address = URL(string: text), Self.mayOpen(address), let proofKey = reply.data?.proofKey,
              !proofKey.isEmpty else {
            throw SnowflakeError(.invalidReply,
                                 message: "Snowflake didn’t say where to sign in with single sign-on. Check that the account has an identity provider set up for this user.")
        }
        return (address, proofKey)
    }

    /// Whether an address may go to the browser: HTTPS, or plain HTTP on this Mac (a stand-in, tests).
    static func mayOpen(_ address: URL) -> Bool {
        switch address.scheme?.lowercased() {
        case "https": address.host?.isEmpty == false
        case "http": SnowflakeProfile.isLoopback(address.host ?? "")
        default: false
        }
    }
}
