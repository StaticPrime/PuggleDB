import Foundation

/// Why an SSH connection failed or ended. `databaseError(server:)` gives the sentence people see, naming the SSH
/// server. None of them quotes a password, a passphrase or a key; text the server sent is shortened and stripped of
/// control characters first.
enum SSHError: Error, Hashable, Sendable {
    /// The byte stream failed: the server couldn't be reached, or the connection dropped. Its own error names the
    /// server already.
    case transport(DatabaseError)
    /// The server didn't answer with an SSH-2 version line.
    case notSSH
    case protocolViolation(String)
    /// A packet failed its MAC or AEAD tag.
    case integrityFailure
    case noCommonAlgorithm(kind: String, serverOffers: [String])
    /// Strict key exchange forbids what the server sent during the first key exchange.
    case strictKeyExchangeViolation(String)
    /// The host key, or its signature over the exchange, can't be used.
    case unusableHostKey(String)
    case hostKeySignatureInvalid
    /// A later key exchange presented another host key than the first.
    case hostKeyChanged
    case hostKeyNotTrusted(SSHHostKey)
    case noHostKeyVerifier
    /// The server sent DISCONNECT.
    case disconnected(String)
    case passwordRefused(user: String)
    case keyRefused(user: String, key: String)
    case passwordChangeRequired(user: String)
    /// None of the server's sign-in methods works with what the profile has.
    case authenticationMethodsUnavailable(user: String, offered: [String], have: String)
    /// The server accepted one method and then asked for another as well.
    case additionalAuthenticationRequired(user: String, remaining: [String])
    /// Keyboard-interactive asked for something other than the password.
    case unanswerablePrompt(String)
    case keyFile(SSHKeyFileError)
    case missingSecret(String)
    case keepaliveTimeout
    case handshakeTimedOut(Duration)
    case channelOpenFailed(target: String, reason: String)
    case closedByClient

    /// The error as people read it, for the SSH server `server` ("bastion.example.com", or with its port).
    func databaseError(server: String) -> DatabaseError {
        switch self {
        case .transport(let error):
            return error
        case .notSSH:
            return .connection(message: "\(server) didn’t answer as an SSH server. Check the SSH host and port.")
        case .protocolViolation(let detail):
            return .connection(message: "The SSH server \(server) broke the SSH protocol (\(detail)), so PuggleDB closed the connection.")
        case .integrityFailure:
            return .connection(message: "A message from the SSH server \(server) failed its integrity check, so PuggleDB closed the connection. Something on the network may be changing the traffic.")
        case .noCommonAlgorithm(let kind, let offered):
            let list = offered.isEmpty ? "none" : offered.prefix(12).joined(separator: ", ")
            return .configuration(message: "PuggleDB and the SSH server \(server) have no \(kind) in common. The server offers: \(list).")
        case .strictKeyExchangeViolation(let detail):
            return .connection(message: "The SSH server \(server) sent \(detail) during the key exchange, which strict key exchange forbids, so PuggleDB closed the connection. Something on the network may be tampering with it.")
        case .unusableHostKey(let detail):
            return .configuration(message: "The SSH server \(server) presented a host key PuggleDB can’t use: \(detail).")
        case .hostKeySignatureInvalid:
            return .connection(message: "The SSH server \(server) couldn’t prove it holds its host key: its signature over the key exchange is wrong. PuggleDB didn’t connect.")
        case .hostKeyChanged:
            return .connection(message: "The SSH server \(server) presented a different host key when the connection’s keys were renewed, so PuggleDB closed the connection.")
        case .hostKeyNotTrusted(let key):
            return .configuration(message: "The host key of \(server) (\(key.typeDescription), \(key.fingerprint)) isn’t trusted, so PuggleDB didn’t connect.")
        case .noHostKeyVerifier:
            return .configuration(message: "PuggleDB can’t check the host key of \(server) here, so it didn’t connect.")
        case .disconnected(let reason):
            return .connection(message: "The SSH server \(server) closed the connection: \(reason).")
        case .passwordRefused(let user):
            return .configuration(message: "The SSH server \(server) refused the password for \(user).")
        case .keyRefused(let user, let key):
            return .configuration(message: "The SSH server \(server) refused the key \(key) for \(user).")
        case .passwordChangeRequired(let user):
            return .configuration(message: "The SSH server \(server) requires \(user) to choose a new password. Change it in a terminal, then connect again.")
        case .authenticationMethodsUnavailable(let user, let offered, let have):
            let list = offered.isEmpty ? "none" : offered.joined(separator: ", ")
            return .configuration(message: "The SSH server \(server) doesn’t let \(user) sign in with \(have). It accepts: \(list).")
        case .additionalAuthenticationRequired(let user, let remaining):
            return .configuration(message: "The SSH server \(server) also requires \(user) to sign in with \(remaining.joined(separator: " or ")), which PuggleDB can’t do in the same connection.")
        case .unanswerablePrompt(let prompt):
            return .configuration(message: "The SSH server \(server) asks for more than the password (“\(prompt)”), which PuggleDB can’t answer.")
        case .keyFile(let error):
            return .configuration(message: error.message)
        case .missingSecret(let message):
            return .configuration(message: message)
        case .keepaliveTimeout:
            return .connection(message: "The SSH server \(server) stopped answering.")
        case .handshakeTimedOut(let limit):
            return .connection(message: "Couldn’t connect to the SSH server \(server) within \(limit.wholeSecondsText): it didn’t finish the SSH handshake.")
        case .channelOpenFailed(let target, let reason):
            return .connection(message: "The SSH server \(server) couldn’t connect to \(target): \(reason).")
        case .closedByClient:
            return .connection(message: "The SSH tunnel to \(server) closed.")
        }
    }

    /// Text a server sent, made safe to show: control characters dropped, at most 200 characters.
    static func sanitized(_ text: String) -> String {
        let printable = String(text.unicodeScalars.filter { !$0.properties.isNoncharacterCodePoint && $0.properties.generalCategory != .control }.map(Character.init))
        let trimmed = printable.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
    }
}
