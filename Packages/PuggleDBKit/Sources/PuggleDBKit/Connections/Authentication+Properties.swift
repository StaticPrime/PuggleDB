extension Authentication {
    /// The names of `properties`, as connection strings' `authMechanismProperties` spell them. Names compare
    /// case-insensitively (authentication spec); PuggleDB keeps them in this spelling.
    public enum Property {
        /// GSSAPI: the service's name in its Kerberos principal (`SERVICE_NAME@host`). Default `defaultServiceName`.
        public static let serviceName = "SERVICE_NAME"
        /// GSSAPI: the realm of the service principal, when it isn't the one Kerberos finds for the host (the user and
        /// the server in different realms).
        public static let serviceRealm = "SERVICE_REALM"
        /// GSSAPI: how the server's host name becomes the service principal's: `none` (the default) uses it as it is,
        /// `forward` follows DNS to the canonical name, `forwardAndReverse` then looks the address up again. `false` and
        /// `true` are the older spellings of `none` and `forwardAndReverse`.
        public static let canonicalizeHostName = "CANONICALIZE_HOST_NAME"
        /// GSSAPI: a host name for the service principal instead of the server's.
        public static let serviceHost = "SERVICE_HOST"
        /// MONGODB-OIDC: the hosts PuggleDB may sign in to with an identity provider, separated by commas; `*.example.com`
        /// matches every subdomain of example.com. Default `defaultAllowedHosts`. It can't be set in a connection string
        /// (authentication spec), only in the connection's settings.
        public static let allowedHosts = "ALLOWED_HOSTS"
        /// MONGODB-OIDC: a built-in token source for apps running on a cloud's own machines (`test`, `azure`, `gcp` or
        /// `k8s`). PuggleDB signs people in through the browser, so a connection with it set doesn't sign in.
        public static let environment = "ENVIRONMENT"
        /// MONGODB-OIDC: the token's audience, which the `azure` and `gcp` environments need.
        public static let tokenResource = "TOKEN_RESOURCE"
        /// MONGODB-AWS: the session token of temporary credentials. It's a secret, so it lives in the keychain
        /// (`SecretKind.awsSessionToken`) and is refused in connection strings.
        public static let awsSessionToken = "AWS_SESSION_TOKEN"
    }

    /// The Kerberos service name when `SERVICE_NAME` isn't set.
    public static let defaultServiceName = "mongodb"

    /// The hosts MONGODB-OIDC signs in to when `ALLOWED_HOSTS` isn't set, as the authentication spec defines them.
    public static let defaultAllowedHosts = [
        "*.mongodb.net", "*.mongodb-qa.net", "*.mongodb-dev.net", "*.mongodbgov.net", "localhost", "127.0.0.1", "::1", "*.mongo.com",
    ]

    /// The values `CANONICALIZE_HOST_NAME` takes, in the spelling PuggleDB keeps.
    public static let hostNameCanonicalizations = ["none", "forward", "forwardAndReverse"]

    /// The values `ENVIRONMENT` takes.
    public static let oidcEnvironments = ["test", "azure", "gcp", "k8s"]

    /// The properties a mechanism takes, in the order a connection string writes them. MONGODB-AWS takes only its
    /// session token, which is a secret and never a property.
    public static func propertyNames(of mechanism: Mechanism) -> [String] {
        switch mechanism {
        case .gssapi: [Property.serviceName, Property.serviceRealm, Property.canonicalizeHostName, Property.serviceHost]
        case .oidc: [Property.environment, Property.tokenResource, Property.allowedHosts]
        case .none, .automatic, .scramSHA1, .scramSHA256, .x509, .plain, .aws: []
        }
    }

    /// The canonical spelling of a property name typed in any case, or nil for a name no mechanism takes.
    static func canonicalPropertyName(_ name: String) -> String? {
        let known = [
            Property.serviceName, Property.serviceRealm, Property.canonicalizeHostName, Property.serviceHost, Property.allowedHosts,
            Property.environment, Property.tokenResource, Property.awsSessionToken,
        ]
        let upper = name.uppercased()
        return known.first { $0 == upper }
    }

    /// The mechanism's own properties, without the ones a connection string can't hold (`ALLOWED_HOSTS`), in the order
    /// it writes them. A value with a comma can't be written either (the spec has `TOKEN_RESOURCE` with a comma set
    /// only outside the string), so it's left out.
    var connectionStringProperties: [(name: String, value: String)] {
        Self.propertyNames(of: mechanism).compactMap { name in
            guard name != Property.allowedHosts, let value = properties[name], !value.isEmpty, !value.contains(",") else { return nil }
            return (name, value)
        }
    }

    /// Properties that stay with a profile when a connection string replaces its authentication, because a string can't
    /// hold them.
    var propertiesOutsideConnectionStrings: [String: String] {
        properties.filter { $0.key == Property.allowedHosts }
    }

    /// What's wrong with the mechanism's properties, checked when signing in: a value that isn't one the property takes.
    /// Properties of other mechanisms, kept from before the mechanism changed, are ignored.
    var propertyProblem: MechanismPropertyProblem? {
        for name in Self.propertyNames(of: mechanism) {
            guard let value = properties[name] else { continue }
            if let problem = Self.problem(name: name, value: value) { return problem }
        }
        return nil
    }

    /// The problem with one property's value, or nil when it's one the property takes.
    static func problem(name: String, value: String) -> MechanismPropertyProblem? {
        switch name {
        case Property.canonicalizeHostName:
            return HostNameCanonicalization(propertyValue: value) == nil
                ? .invalidValue(name: name, value: value, expected: "none, forward or forwardAndReverse") : nil
        case Property.environment:
            return oidcEnvironments.contains(value.lowercased()) ? nil : .invalidValue(name: name, value: value, expected: "test, azure, gcp or k8s")
        case Property.serviceName, Property.serviceRealm, Property.serviceHost, Property.tokenResource:
            return value.isEmpty ? .missingValue(name: name) : nil
        default:
            return nil
        }
    }
}

/// Why a mechanism property can't be used. Messages quote a value only for properties whose values are names from a
/// fixed list, never for anything that could be a secret.
enum MechanismPropertyProblem: Error, Hashable, Sendable {
    case invalidValue(name: String, value: String, expected: String)
    case missingValue(name: String)

    var message: String {
        switch self {
        case let .invalidValue(name, value, expected): "“\(value)” isn’t a valid \(name). Use \(expected)."
        case .missingValue(let name): "\(name) needs a value."
        }
    }
}

/// How the server's host name becomes the Kerberos service principal's (`CANONICALIZE_HOST_NAME`).
enum HostNameCanonicalization: String, Hashable, Sendable {
    /// The host name as the connection names it.
    case none
    /// The canonical name DNS gives for the host, following CNAMEs.
    case forward
    /// The name a reverse lookup of the host's first address gives.
    case forwardAndReverse

    /// Reads a property value in any case; `false` and `true` are the older spellings of `none` and `forwardAndReverse`.
    init?(propertyValue: String) {
        switch propertyValue.lowercased() {
        case "none", "false": self = .none
        case "forward": self = .forward
        case "forwardandreverse", "true": self = .forwardAndReverse
        default: return nil
        }
    }
}
