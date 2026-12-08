import Foundation

/// The browser's part of a sign-in: a listener on 127.0.0.1 for the browser to come back to, the browser opened at the
/// sign-in's address, a wait for what it brings back, and the identity provider's refusal read from it. Amazon
/// Redshift's and Amazon DynamoDB's sign-ins share it, each showing the person their own sheets.
enum AWSBrowserSignIn {
    /// The shortest wait for the browser, in seconds, whatever the settings say.
    static let minimumTimeoutSeconds = 10

    /// Sends the person to the browser, at the address `address` makes for the listener's port, shows that the sign-in
    /// waits for them (`waiting` with the address, then with nil once it's over), and returns what the browser brought
    /// back to the listener. The wait ends after `timeoutSeconds` (at least `minimumTimeoutSeconds`), or with
    /// `CancellationError` when the task is cancelled.
    static func run(port: Int, timeoutSeconds: Int, expecting expected: AWSSignInListener.Expected, address: (UInt16) async throws -> URL,
                    waiting: (URL?) async -> Void, open: (URL) async throws -> Void) async throws -> AWSSignInListener.Received {
        guard let requested = UInt16(exactly: port) else {
            throw AWSSignInError.configuration("\(port) isn’t a port the browser can come back to. Use one from 1024 to 65535.")
        }
        let listener = AWSSignInListener(port: requested, expecting: expected)
        defer { listener.stop() }
        let url = try await address(try await listener.start())
        await waiting(url)
        do {
            try await open(url)
            let timeout = max(timeoutSeconds, minimumTimeoutSeconds)
            let received = try await listener.received(within: .seconds(timeout))
            await waiting(nil)
            return received
        } catch {
            await waiting(nil)
            throw error
        }
    }

    /// The code the browser brought back; the identity provider's refusal in a sentence when it sent an error instead.
    static func code(in received: AWSSignInListener.Received, from provider: String) throws -> String {
        if let error = received.error {
            let said = cleaned(received.errorDescription)
            let detail = "\(provider) said: " + (said.map { $0 + " (\(error))" } ?? error)
            switch error {
            case "access_denied":
                throw AWSSignInError(.refused, "\(provider) didn’t sign you in: the sign-in was declined, or this account may not use the app.", detail: detail)
            case "consent_required", "interaction_required", "login_required":
                throw AWSSignInError(.refused, "\(provider) needs more from you before it signs you in. Sign in again and finish every step in the browser.",
                                     detail: detail)
            default:
                throw AWSSignInError(.refused, "\(provider) didn’t sign you in.", detail: detail)
            }
        }
        guard let code = received.code else {
            throw AWSSignInError(.invalidReply, "\(provider) sent the browser back without a sign-in code.")
        }
        return code
    }

    /// The text trimmed; nil when that leaves nothing.
    static func cleaned(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
