import Foundation

/// Why a sign-in through an identity provider (or IAM Identity Center, or AWS STS) failed, in a sentence, with what the
/// identity provider or AWS said in its own words when it said something.
public struct AWSSignInError: LocalizedError, Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        /// The connection's settings can't work as they are.
        case configuration
        /// The identity provider, IAM Identity Center or AWS refused.
        case refused
        /// The identity provider, IAM Identity Center or AWS couldn't be reached.
        case unreachable
        /// A reply PuggleDB couldn't read.
        case invalidReply
        /// The browser didn't come back in time.
        case timedOut
        /// The sign-in needs someone at the Mac, and there's nobody to ask.
        case needsPerson
    }

    public var reason: Reason
    /// What went wrong and what to do, in PuggleDB's words.
    public var message: String
    /// What the identity provider or AWS said: "The identity provider said: …".
    public var detail: String?

    public init(_ reason: Reason, _ message: String, detail: String? = nil) {
        self.reason = reason
        self.message = message
        self.detail = detail
    }

    /// A setting that can't work, in a sentence.
    static func configuration(_ message: String) -> AWSSignInError {
        AWSSignInError(.configuration, message)
    }

    public var errorDescription: String? {
        guard let detail, !detail.isEmpty else { return message }
        return message + " " + detail
    }
}
