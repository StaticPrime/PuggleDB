import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DynamoDB profiles")
struct DynamoDBProfileTests {
    @Test("Every setting survives saving, and a profile saved with only its ID opens with the defaults: an AWS Region, the regional endpoint, four tries: catches a field a later version added failing older files")
    func coding() throws {
        let profile = DynamoDBProfile(name: "Prod", color: .red, deployment: .dax, region: "us-west-2", usesFIPS: true, usesDualStack: true,
                                      accountIDEndpointMode: .preferred, accountID: "123456789012",
                                      dax: DynamoDBDAXSettings(clusterEndpoint: "daxs://my-cluster.abc123.dax-clusters.us-west-2.amazonaws.com"),
                                      aws: AWSConnectionSettings(keys: .profile(name: "prod"),
                                                                 assumeRole: AWSAssumeRoleSettings(roleARN: "arn:aws:iam::123456789012:role/Reader",
                                                                                                   externalID: "x-1", mfaSerial: "arn:aws:iam::123456789012:mfa/pug")),
                                      transport: .ssh, ssh: SSHSettings(host: "bastion", username: "ec2-user"), isReadOnly: true,
                                      requestTimeoutSeconds: 10, maxAttempts: 6, extraParameters: ["x": "y"])
        let saved = SavedConnection(dynamoDB: profile)
        #expect(saved.kind == .dynamoDB && saved.dynamoDB == profile && saved.isReadOnly && saved.displayName == "Prod")
        #expect(try JSONDecoder().decode(DynamoDBProfile.self, from: JSONEncoder().encode(profile)) == profile)

        let id = UUID()
        let old = try JSONDecoder().decode(DynamoDBProfile.self, from: Data(#"{"id": "\#(id.uuidString)"}"#.utf8))
        #expect(old.deployment == .aws && old.accountIDEndpointMode == .disabled && old.maxAttempts == 4 && old.requestTimeoutSeconds == 30)
        #expect(old.aws.keys == .accessKey(accessKeyID: "") && old.transport == .direct && !old.isReadOnly)
    }

    @Test("Names and lists: a region with its variants, DynamoDB local's address, a custom endpoint's host, a DAX cluster's name")
    func listedNames() {
        #expect(DynamoDBProfile(region: "us-east-1", usesFIPS: true).serverDescription == "us-east-1 (FIPS)")
        #expect(DynamoDBProfile(region: "us-east-1").suggestedName == "DynamoDB us-east-1")
        #expect(DynamoDBProfile().suggestedName == "Amazon DynamoDB")
        #expect(DynamoDBProfile(deployment: .local).serverDescription == "localhost:8000")
        #expect(DynamoDBProfile(deployment: .local).suggestedName == "DynamoDB local")
        #expect(DynamoDBProfile(deployment: .customEndpoint, endpointURL: "https://vpce-1.dynamodb.us-east-1.vpce.amazonaws.com").suggestedName
            == "vpce-1.dynamodb.us-east-1.vpce.amazonaws.com")
        #expect(SavedConnection(dynamoDB: DynamoDBProfile(deployment: .local)).displayName == "DynamoDB local")
        var copy = SavedConnection(dynamoDB: DynamoDBProfile(name: "Pets", lastConnectedAt: Date())).duplicate(id: ConnectionProfile.ID(UUID()))
        #expect(copy.name == "Pets copy" && copy.lastConnectedAt == nil)
        copy.color = .green
        #expect(copy.dynamoDB?.color == .green)
    }

    @Test("Saved DynamoDB connections keep their place in the library file under their own kind: catches a DynamoDB connection read back as another kind or lost")
    func libraryFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Connections.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConnectionLibraryStore(fileURL: url)
        var saved = SavedConnection(dynamoDB: DynamoDBProfile(name: "Pets", deployment: .local, aws: AWSConnectionSettings(keys: .localPlaceholder(accessKeyID: "pets"))))
        saved.tags = [ConnectionTag(key: "env", value: "dev")]
        let library = ConnectionLibrary(connections: [saved])
        try store.save(library)
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(written.contains(#""kind" : "dynamodb""#) || written.contains(#""kind":"dynamodb""#))
        #expect(written.contains(#""dynamodb""#))
        let loaded = ConnectionLibraryStore(fileURL: url).load()
        #expect(loaded.problem == nil && loaded.library == library)
    }

    @Test("Access keys, the environment and named profiles are saved exactly as Amazon Redshift saves them, so the two can share them: catches the shared key source writing a shape of its own")
    func keySourceCoding() throws {
        let pairs: [(AWSKeySource, RedshiftAWSCredentialSource)] = [
            (.accessKey(accessKeyID: "AKIAEXAMPLE"), .accessKey(accessKeyID: "AKIAEXAMPLE")),
            (.environment, .environment),
            (.profile(name: "prod"), .profile(name: "prod")),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (shared, redshift) in pairs {
            #expect(try encoder.encode(shared) == encoder.encode(redshift))
            #expect(try JSONDecoder().decode(AWSKeySource.self, from: encoder.encode(redshift)) == shared)
        }
        let others: [AWSKeySource] = [
            .identityCenter(AWSIdentityCenterSettings(startURL: "https://example.awsapps.com/start", region: "us-east-1", accountID: "123456789012",
                                                      roleName: "Reader")),
            .saml(AWSSAMLFederationSettings(loginURL: "https://idp.example.com/sso", preferredRole: "arn:aws:iam::123456789012:role/Reader")),
            .webIdentity(AWSWebIdentitySettings(issuerURL: "https://login.example.com", clientID: "pug", roleARN: "arn:aws:iam::123456789012:role/Web")),
            .localPlaceholder(accessKeyID: "pets"),
        ]
        for source in others {
            #expect(try JSONDecoder().decode(AWSKeySource.self, from: encoder.encode(source)) == source)
        }
        #expect(try JSONDecoder().decode(AWSKeySource.self, from: Data(#"{"kind":"somethingNew"}"#.utf8)) == .accessKey(accessKeyID: ""))
        #expect(AWSKeySource.accessKey(accessKeyID: "A").secretKinds == [.awsSecretAccessKey, .awsSessionToken])
        #expect(AWSKeySource.localPlaceholder(accessKeyID: "pets").secretKinds.isEmpty)
    }
}
