#if DEBUG
import Foundation
import PuggleDBKit

/// The Amazon Redshift live self-test's launch options (`-DBSelfTestRedshift YES`, SelfTest+RedshiftLive.swift), for a
/// local Redshift stand-in:
/// - `-DBRedshiftStandIn <base64 JSON>`: the stand-in's whole setup at once, the line it prints when it starts
///   (`redshiftStandIn`; rs-run.sh exports it as `PUGGLEDB_LIVE_REDSHIFT_STANDIN`). Its cluster's and workgroup's
///   endpoints go to its ports on this Mac (`NetworkHostOverrides`) and AWS's requests to its fake AWS endpoint
///   (`AWSServiceEndpoints.override`); every Redshift connection trusts its CA while its names are mapped
///   (`RedshiftWindowConnector`); the self-test signs in as its user puggle, and finds its test keys
///   (`redshiftTestKeys`) and its identity providers' addresses and the names they need (`redshiftStandInAWS`) here.
/// - `-DBRedshiftURL`: on its own, for runs that need only the database, a `redshift://user:password@endpoint:port/database`
///   URL as the stand-in's run gives it, with `-DBHostMap` sending the endpoint's name to the stand-in's port. Beside
///   `-DBRedshiftStandIn`, it picks the endpoint, the user and the database.
/// - `-DBRedshiftPassword`: the password to sign in with instead of the URL's or the line's.
/// - `-DBRedshiftCA <base64 PEM>`: the CA that issued the stand-in's certificate, when the line doesn't carry it.
extension DebugLaunchOptions {
    // MARK: The stand-in's line

