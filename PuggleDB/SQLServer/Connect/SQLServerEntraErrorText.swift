import Foundation

/// Plain sentences for Microsoft Entra ID's failures. When a sign-in's error quotes Entra's own words (an AADSTS error
/// code, or an OAuth error such as `invalid_client`), it's said as what happened and what to do, with the AADSTS code
/// kept for an administrator. SQL Server's refusal of a token whose account has no user in the database is said plainly
/// too. Any other message is left as it is: the client's are sentences already.
enum SQLServerEntraErrorText {
    /// An error as the editor shows it: the error's sentence, made plain when it quotes Microsoft Entra ID.
    static func message(_ error: any Error) -> String {
        plain(OpenConnection.message(error))
    }

    /// A message made plain when it quotes Microsoft Entra ID's codes; otherwise the message as it is.
    nonisolated static func plain(_ message: String) -> String {
        if let code = aadstsCode(in: message), let sentence = aadsts[code] {
            return sentence + " (Microsoft Entra ID’s error AADSTS\(code).)"
        }
        if let error = oauthError(in: message), let sentence = oauth[error] {
            return sentence
        }
        if message.localizedCaseInsensitiveContains("token-identified principal") {
            return tokenWithoutUser
        }
        return message
    }

    /// The digits after the first "AADSTS" in a message.
    nonisolated static func aadstsCode(in message: String) -> String? {
        guard let range = message.range(of: "AADSTS") else { return nil }
        let digits = message[range.upperBound...].prefix { $0.isASCII && $0.isNumber }
        return digits.count >= 4 ? String(digits) : nil
    }

    /// The first OAuth error code a message holds as a word of its own.
    nonisolated static func oauthError(in message: String) -> String? {
        let words = message.split { !($0.isLetter || $0 == "_") }.map { $0.lowercased() }
        return words.first { oauth[$0] != nil }
    }

    /// SQL Server accepted the token, but the database has no user for its account.
    nonisolated static let tokenWithoutUser = """
        Microsoft Entra ID signed you in, but the database has no user for this account. An administrator must add one \
        (CREATE USER [you@example.com] FROM EXTERNAL PROVIDER), or open a database the account has a user in, on the Server tab.
        """

    /// Microsoft Entra ID's AADSTS error codes, as sentences.
    nonisolated static let aadsts: [String: String] = {
        var sentences: [String: String] = [:]
        func add(_ codes: [String], _ sentence: String) {
            for code in codes { sentences[code] = sentence }
        }
        add(["50020", "16000"], "This account isn’t in the server’s directory (tenant). Sign in with an account from that directory, or ask its administrator to invite yours.")
        add(["50034"], "Microsoft Entra ID doesn’t know this account. Check the account’s name.")
        add(["50053"], "The account is locked after too many sign-in attempts. Wait a while and try again, or ask your administrator to unlock it.")
        add(["50055"], "The account’s password has expired. Change it, then sign in again.")
        add(["50057"], "The account is disabled. Ask your administrator.")
        add(["50074", "50076", "50079"], "Your organization asks for multifactor authentication, which this way of signing in can’t do. Sign in in the browser or with a code instead.")
        add(["50097", "50158"], "Your organization asks for a check this way of signing in can’t do. Sign in in the browser instead.")
        add(["50105"], "Your account hasn’t been given access to PuggleDB’s application. Ask your administrator to assign it to you.")
        add(["50126"], "The account’s name or password is wrong.")
        add(["50128", "50059"], "Microsoft Entra ID couldn’t tell which directory (tenant) to sign in to. Check the account, or a service principal’s directory (tenant) ID.")
        add(["50173", "70008", "70043", "700082"], "The sign-in has expired. Sign in again.")
        add(["53000", "53001", "53002", "53003"], "Your organization’s Conditional Access policy blocked this sign-in, for example because it allows only managed devices. Ask your administrator.")
        add(["65001"], "PuggleDB’s application needs consent before it can sign you in to Azure SQL Database. Sign in in the browser to give it, or ask your administrator to consent for your organization.")
        add(["65004"], "The sign-in stopped because consent to PuggleDB’s application wasn’t given.")
        add(["90094", "90095"], "Your organization needs an administrator to approve PuggleDB’s application first. Ask your administrator to grant consent.")
        add(["700016"], "This application (client) ID isn’t registered in the directory (tenant). Check the IDs, or ask your administrator to add the application.")
        add(["7000215"], "The client secret is wrong. Type the secret’s value, not its ID, from the app registration.")
        add(["7000222"], "The client secret has expired. Make a new one in the app registration, and type it here.")
        add(["7000218"], "The application isn’t allowed to sign in without a secret. Whoever built this copy of PuggleDB must allow public client flows in its registration.")
        add(["50011", "500113"], "The sign-in page’s return address doesn’t match the application’s registration. Whoever built this copy of PuggleDB must add http://localhost as a redirect address in its registration.")
        add(["90002", "900023"], "Microsoft Entra ID doesn’t know this directory (tenant). Check the tenant ID or domain.")
        add(["500011", "50001"], "Azure SQL Database isn’t available in this directory (tenant). Check the server and the directory.")
        add(["70011"], "Microsoft Entra ID didn’t accept the resource the sign-in asked for.")
        add(["70019", "70020"], "The code expired before anyone signed in with it. Try again, and enter the code within 15 minutes.")
        add(["9002313", "900144"], "Microsoft Entra ID refused the sign-in request as incomplete.")
        return sentences
    }()

    /// OAuth error codes, as sentences.
    nonisolated static let oauth: [String: String] = [
        "authorization_declined": "The sign-in was declined on the sign-in page.",
        "expired_token": "The code expired before anyone signed in with it. Try again, and enter the code within 15 minutes.",
        "access_denied": "The sign-in was cancelled or refused on the sign-in page.",
        "invalid_client": "Microsoft Entra ID didn’t accept the application’s credentials. Check the application (client) ID and the client secret.",
        "unauthorized_client": "The application isn’t allowed to sign in this way. Check its app registration.",
        "invalid_grant": "The sign-in has expired or was revoked. Sign in again.",
        "interaction_required": "Microsoft Entra ID needs you to sign in in the browser.",
        "consent_required": "Microsoft Entra ID needs you to sign in in the browser, to give PuggleDB’s application consent.",
        "login_required": "Microsoft Entra ID needs you to sign in in the browser.",
        "invalid_scope": "Microsoft Entra ID didn’t accept the resource the sign-in asked for.",
        "temporarily_unavailable": "Microsoft Entra ID is busy. Try again in a moment.",
    ]
}
