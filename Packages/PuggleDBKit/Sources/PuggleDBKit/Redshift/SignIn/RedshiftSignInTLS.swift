import Foundation
import Network

extension RedshiftProfile {
    /// The sentence that refuses an identity provider's token without TLS, as the connector has always worded it.
    static let tokenNeedsTLS = "An identity provider’s token works like a password, so PuggleDB sends it only over TLS. Choose the SSL mode "
        + "require, verify-ca or verify-full."

    /// Why the sign-in can't go as the SSL mode says, in a sentence saying what to change; nil when it can. Redshift's
    /// connector refuses such a connection before anything is sent, wherever it came from (a redshift:// link, a saved
    /// file, a task), and the editor refuses the settings with the same sentence.
    ///
    /// - IAM's temporary password (GetClusterCredentials, Serverless GetCredentials), and the one single sign-on gets from
    ///   IAM (SAML, OpenID Connect), go to a host that isn't this Mac only with an SSL mode that requires TLS: require,
    ///   verify-ca or verify-full. disable, allow and prefer may send them without it. A local Redshift stand-in may take
    ///   them without TLS.
    /// - An identity provider's token (IAM Identity Center, Microsoft Entra ID, a pasted one) never goes without TLS:
    ///   disable and allow are refused wherever it goes, and prefer too to a host that isn't this Mac.
    /// - A password, the person's own or AWS Secrets Manager's, follows the SSL mode, as PostgreSQL's does.
    public var signInTLSProblem: String? {
        guard !sslMode.requiresTLS else { return nil }
        let local = sendsToThisMacOnly
        switch authentication {
        case .password, .secretsManager:
            return nil
        case .iam:
            return local ? nil : Self.onlyOverTLS("IAM’s temporary password")
        case .browserSSO(let settings) where settings.signsInThroughIAM:
            return local ? nil : Self.onlyOverTLS("the temporary password single sign-on gets from IAM")
        case .browserSSO, .identityProviderToken:
            return local && sslMode == .prefer ? nil : Self.tokenNeedsTLS
        }
    }

    /// "PuggleDB sends IAM’s temporary password only over TLS, …", saying what to change.
    private static func onlyOverTLS(_ what: String) -> String {
        "PuggleDB sends \(what) only over TLS, unless Redshift is on this Mac. Choose the SSL mode require, verify-ca or verify-full in the "
            + "connection’s TLS settings."
    }

    /// Whether what the connection sends goes no further than this Mac: its host is this Mac (localhost, 127.0.0.0/8,
    /// ::1), reached directly, through an SSH tunnel (where the SSH server is the host), or through a proxy on this Mac.
    /// A connection without a host goes where AWS says, which isn't this Mac.
    var sendsToThisMacOnly: Bool {
        guard Self.isLoopback(host) else { return false }
        guard let proxy, !usesSSH else { return true }
        return Self.isLoopback(proxy.host)
    }

    /// Whether `host` names this Mac: localhost, 127.0.0.0/8 or ::1, bracketed or not.
    static func isLoopback(_ host: String) -> Bool {
        let name = host.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if name == "localhost" || name == "localhost." { return true }
        // Network's isLoopback takes 127.0.0.1 alone; the whole of 127.0.0.0/8 is this Mac.
        if let address = IPv4Address(name) { return address.rawValue.first == 127 }
        if let address = IPv6Address(name) { return address.isLoopback }
        return false
    }
}

extension RedshiftConnector {
    /// Fails Test Connection's `connecting` step, before anything is sent or asked of AWS, the browser or the person, when
    /// the sign-in can't go as the SSL mode says (`RedshiftProfile.signInTLSProblem`).
    static func checkSignInTLS(_ profile: RedshiftProfile, steps: StepReporter) throws {
        guard let problem = profile.signInTLSProblem else { return }
        let host = endpointHost(profile)
        let place = host.isEmpty ? "the endpoint AWS gives" : HostAddress(host: host, port: profile.port).displayString
        steps.running(.connecting, "Connecting to \(place)…")
        throw DatabaseError.configuration(message: problem)
    }
}