    /// What the Redshift stand-in printed when it started (its summary, one JSON line whose type the app doesn't link):
    /// the endpoints it plays and the local addresses it plays them at, its users and database, its fake AWS endpoint,
    /// identity providers and test keys, and the CA that issued its certificate. What an older stand-in doesn't print
    /// decodes empty.
    nonisolated struct RedshiftStandInLine: Decodable {
        /// One of the endpoints it plays: the name, the port it's played on at 127.0.0.1, the cluster's identifier or the
        /// workgroup's name, "provisioned" or "serverless" (`RedshiftDeployment`'s), and its status in AWS's spelling
        /// ("available" or "paused" for a cluster, "AVAILABLE" for a workgroup).
        struct Endpoint: Decodable {
            var host: String
            var port: Int
            var target: String
            var deployment: String
            var status: String

            /// Whether it takes connections now.
            var isAvailable: Bool { status.lowercased() == "available" }

            private enum CodingKeys: String, CodingKey {
                case host, port, target, deployment, status
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                host = try container.decode(String.self, forKey: .host)
                port = try container.decode(Int.self, forKey: .port)
                target = try container.decodeIfPresent(String.self, forKey: .target) ?? ""
                deployment = try container.decodeIfPresent(String.self, forKey: .deployment) ?? RedshiftDeployment.provisioned.rawValue
                status = try container.decodeIfPresent(String.self, forKey: .status) ?? "available"
            }
        }

        /// A database user it made: its password (empty when it's disabled), how Redshift keeps it ("md5", "sha256" or
        /// "disabled"), and whether it's a superuser.
        struct User: Decodable {
            var name: String
            var password: String
            var passwordForm: String
            var isSuperuser: Bool

            private enum CodingKeys: String, CodingKey {
                case name, password, passwordForm, isSuperuser
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                name = try container.decode(String.self, forKey: .name)
                password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
                passwordForm = try container.decodeIfPresent(String.self, forKey: .passwordForm) ?? ""
                isSuperuser = try container.decodeIfPresent(Bool.self, forKey: .isSuperuser) ?? false
            }
        }

        /// An identity provider Redshift trusts: its name, its type ("azure"…) and the namespace its users and roles
        /// are named in ("aad").
        struct IdentityProvider: Decodable {
            var name: String
            var type: String
            var namespace: String

            private enum CodingKeys: String, CodingKey {
                case name, type, namespace
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                func text(_ key: CodingKeys) -> String { (try? container.decodeIfPresent(String.self, forKey: key)) ?? "" }
                name = text(.name)
                type = text(.type)
                namespace = text(.namespace)
            }
        }

        /// What clients need of the fake AWS endpoint and the identity providers (the stand-in's
        /// `RedshiftStandInAWSEndpoints`), each empty when the line doesn't say.
        struct AWS: Decodable {
            var awsURL = ""
            var identityProviderURL = ""
            /// The SAML identity provider's sign-in page for the AWS app, the IAM role its response offers, and IAM's
            /// SAML provider.
            var samlLoginURL = ""
            var samlRoleARN = ""
            var samlProviderARN = ""
            /// The OpenID Connect provider's issuer and public client, and the IAM role its ID tokens take on.
            var oidcIssuer = ""
            var oidcClientID = ""
            var oidcRoleARN = ""
            /// The Microsoft Entra ID tenant: its authority, tenant ID, client ID and Redshift scope.
            var entraAuthority = ""
            var entraTenantID = ""
            var entraClientID = ""
            var entraScope = ""
            /// IAM Identity Center: the instance's issuer URL, its Region, and the account and permission set its
            /// sign-ins get role credentials for.
            var identityCenterIssuerURL = ""
            var identityCenterRegion = ""
            var identityCenterAccountID = ""
            var identityCenterRoleName = ""
            /// The account's Region and the test keys.
            var region = ""
            var accessKeyID = ""
            var secretAccessKey = ""
            /// AWS Secrets Manager's secrets for puggle on the first cluster and on the first workgroup.
            var secretName = ""
            var serverlessSecretName = ""
            /// The stand-in's own Amazon S3 location for tests ("s3://puggledb-test-data/puggledb/"), and the IAM role
            /// that reads and writes it, IAM_ROLE default on its clusters and workgroups.
            var s3Location = ""
            var copyRoleARN = ""

            private enum CodingKeys: String, CodingKey {
                case awsURL, identityProviderURL, samlLoginURL, samlRoleARN, samlProviderARN, oidcIssuer, oidcClientID, oidcRoleARN
                case entraAuthority, entraTenantID, entraClientID, entraScope, identityCenterIssuerURL, identityCenterRegion
                case identityCenterAccountID, identityCenterRoleName, region, accessKeyID, secretAccessKey, secretName, serverlessSecretName
                case s3Location, copyRoleARN
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                func text(_ key: CodingKeys) -> String { (try? container.decodeIfPresent(String.self, forKey: key)) ?? "" }
                awsURL = text(.awsURL)
                identityProviderURL = text(.identityProviderURL)
                samlLoginURL = text(.samlLoginURL)
                samlRoleARN = text(.samlRoleARN)
                samlProviderARN = text(.samlProviderARN)
                oidcIssuer = text(.oidcIssuer)
                oidcClientID = text(.oidcClientID)
                oidcRoleARN = text(.oidcRoleARN)
                entraAuthority = text(.entraAuthority)
                entraTenantID = text(.entraTenantID)
                entraClientID = text(.entraClientID)
                entraScope = text(.entraScope)
                identityCenterIssuerURL = text(.identityCenterIssuerURL)
                identityCenterRegion = text(.identityCenterRegion)
                identityCenterAccountID = text(.identityCenterAccountID)
                identityCenterRoleName = text(.identityCenterRoleName)
                region = text(.region)
                accessKeyID = text(.accessKeyID)
                secretAccessKey = text(.secretAccessKey)
                secretName = text(.secretName)
                serverlessSecretName = text(.serverlessSecretName)
                s3Location = text(.s3Location)
                copyRoleARN = text(.copyRoleARN)
            }
        }

        var endpoints: [Endpoint]
        /// Its endpoint names, each to the local address it's played at, for `NetworkHostOverrides`: the line's
        /// `hostMap` ("127.0.0.1:54001"), which leaves out a paused cluster nothing may reach, else every endpoint's.
        var hostMap: [String: (host: String, port: Int)]
        var users: [User]
        var identityProviders: [IdentityProvider]
        /// The database, Region and AWS account its endpoints are in, and its build.
        var database: String
        var region: String
        var account: String
        var build: String
        var accessKeyID: String
        var secretAccessKey: String
        var awsURL: URL?
        var identityProviderURL: URL?
        /// The run's CA, as PEM text: empty only for a stand-in without TLS.
        var caPEM: String
        var aws: AWS?

        private enum CodingKeys: String, CodingKey {
            case endpoints, hostMap, users, identityProviders, database, region, account, build, accessKeyID, secretAccessKey, awsURL
            case identityProviderURL, caPEM, aws
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func text(_ key: CodingKeys) -> String { (try? container.decodeIfPresent(String.self, forKey: key)) ?? "" }
            endpoints = try container.decodeIfPresent([Endpoint].self, forKey: .endpoints) ?? []
            if let given = try container.decodeIfPresent([String: String].self, forKey: .hostMap) {
                hostMap = given.compactMapValues(Self.address)
            } else {
                hostMap = Dictionary(endpoints.map { ($0.host, (host: "127.0.0.1", port: $0.port)) }, uniquingKeysWith: { first, _ in first })
            }
            users = try container.decodeIfPresent([User].self, forKey: .users) ?? []
            identityProviders = try container.decodeIfPresent([IdentityProvider].self, forKey: .identityProviders) ?? []
            database = text(.database)
            region = text(.region)
            account = text(.account)
            build = text(.build)
            aws = try container.decodeIfPresent(AWS.self, forKey: .aws)
            accessKeyID = text(.accessKeyID).isEmpty ? aws?.accessKeyID ?? "" : text(.accessKeyID)
            secretAccessKey = text(.secretAccessKey).isEmpty ? aws?.secretAccessKey ?? "" : text(.secretAccessKey)
            awsURL = URL(string: text(.awsURL).isEmpty ? aws?.awsURL ?? "" : text(.awsURL))
            identityProviderURL = URL(string: text(.identityProviderURL).isEmpty ? aws?.identityProviderURL ?? "" : text(.identityProviderURL))
            caPEM = text(.caPEM)
        }

        /// "127.0.0.1:54001" as its host and port; nil when it isn't one.
        static func address(_ text: String) -> (host: String, port: Int)? {
            guard let colon = text.lastIndex(of: ":"), let port = Int(text[text.index(after: colon)...]) else { return nil }
            let host = String(text[..<colon])
            return host.isEmpty ? nil : (host, port)
        }

        /// The endpoint the self-test signs in to for a deployment: the first available cluster's, or the first available
        /// workgroup's (else the first workgroup's).
        func endpoint(for deployment: RedshiftDeployment) -> Endpoint? {
            let kind = endpoints.filter { $0.deployment == deployment.rawValue }
            return kind.first(where: \.isAvailable) ?? (deployment == .serverless ? kind.first : nil)
        }

        /// The user the self-test signs in as: puggle, else the first.
        var user: User? { users.first { $0.name == "puggle" } ?? users.first }
    }

