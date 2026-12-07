import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift profiles")
struct RedshiftProfileTests {
    @Test("Endpoint names give the cluster or workgroup, the account and the region, in China too; any other host isn't one: catches a custom domain read as a cluster")
    func endpoints() throws {
        let cluster = try #require(RedshiftEndpoint(host: " ExampleCluster.abc123xyz789.us-west-2.redshift.amazonaws.com. "))
        #expect(cluster.deployment == .provisioned && cluster.clusterIdentifier == "examplecluster" && cluster.workgroupName == nil)
        #expect(cluster.region == "us-west-2" && cluster.accountID == nil && !cluster.isChina)
        #expect(cluster.host == "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com")

        let workgroup = try #require(RedshiftEndpoint(host: "default-workgroup.123456789012.eu-central-1.redshift-serverless.amazonaws.com"))
        #expect(workgroup.deployment == .serverless && workgroup.workgroupName == "default-workgroup" && workgroup.clusterIdentifier == nil)
        #expect(workgroup.accountID == "123456789012" && workgroup.region == "eu-central-1")

        let china = try #require(RedshiftEndpoint(host: "sales.c1a2b3.cn-northwest-1.redshift.amazonaws.com.cn"))
        #expect(china.isChina && china.region == "cn-northwest-1" && china.clusterIdentifier == "sales")
        #expect(RedshiftEndpoint(host: "analytics.abc.us-gov-west-1.redshift.amazonaws.com")?.region == "us-gov-west-1")

        for other in ["", "127.0.0.1", "localhost", "warehouse.example.com", "examplecluster.abc.us-west-2.rds.amazonaws.com",
                      "examplecluster.abc.nowhere.redshift.amazonaws.com", "a.b.us-west-2.redshift.amazonaws.com.evil.example",
                      "-bad.abc.us-west-2.redshift.amazonaws.com", "x..us-west-2.redshift.amazonaws.com"] {
            #expect(RedshiftEndpoint(host: other) == nil, "\(other)")
        }
    }

