import Foundation
import Testing
@testable import PuggleDBKit

/// Redshift's Query Code programs in every language, written out so each language's own tools can check them: every
/// way of signing in on a cluster and a workgroup, every TLS mode, a tunnel and a proxy, and statements whose strings,
/// dollar quotes, comments and parameters each driver reads its own way. It runs only when `PUGGLEDB_QUERY_CODE_EXPORT`
/// names a folder, and writes each program to `<folder>/redshift/<language>/<case>.<extension>`. Beside the Python and
/// Java programs, whose drivers turn their placeholders into Redshift's, `<case>.sql` holds the statement the driver
/// should send, so the driver's own SQL reader can be checked against it.
@Suite("Redshift Query Code programs written out to check", .enabled(if: QueryCodeExport.folder != nil), .timeLimit(.minutes(1)))
struct RedshiftQueryCodeExportTests {
    @Test("Redshift's cases are written out in every language, each program ending in a line break")
    func export() throws {
        let folder = try #require(QueryCodeExport.folder).appending(path: "redshift")
        var count = 0
        for language in RedshiftQueryCode.Language.allCases {
            let directory = folder.appending(path: language.rawValue)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, sql, values, profile) in RedshiftQueryCodeCases.all {
                let parameters = values.map { RelationalParameter(value: $0) }
                let text = RedshiftQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: "", language: language)
                #expect(text.hasSuffix("\n"), "\(language.rawValue)/\(name)")
                try Data(text.utf8).write(to: directory.appending(path: name + "." + language.fileExtension))
                if let sent = Self.sentSQL(sql: sql, parameters: parameters, profile: profile, language: language) {
                    try Data(sent.utf8).write(to: directory.appending(path: name + ".sql"))
                }
                count += 1
            }
        }
        #expect(count == RedshiftQueryCodeCases.all.count * RedshiftQueryCode.Language.allCases.count)
    }

    /// The statement Python's or Java's driver should send for the program: the program's SQL with its placeholders
    /// numbered `$1`, `$2`… in the order they're written. Python's driver reads a statement only when it has parameters.
    static func sentSQL(sql: String, parameters: [RelationalParameter], profile: RedshiftProfile, language: RedshiftQueryCode.Language) -> String? {
        let input = RedshiftQueryCodeInput(sql: sql, parameters: parameters, profile: profile, database: "")
        let numbered: (Int, Int) -> String = { position, _ in "$\(position)" }
        switch language {
        case .python:
            guard !input.values.isEmpty else { return input.sql }
            return RedshiftQueryCodeSQL.rewritten(input.sql, style: .init(placeholder: numbered, plainStrings: true, plainQuotes: true)).sql
        case .java:
            return RedshiftQueryCodeSQL.rewritten(input.sql, style: .init(placeholder: numbered, plainStrings: true)).sql
        case .javascript, .csharp, .go, .ruby, .php, .rust:
            return nil
        }
    }
}

/// The connections and statements Redshift's programs are written for, here and in the unit tests.
enum RedshiftQueryCodeCases {
    static let clusterHost = "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"
    static let workgroupHost = "analytics.123456789012.us-east-1.redshift-serverless.amazonaws.com"

    static func profile(_ authentication: RedshiftAuthentication = .password, deployment: RedshiftDeployment = .provisioned, host: String = clusterHost,
                        user: String = "awsuser", sslMode: PostgresSSLMode = .verifyFull, aws: RedshiftAWSSettings? = nil) -> RedshiftProfile {
        RedshiftProfile(name: "Analytics", deployment: deployment, host: host, database: "dev", user: user, authentication: authentication, sslMode: sslMode,
                        aws: aws)
    }

    static let select = """
        SELECT o.id, o.total, 'it''s 100%' AS note
        FROM sales.orders o -- the "orders" table
        WHERE o.total > $1 AND o.status = $2
        """
    /// Backslash escapes and an E string, a dollar-quoted body and a nested comment holding marks drivers read as their
    /// own (`?`, `:name`, `%s`, `$1`), a `?`, a `:name` and a `%` outside them, `$2` used twice and `$1` not at all, a
    /// carriage return, U+2028 and a tab.
    static let tricky = "SELECT 'C:\\\\temp' AS path, 'it\\'s' AS escaped, E'tab\\there' AS e, $$it's ? :name %s $1 \\$$ AS body,\r\n"
        + "  \"my \"\"odd\"\" column\" /* outer /* ? :x */ still */ FROM \"my\"\"table\"\u{2028}WHERE a = $2 AND b LIKE '%?%' AND c = $2\t"
        + "AND d ?| ARRAY['x'] AND e::int = 1 AND f = :name AND g % 2 = 0"
    static let several = "UPDATE sales.orders SET seen = TRUE WHERE id = $1;\nSELECT COUNT(*) FROM sales.orders WHERE seen = $2;\n"

