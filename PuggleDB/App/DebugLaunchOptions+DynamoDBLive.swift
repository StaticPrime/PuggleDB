#if DEBUG
import Foundation
import PuggleDBKit

/// The Amazon DynamoDB live self-test's launch options (`-DBSelfTestDynamoDB YES`, SelfTest+DynamoDBLive.swift), for the
/// local DynamoDB stand-in over DynamoDB local, started as the README's Tests section says:
/// - `-DBDynamoDBStandIn <base64 JSON>`: the stand-in's whole setup at once, the line it prints when it starts
///   (`dynamoDBStandIn`; a live run sets `PUGGLEDB_LIVE_DYNAMODB_STANDIN` to it). AWS's requests go to its front
///   (`AWSServiceEndpoints.override`), signed for AWS's own names; the self-test signs in with its test keys, takes on
///   its roles, signs in to its IAM Identity Center, reaches its TLS listener as a custom endpoint trusting its CA, and
///   connects to its DAX cluster, all as the line gives them. The checks that look at what reached the stand-in read
///   its events from its control endpoint, since the app's sandbox keeps it from the events file.
extension DebugLaunchOptions {
    // MARK: The stand-in's line

    /// What the DynamoDB stand-in printed when it started (its `DynamoDBStandInSummary`, one JSON line whose type the app
    /// doesn't link): where it listens, its accounts and test keys, its roles, its identity providers, its DAX cluster and
    /// its CA. What an older stand-in doesn't print decodes empty.
    nonisolated struct DynamoDBStandInLine: Decodable {
        /// The front's plain listener, "http://127.0.0.1:P".
        var awsURL: URL?
        /// The TLS listener ("127.0.0.1:P"), empty when it doesn't run.
        var tlsAddress: String
        /// The control endpoint and its token.
        var controlURL: String
        var controlToken: String
        /// The run's CA certificate (PEM), empty without TLS.
        var caPEM: String
        var region: String
        var account: String
        var accessKeyID: String
        var secretAccessKey: String
        var replicaRegions: [String]
        /// AWS STS's roles: one any caller may take on, one that asks for `externalID`, and one that asks for the MFA
        /// device `mfaSerial`, whose base32 TOTP secret is `mfaSecret`.
        var roleARN: String
        var externalRoleARN: String
        var externalID: String
        var mfaRoleARN: String
        var mfaSerial: String
        var mfaSecret: String
        /// IAM Identity Center: its issuer URL (the start URL), its Region, and the account and permission set the
        /// self-test signs in with.
        var identityCenterIssuerURL: String
        var identityCenterRegion: String
        var identityCenterAccount: String
        var identityCenterRole: String
        /// The DAX cluster's discovery endpoint ("dax://127.0.0.1:P"), empty when the DAX front doesn't run.
        var daxEndpoint: String

        private enum CodingKeys: String, CodingKey {
            case awsURL, tlsAddress, controlURL, controlToken, caPEM, region, account, accessKeyID, secretAccessKey
            case replicaRegions, roleARN, externalRoleARN, externalID, mfaRoleARN, mfaSerial, mfaSecret, identityCenterIssuerURL
            case identityCenterRegion, identityCenterAccount, identityCenterRole, daxEndpoint
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func text(_ key: CodingKeys) -> String { (try? container.decodeIfPresent(String.self, forKey: key)) ?? "" }
            awsURL = URL(string: text(.awsURL))
            tlsAddress = text(.tlsAddress)
            controlURL = text(.controlURL)
            controlToken = text(.controlToken)
            caPEM = text(.caPEM)
            region = text(.region).isEmpty ? "us-east-1" : text(.region)
            account = text(.account)
            accessKeyID = text(.accessKeyID)
            secretAccessKey = text(.secretAccessKey)
            replicaRegions = (try? container.decodeIfPresent([String].self, forKey: .replicaRegions)) ?? []
            roleARN = text(.roleARN)
            externalRoleARN = text(.externalRoleARN)
            externalID = text(.externalID)
            mfaRoleARN = text(.mfaRoleARN)
            mfaSerial = text(.mfaSerial)
            mfaSecret = text(.mfaSecret)
            identityCenterIssuerURL = text(.identityCenterIssuerURL)
            identityCenterRegion = text(.identityCenterRegion)
            identityCenterAccount = text(.identityCenterAccount)
            identityCenterRole = text(.identityCenterRole)
            daxEndpoint = text(.daxEndpoint)
        }

        /// The run's CA, for connections over TLS; nil without one.
        var ca: CACertificate? {
            caPEM.isEmpty ? nil : CACertificate(fileName: "DynamoDB Stand-In CA.pem", pem: caPEM)
        }
    }

    /// `-DBDynamoDBStandIn`: the stand-in's line, base64-encoded.
    static var dynamoDBStandIn: DynamoDBStandInLine? {
        decodedPEM(rawArgument("DBDynamoDBStandIn")).flatMap { try? JSONDecoder().decode(DynamoDBStandInLine.self, from: Data($0.utf8)) }
    }

    /// Sends AWS's requests to the stand-in's front, when `-DBDynamoDBStandIn` gives it (debug builds only: release builds
    /// never set this). The live self-test calls it before anything connects.
    static func applyDynamoDBStandIn() {
        if let url = dynamoDBStandIn?.awsURL { AWSServiceEndpoints.override = url }
    }

    // MARK: Connections

    /// A connection to the stand-in's account in its region, by AWS's name for DynamoDB there (which the front plays),
    /// signing with its test access key: the profile and the secret it's saved with.
    static func dynamoDBStandInConnection(_ name: String, line: DynamoDBStandInLine, color: ConnectionColor = .orange) -> (SavedConnection, ConnectionSecrets) {
        let profile = DynamoDBProfile(name: name, color: color, deployment: .aws, region: line.region,
                                      aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: line.accessKeyID)))
        return (SavedConnection(dynamoDB: profile), ConnectionSecrets(awsSecretAccessKey: line.secretAccessKey))
    }
}
#endif