    @Test("A profile reads its cluster, workgroup, region and account from the host where its own fields are empty, and names itself from them: catches the host's values winning over the person's")
    func reading() {
        var profile = RedshiftProfile(host: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com", user: "awsuser")
        #expect(profile.effectiveClusterIdentifier == "examplecluster" && profile.effectiveRegion == "us-west-2")
        #expect(profile.effectiveDatabase == "dev" && profile.port == 5439 && profile.sslMode == .verifyFull)
        #expect(profile.serverDescription == "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com")
        #expect(profile.suggestedName == "examplecluster")

        profile.clusterIdentifier = "renamed"
        profile.region = "us-east-1"
        profile.database = "sales"
        #expect(profile.effectiveClusterIdentifier == "renamed" && profile.effectiveRegion == "us-east-1")
        #expect(profile.suggestedName == "renamed/sales")

        let serverless = RedshiftProfile(deployment: .serverless, host: "wg.123456789012.us-east-1.redshift-serverless.amazonaws.com", port: 5440)
        #expect(serverless.effectiveWorkgroupName == "wg" && serverless.effectiveAccountID == "123456789012")
        #expect(serverless.serverDescription == "wg.123456789012.us-east-1.redshift-serverless.amazonaws.com:5440")
        #expect(serverless.suggestedName == "wg")

        let local = RedshiftProfile(host: "::1", port: 15439)
        #expect(local.serverDescription == "[::1]:15439" && local.effectiveRegion.isEmpty && local.suggestedName == "[::1]:15439")
        #expect(RedshiftProfile().suggestedName == "Amazon Redshift" && RedshiftProfile().serverDescription.isEmpty)
    }

    @Test("The connection list shows the endpoint, or for a connection found through AWS its cluster or workgroup in its region when that's known, and nothing when nothing names it: catches a host-less connection listed blank")
    func listedServer() {
        let endpoint = RedshiftProfile(host: "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com", port: 5440, clusterIdentifier: "other")
        #expect(endpoint.listedServer == "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com:5440")
        let cluster = RedshiftProfile(clusterIdentifier: "examplecluster", region: "us-west-2", authentication: .iam(RedshiftIAMSettings()))
        #expect(cluster.listedServer == "examplecluster in us-west-2" && cluster.serverDescription.isEmpty)
        #expect(SavedConnection(redshift: cluster).serverDescription == "examplecluster in us-west-2")
        let workgroup = RedshiftProfile(deployment: .serverless, clusterIdentifier: "ignored", workgroupName: "analytics")
        #expect(workgroup.listedServer == "analytics")
        #expect(RedshiftProfile(region: "us-east-1").listedServer.isEmpty && RedshiftProfile().listedServer.isEmpty)
        #expect(SavedConnection(redshift: RedshiftProfile()).serverDescription.isEmpty)
    }

    @Test("Profiles round-trip through the library's coding, every sign-in included, and an old entry missing fields decodes with defaults: catches a sign-in's settings lost on save")
    func coding() throws {
        let methods: [RedshiftAuthentication] = [
            .password,
            .secretsManager(RedshiftSecretsManagerSettings(secretID: "arn:aws:secretsmanager:us-west-2:123456789012:secret:prod-AbCdEf")),
            .iam(RedshiftIAMSettings(databaseUser: "analyst", autoCreate: true, databaseGroups: ["readers", "loaders"], durationSeconds: 1800)),
            .iam(RedshiftIAMSettings(usesIAMIdentity: true)),
            .browserSSO(RedshiftSSOSettings()),
            .identityProviderToken(RedshiftTokenSettings()),
        ]
        for authentication in methods {
            let profile = RedshiftProfile(name: "Prod", color: .red, deployment: .serverless, host: "wg.123456789012.us-east-1.redshift-serverless.amazonaws.com",
                                          port: 5440, database: "sales", user: "awsuser", workgroupName: "wg", region: "us-east-1",
                                          accountID: "123456789012", authentication: authentication, sslMode: .require, transport: .ssh,
                                          ssh: SSHSettings(host: "bastion"), proxy: ProxySettings(kind: .httpConnect, host: "proxy", port: 3128),
                                          applicationName: "Reports", queryGroup: "etl", statementTimeoutSeconds: 600, usesKeepalives: false,
                                          keepaliveIdleSeconds: 120, loginTimeoutSeconds: 45, isReadOnly: true,
                                          aws: RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAEXAMPLE")),
                                          extraParameters: ["compression": "off"])
            let saved = SavedConnection(redshift: profile)
            #expect(saved.kind == .redshift && saved.redshift == profile && saved.isReadOnly && saved.serverDescription == profile.serverDescription)
            let data = try JSONEncoder().encode(profile)
            #expect(try JSONDecoder().decode(RedshiftProfile.self, from: data) == profile)
        }

        let id = UUID()
        let old = try JSONDecoder().decode(RedshiftProfile.self, from: Data(#"{"id": "\#(id.uuidString)", "host": "examplecluster.abc.us-west-2.redshift.amazonaws.com"}"#.utf8))
        #expect(old.port == 5439 && old.database == "dev" && old.authentication == .password && old.sslMode == .verifyFull)
        #expect(old.deployment == .provisioned && old.usesKeepalives && old.loginTimeoutSeconds == RedshiftProfile.defaultLoginTimeoutSeconds)
        #expect(old.aws == nil && old.transport == .direct && old.extraParameters.isEmpty)

        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(RedshiftAuthentication.self, from: Data(#"{"kind": "someFutureSignIn"}"#.utf8))
        }
    }

    @Test("Saved Redshift connections keep their place in the library file under their own kind: catches a Redshift connection read back as another kind or lost")
    func libraryFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Connections.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConnectionLibraryStore(fileURL: url)
        var profile = RedshiftProfile(name: "Warehouse", host: "examplecluster.abc.us-west-2.redshift.amazonaws.com", user: "awsuser",
                                      authentication: .iam(RedshiftIAMSettings(databaseUser: "analyst")))
        profile.lastConnectedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var saved = SavedConnection(redshift: profile)
        saved.tags = [ConnectionTag(key: "env", value: "production")]
        let library = ConnectionLibrary(connections: [saved])
        try store.save(library)
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(written.contains(#""kind" : "redshift""#) || written.contains(#""kind":"redshift""#))
        let loaded = ConnectionLibraryStore(fileURL: url).load()
        #expect(loaded.problem == nil && loaded.library == library)
    }

    @Test("Each sign-in says what it needs: the password, AWS settings, the person: catches the editor asking for a password it never sends")
    func signInNeeds() {
        #expect(RedshiftAuthentication.password.usesPassword && RedshiftAuthentication.password.secretKinds == [.password])
        let iam = RedshiftAuthentication.iam(RedshiftIAMSettings())
        #expect(!iam.usesPassword && iam.usesAWSSettings && !iam.needsPerson && iam.secretKinds.isEmpty)
        #expect(RedshiftAuthentication.secretsManager(RedshiftSecretsManagerSettings()).usesAWSSettings)
        #expect(RedshiftAuthentication.browserSSO(RedshiftSSOSettings()).needsPerson)
        #expect(RedshiftAuthentication.identityProviderToken(RedshiftTokenSettings()).needsPerson)
        #expect(RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIA")).secretKinds == [.awsSecretAccessKey, .awsSessionToken])
        #expect(RedshiftAWSSettings(credentials: .environment).secretKinds.isEmpty)
    }

    @Test("Duplicating keeps the settings under a new ID, named “… copy”, never connected")
    func duplicating() {
        let profile = RedshiftProfile(name: "Prod", host: "h", user: "u", lastConnectedAt: Date())
        let copy = profile.duplicate(id: RedshiftProfile.ID(UUID()))
        #expect(copy.id != profile.id && copy.name == "Prod copy" && copy.lastConnectedAt == nil && copy.host == "h" && copy.user == "u")
        let saved = SavedConnection(redshift: profile).duplicate(id: RedshiftProfile.ID(UUID()))
        #expect(saved.kind == .redshift && saved.name == "Prod copy")
    }
}