    static let all: [(name: String, sql: String, values: [String?], profile: RedshiftProfile)] = {
        var tunneled = profile()
        tunneled.transport = .ssh
        tunneled.ssh = SSHSettings(host: "bastion.example.com", username: "pug")
        tunneled.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com")
        var proxied = profile(sslMode: .require)
        proxied.proxy = ProxySettings(kind: .httpConnect, host: "proxy.example.com", port: 3128, username: "pug")
        var session = profile(sslMode: .verifyCA)
        session.queryGroup = "o'brien \\ reports"
        session.statementTimeoutSeconds = 90
        session.applicationName = "Nightly; report"
        session.tls.caCertificate = CACertificate(fileName: "my ca.pem", pem: "")
        session.database = "sales;db"
        var odd = profile(user: "o'brien \"x\"", sslMode: .verifyFull)
        odd.database = "my db"
        odd.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "")
        let iamUser = RedshiftAuthentication.iam(RedshiftIAMSettings(databaseUser: "report_user", autoCreate: true, databaseGroups: ["analysts", " ops "]))
        let iamIdentity = RedshiftAuthentication.iam(RedshiftIAMSettings(usesIAMIdentity: true))
        let saml = RedshiftSSOSettings(kind: .saml, loginURL: "https://idp.example.com/app/redshift/sso/saml", preferredRole: "arn:aws:iam::123456789012:role/Analyst",
                                       dbGroups: ["analysts"], autoCreate: true, listenPort: 7891, responseTimeoutSeconds: 60)
        let oidc = RedshiftSSOSettings(kind: .oidc, issuerURL: "https://login.example.com", clientID: "puggledb", roleARN: "arn:aws:iam::123456789012:role/Federated")
        let identityCenter = RedshiftSSOSettings(kind: .identityCenter, issuerURL: "https://identitycenter.amazonaws.com/ssoins-1234567890abcdef",
                                                 region: "us-east-1", identityNamespace: "AWSIDC", clientDisplayName: "PuggleDB")
        // Without a host, PuggleDB finds the endpoint in AWS from the cluster's identifier or the workgroup's name.
        var clusterByIdentifier = profile(iamUser, host: "")
        clusterByIdentifier.clusterIdentifier = "examplecluster"
        clusterByIdentifier.region = "us-west-2"
        var workgroupByName = profile(iamIdentity, deployment: .serverless, host: "")
        workgroupByName.workgroupName = "analytics"
        workgroupByName.region = "us-east-1"
        var secretByIdentifier = profile(.secretsManager(RedshiftSecretsManagerSettings(secretID: "prod/redshift")), host: "", user: "")
        secretByIdentifier.clusterIdentifier = "examplecluster"
        secretByIdentifier.region = "us-west-2"
        let entra = RedshiftTokenSettings(source: .browser, providerName: "entra", tenantID: "00000000-0000-0000-0000-000000000001",
                                          clientID: "00000000-0000-0000-0000-000000000002", scope: "api://redshift/session:role-any",
                                          authority: "https://login.microsoftonline.us")
        return [
            ("password", select, ["10", "open"], profile()),
            ("password-session", select, ["10", nil], session),
            ("password-no-user-allow", select, ["10", "open"], profile(user: "", sslMode: .allow)),
            ("password-prefer", "SELECT 1", [], profile(sslMode: .prefer)),
            ("secret-arn", select, ["10", "open"],
             profile(.secretsManager(RedshiftSecretsManagerSettings(secretID: "arn:aws:secretsmanager:eu-west-1:123456789012:secret:redshift-AbCdEf")),
                     user: "")),
            ("secret-profile", select, ["10", "open"], profile(.secretsManager(RedshiftSecretsManagerSettings(secretID: "prod/redshift")), sslMode: .require,
                                                               aws: RedshiftAWSSettings(credentials: .profile(name: "analytics")))),
            ("iam-cluster-user", select, ["10", "open"], profile(iamUser, sslMode: .disable, aws: RedshiftAWSSettings(credentials: .environment))),
            ("iam-cluster-identity", select, ["10", "open"], profile(iamIdentity, aws: RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAEXAMPLE")))),
            ("iam-custom-domain", select, ["10", "open"], profile(iamUser, host: "redshift.example.com")),
            ("iam-cluster-no-host", select, ["10", "open"], clusterByIdentifier),
            ("iam-serverless-no-host", select, ["10", "open"], workgroupByName),
            ("secret-no-host", select, ["10", "open"], secretByIdentifier),
            ("iam-serverless-identity", select, ["10", "open"], profile(iamIdentity, deployment: .serverless, host: workgroupHost)),
            ("iam-serverless-user", select, ["10", "open"], profile(iamUser, deployment: .serverless, host: workgroupHost,
                                                                     aws: RedshiftAWSSettings(credentials: .profile(name: "analytics")))),
            ("saml-cluster", select, ["10", "open"], profile(.browserSSO(saml))),
            ("saml-serverless", select, ["10", "open"], profile(.browserSSO(saml), deployment: .serverless, host: workgroupHost, user: "")),
            ("oidc", select, ["10", "open"], profile(.browserSSO(oidc), user: "")),
            ("identity-center", select, ["10", "open"], profile(.browserSSO(identityCenter), deployment: .serverless, host: workgroupHost, user: "")),
            ("entra-browser", select, ["10", "open"], profile(.identityProviderToken(entra), user: "")),
            ("pasted-jwt", select, ["10", "open"], profile(.identityProviderToken(RedshiftTokenSettings(source: .pasted, providerName: "entra")))),
            ("pasted-identity-center", select, ["10", "open"],
             profile(.identityProviderToken(RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterAccessToken, identityNamespace: "AWSIDC")),
                     user: "")),
            ("tricky", tricky, ["line\nbreak\u{200B}\"'\\ $x {$y} ${z} %s", "it's"], odd),
            ("several", several, ["7", "true"], profile()),
            ("missing-values", "UPDATE sales.orders SET note = $1 WHERE id = $2 AND seen = $3", ["shipped"], profile(host: "localhost", sslMode: .disable)),
            ("ipv6", "SELECT $1::int + 1", ["41"], profile(host: "::1", sslMode: .prefer)),
            ("ssh-and-proxy", select, ["10", nil], tunneled),
            ("http-proxy", select, ["10", "open"], proxied),
        ]
    }()
}