    /// `-DBRedshiftStandIn`: the stand-in's line, base64-encoded.
    static var redshiftStandIn: RedshiftStandInLine? {
        redshiftStandInLine(rawArgument("DBRedshiftStandIn"))
    }

    /// A stand-in's line from its base64, as `-DBRedshiftStandIn` gives it; nil when it isn't one.
    static func redshiftStandInLine(_ base64: String?) -> RedshiftStandInLine? {
        decodedPEM(base64).flatMap { try? JSONDecoder().decode(RedshiftStandInLine.self, from: Data($0.utf8)) }
    }

    /// Sends the stand-in's endpoint names to its local ports (beside the names `-DBHostMap` or the Aurora stand-in
    /// maps) and AWS's requests to its fake AWS endpoint, when `-DBRedshiftStandIn` gives them (debug builds only:
    /// release builds never set these).
    static func applyRedshiftStandIn() {
        guard let line = redshiftStandIn else { return }
        let map = (auroraHostMap ?? [:]).merging(line.hostMap) { _, redshift in redshift }
        if !map.isEmpty { NetworkHostOverrides.set(map) }
        if let url = line.awsURL { AWSServiceEndpoints.override = url }
    }

    /// The stand-in's test keys, for AWS's requests to its fake endpoint.
    static var redshiftTestKeys: (accessKeyID: String, secretAccessKey: String)? {
        guard let line = redshiftStandIn, !line.accessKeyID.isEmpty else { return nil }
        return (line.accessKeyID, line.secretAccessKey)
    }

