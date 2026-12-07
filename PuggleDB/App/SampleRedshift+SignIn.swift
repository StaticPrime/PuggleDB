#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the SignIn area: nothing. A sign-in sends no statements of its own; it hands
/// the client a password or a token before the session starts (`RedshiftSignInPrompts`, and the Kit's sign-ins).
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements: the area has none, so nil.
    static func signInAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        nil
    }
}
#endif
