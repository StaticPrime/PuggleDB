import Foundation

/// What `dynamodb-standin` prints as its one JSON line, and a live run exports in base64 as
/// `PUGGLEDB_LIVE_DYNAMODB_STANDIN`: where everything listens, the made-up accounts and their test keys, and what a
/// client needs of the identity providers once they run. A value that doesn't exist yet in this run is left out (the
/// DAX endpoint is empty until the DAX front runs).
public struct DynamoDBStandInSummary: Codable, Sendable, Hashable {
    /// The front's plain listener, "http://127.0.0.1:P", for `AWSServiceEndpoints.override`.
    public var awsURL: String
    /// The TLS listener ("127.0.0.1:P") and the CONNECT proxy ("127.0.0.1:P"), when they run.
    public var tlsAddress: String?
    public var proxyAddress: String?
    /// "user:password" the proxy asks for, when it asks.
    public var proxyCredentials: String?
    /// The control endpoint and the token its requests carry in `X-PuggleDB-Control`, when it runs.
    public var controlURL: String?
    public var controlToken: String?
    /// The run's CA certificate (PEM), when the stand-in has a TLS identity.
    public var caPEM: String?
    public var region: String
    public var account: String
    public var accessKeyID: String
    public var secretAccessKey: String
    /// The second account and its keys, when there is one.
    public var extraAccount: String?
    public var extraAccessKeyID: String?
    public var extraSecretAccessKey: String?
    public var replicaRegions: [String]
    /// DynamoDB local itself, and the key tests use with it directly.
    public var localURL: String
    public var localAccessKeyID: String
    public var localVersion: String
    /// The test identity providers and what a client needs of them: the SAML provider's sign-in page, role and IAM
    /// provider; the OpenID Connect provider's issuer, client and role; and IAM Identity Center's issuer URL, region,
    /// account and permission set.
    public var identityProviderURL: String?
    public var samlLoginURL: String?
    public var samlRoleARN: String?
    public var samlProviderARN: String?
    public var oidcIssuer: String?
    public var oidcClientID: String?
    public var oidcRoleARN: String?
    public var identityCenterIssuerURL: String?
    public var identityCenterRegion: String?
    public var identityCenterAccount: String?
    public var identityCenterRole: String?
    /// Where tests keep objects in the stand-in's Amazon S3: "s3://puggledb-test-data/puggledb/".
    public var s3Location: String?
    /// AWS STS's roles: one any caller may assume for up to 12 hours, one whose trust policy asks for `externalID`, one
    /// that asks for MFA from the device `mfaSerial` (whose base32 TOTP secret is `mfaSecret`), and the second
    /// account's, which the first account's callers may assume.
    public var roleARN: String?
    public var externalRoleARN: String?
    public var externalID: String?
    public var mfaRoleARN: String?
    public var mfaSerial: String?
    public var mfaSecret: String?
    public var crossAccountRoleARN: String?
    /// The DAX cluster's discovery endpoint: empty until the DAX front runs.
    public var daxEndpoint: String

    public init(configuration: DynamoDBStandInConfiguration, awsURL: String, localURL: String) {
        self.awsURL = awsURL
        region = configuration.region
        account = configuration.account.id
        accessKeyID = configuration.account.accessKeyID
        secretAccessKey = configuration.account.secretAccessKey
        extraAccount = configuration.extraAccount?.id
        extraAccessKeyID = configuration.extraAccount?.accessKeyID
        extraSecretAccessKey = configuration.extraAccount?.secretAccessKey
        replicaRegions = configuration.replicaRegions
        self.localURL = localURL
        localAccessKeyID = DynamoDBStandInConfiguration.localAccessKeyID
        localVersion = DynamoDBStandInConfiguration.localVersion
        daxEndpoint = ""
    }