    /// What clients need of the stand-in's fake AWS endpoint and identity providers: its SAML, OpenID Connect, Microsoft
    /// Entra ID and IAM Identity Center names, its Region and its secrets.
    static var redshiftStandInAWS: RedshiftStandInLine.AWS? {
        redshiftStandIn?.aws
    }

    /// The CA that issued the stand-in's certificate: `-DBRedshiftStandIn`'s, else `-DBRedshiftCA` (base64 of its PEM).
    static var redshiftTestCA: CACertificate? {
        redshiftTestCA(in: redshiftStandIn)
    }

    /// The CA a stand-in's line carries, else `-DBRedshiftCA`'s.
    static func redshiftTestCA(in line: RedshiftStandInLine?) -> CACertificate? {
        let pem = line.map(\.caPEM).flatMap { $0.isEmpty ? nil : $0 } ?? decodedPEM(rawArgument("DBRedshiftCA"))
        return pem.map { CACertificate(fileName: "Redshift Stand-In CA.pem", pem: $0) }
    }

    // MARK: The connection

    /// The stand-in's URL, as given.
    static var redshiftStandInURL: URLComponents? {
        rawArgument("DBRedshiftURL").flatMap { $0.isEmpty ? nil : URLComponents(string: $0) }
    }

    /// The password the live self-test signs in with.
    static var redshiftStandInPassword: String {
        rawArgument("DBRedshiftPassword") ?? redshiftStandInURL?.password ?? redshiftStandIn?.user?.password ?? ""
    }

    /// A connection to the stand-in, reaching `database` (the URL's or the line's unless given), signing in with a
    /// password as the URL's user (else the line's puggle) and trusting the stand-in's CA: to `-DBRedshiftURL`'s endpoint,
    /// else the line's first available cluster, or with `.serverless` its first workgroup.
    static func redshiftStandInConnection(_ name: String, database: String? = nil, deployment: RedshiftDeployment = .provisioned) -> SavedConnection? {
        redshiftStandInConnection(name, database: database, deployment: deployment, url: redshiftStandInURL, line: redshiftStandIn)
    }

    /// The connection `redshiftStandInConnection(_:database:deployment:)` makes, from a URL and a line given here.
    static func redshiftStandInConnection(_ name: String, database: String?, deployment: RedshiftDeployment, url: URLComponents?,
                                          line: RedshiftStandInLine?) -> SavedConnection? {
        var host = ""
        var port = RedshiftProfile.defaultPort
        var user = ""
        var path = ""
        if deployment == .provisioned, let url, let given = url.host, !given.isEmpty {
            host = given
            port = url.port ?? RedshiftProfile.defaultPort
            user = url.user ?? ""
            path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else if let line, let endpoint = line.endpoint(for: deployment) {
            // The endpoint's name, at Redshift's port: the host map sends it to the stand-in's.
            host = endpoint.host
            user = line.user?.name ?? ""
            path = line.database
        } else {
            return nil
        }
        let endpoint = RedshiftEndpoint(host: host)
        return SavedConnection(redshift: RedshiftProfile(name: name, color: .blue, deployment: endpoint?.deployment ?? deployment, host: host,
                                                         port: port, database: database ?? (path.isEmpty ? RedshiftProfile.defaultDatabase : path),
                                                         user: user, authentication: .password, tls: TLSSettings(caCertificate: redshiftTestCA(in: line))))
    }
}
#endif
