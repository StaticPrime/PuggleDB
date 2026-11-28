import Foundation

/// The parts Kerberos, AWS and OIDC sign-in use that outlive one connect: the OIDC tokens and agreements of the app's
/// run, and the system services, which tests replace.
struct SignInServices: Sendable {
    var oidcSessions = OIDCSessions()
    var kerberos: any KerberosClient = SystemKerberos()
    var hostCanonicalizer: any HostCanonicalizing = SystemHostCanonicalizer()
    /// Where AWS credentials come from when a connection leaves them empty.
    var environment: @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment }
    /// The port the browser comes back to after signing in with an identity provider.
    var oidcRedirectPort = OIDCBrowserFlow.defaultRedirectPort
    /// How long the person has to sign in in the browser.
    var oidcTimeout = OIDCBrowserFlow.defaultTimeout

    init() {}
}

/// A connection's GSSAPI, MONGODB-AWS or MONGODB-OIDC settings made ready to sign in, or what's wrong with them, found
/// before anything is sent.
struct ExternalSignIn {
    var aws: AWSSignIn?
    var kerberos: KerberosSignIn?
    var oidc: OIDCSignInContext?
    var problem: DatabaseError?

    init(request: ConnectionRequest, oidcSignIn: (any OIDCSignIn)?, services: SignInServices) {
        let profile = request.profile
        let auth = profile.auth
        if let propertyProblem = auth.propertyProblem {
            problem = .configuration(message: propertyProblem.message)
            return
        }
        switch auth.mechanism {
        case .gssapi:
            if auth.username.isEmpty {
                problem = .configuration(message: "Enter the Kerberos user principal, like alice@EXAMPLE.COM.")
            }
            kerberos = KerberosSignIn(settings: KerberosSettings(auth.properties), client: services.kerberos, canonicalizer: services.hostCanonicalizer)
        case .aws:
            let (source, sourceProblem) = Self.awsSource(auth: auth, secrets: request.secrets, environment: services.environment)
            problem = sourceProblem
            aws = AWSSignIn(source: source, environment: services.environment)
        case .oidc:
            if let environment = auth.properties[Authentication.Property.environment], !environment.isEmpty {
                problem = .configuration(
                    message: "ENVIRONMENT:\(environment) is for apps running on a cloud’s own machines. PuggleDB signs you in through your browser: "
                        + "remove ENVIRONMENT from the connection’s authentication settings."
                )
                return
            }
            guard let oidcSignIn else {
                problem = .configuration(message: "Signing in with an identity provider needs a browser, which isn’t available here.")
                return
            }
            let key = OIDCSessions.CacheKey(connection: profile.id, endpoint: profile.endpoint, principal: auth.username)
            var flow = OIDCBrowserFlow(signIn: oidcSignIn, sessions: services.oidcSessions, connectionID: profile.id, connectionName: profile.name)
            flow.redirectPort = services.oidcRedirectPort
            flow.timeout = services.oidcTimeout
            oidc = OIDCSignInContext(
                cache: services.oidcSessions.cache(for: key),
                flow: flow,
                allowedHosts: OIDCAllowedHosts.patterns(from: auth.properties[Authentication.Property.allowedHosts])
            )
        case .none, .automatic, .scramSHA1, .scramSHA256, .x509, .plain:
            break
        }
    }

    /// The connection's access key ID, secret access key and session token when any is given (all that's needed must
    /// be), else the environment's.
    private static func awsSource(
        auth: Authentication,
        secrets: ConnectionSecrets,
        environment: @Sendable () -> [String: String]
    ) -> (AWSCredentialSource, DatabaseError?) {
        let id = auth.username
        let secret = secrets.password ?? ""
        let token = secrets.awsSessionToken.flatMap { $0.isEmpty ? nil : $0 }
        let credentials = AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
        if id.isEmpty, secret.isEmpty, token == nil {
            guard AWSCredentials.environment(environment()) != nil else {
                return (.environment, .configuration(message: "Enter the AWS access key ID and secret access key."))
            }
            return (.environment, nil)
        }
        if id.isEmpty { return (.connection(credentials), .configuration(message: "Enter the AWS access key ID that goes with the secret access key.")) }
        if secret.isEmpty {
            return (.connection(credentials), .configuration(message: "Enter the secret access key that goes with the access key ID (\(credentials.shortAccessKeyID))."))
        }
        return (.connection(credentials), nil)
    }
}

extension Authenticator {
    /// Test Connection's sentence while signing in. AWS's user name is an access key ID, which isn't shown whole.
    var signingInText: String {
        switch mechanism {
        case .aws: "Signing in with AWS IAM…"
        case .oidc: "Signing in with your identity provider…"
        default: username.isEmpty ? "Signing in…" : "Signing in as \(username)…"
        }
    }
}