    /// The summary as one line of JSON, keys sorted.
    public var jsonLine: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The `PUGGLEDB_LIVE_DYNAMODB_…` variables the stand-in writes to its environment file, which a live run exports
    /// for live tests. Values that don't exist in this run are left out; `PUGGLEDB_LIVE_DYNAMODB_DAX` is always there,
    /// empty until the DAX front runs.
    public var environment: [String: String] {
        var variables: [String: String] = [
            "PUGGLEDB_LIVE_DYNAMODB_AWS": awsURL,
            "PUGGLEDB_LIVE_DYNAMODB_REGION": region,
            "PUGGLEDB_LIVE_DYNAMODB_ACCOUNT": account,
            "PUGGLEDB_LIVE_DYNAMODB_ACCESS_KEY_ID": accessKeyID,
            "PUGGLEDB_LIVE_DYNAMODB_SECRET_ACCESS_KEY": secretAccessKey,
            "PUGGLEDB_LIVE_DYNAMODB_REPLICA_REGIONS": replicaRegions.joined(separator: ","),
            "PUGGLEDB_LIVE_DYNAMODB_DAX": daxEndpoint,
        ]
        let optional: [(String, String?)] = [
            ("PUGGLEDB_LIVE_DYNAMODB_EXTRA_ACCOUNT", extraAccount),
            ("PUGGLEDB_LIVE_DYNAMODB_EXTRA_ACCESS_KEY_ID", extraAccessKeyID),
            ("PUGGLEDB_LIVE_DYNAMODB_EXTRA_SECRET_ACCESS_KEY", extraSecretAccessKey),
            ("PUGGLEDB_LIVE_DYNAMODB_TLS", tlsAddress),
            ("PUGGLEDB_LIVE_DYNAMODB_PROXY", proxyAddress),
            ("PUGGLEDB_LIVE_DYNAMODB_PROXY_USER", proxyCredentials),
            ("PUGGLEDB_LIVE_DYNAMODB_CONTROL", controlURL),
            ("PUGGLEDB_LIVE_DYNAMODB_CONTROL_TOKEN", controlToken),
            ("PUGGLEDB_LIVE_DYNAMODB_IDP", identityProviderURL),
            ("PUGGLEDB_LIVE_DYNAMODB_SAML_LOGIN_URL", samlLoginURL),
            ("PUGGLEDB_LIVE_DYNAMODB_SAML_ROLE_ARN", samlRoleARN),
            ("PUGGLEDB_LIVE_DYNAMODB_SAML_PROVIDER_ARN", samlProviderARN),
            ("PUGGLEDB_LIVE_DYNAMODB_OIDC_ISSUER", oidcIssuer),
            ("PUGGLEDB_LIVE_DYNAMODB_OIDC_CLIENT_ID", oidcClientID),
            ("PUGGLEDB_LIVE_DYNAMODB_OIDC_ROLE_ARN", oidcRoleARN),
            ("PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ISSUER", identityCenterIssuerURL),
            ("PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_REGION", identityCenterRegion),
            ("PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ACCOUNT", identityCenterAccount),
            ("PUGGLEDB_LIVE_DYNAMODB_IDENTITY_CENTER_ROLE", identityCenterRole),
            ("PUGGLEDB_LIVE_DYNAMODB_S3_LOCATION", s3Location),
            ("PUGGLEDB_LIVE_DYNAMODB_ROLE_ARN", roleARN),
            ("PUGGLEDB_LIVE_DYNAMODB_EXTERNAL_ROLE_ARN", externalRoleARN),
            ("PUGGLEDB_LIVE_DYNAMODB_EXTERNAL_ID", externalID),
            ("PUGGLEDB_LIVE_DYNAMODB_MFA_ROLE_ARN", mfaRoleARN),
            ("PUGGLEDB_LIVE_DYNAMODB_MFA_SERIAL", mfaSerial),
            ("PUGGLEDB_LIVE_DYNAMODB_MFA_SECRET", mfaSecret),
            ("PUGGLEDB_LIVE_DYNAMODB_CROSS_ACCOUNT_ROLE_ARN", crossAccountRoleARN),
        ]
        for (name, value) in optional {
            if let value { variables[name] = value }
        }
        return variables
    }

    /// The environment file: one `NAME=value` line each, sorted by name.
    public var environmentFile: String {
        environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }.joined()
    }
}
