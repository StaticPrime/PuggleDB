import Foundation
import Testing
@testable import PuggleDBKit

/// Where a DynamoDB connection's keys come from when they never change (an access key, the environment's, DynamoDB
/// local's placeholder), what DynamoDB local refuses, the sentences for settings that can't work, and the FIPS and
/// dual-stack hosts a sign-in asks.
@Suite("DynamoDB sign-in sources")
struct DynamoDBSignInSourceTests {
    typealias Support = DynamoDBSignInTestSupport

    @Test("An access key, the environment's keys and DynamoDB local's placeholder are handed out as they are, with the connection's account")
    func staticKeys() async throws {
        var profile = Support.profile()
        profile.accountID = "123456789012"
        var secrets = Support.secrets()
        secrets.awsSessionToken = "token-1"
        let access = try await DynamoDBSignIn.credentialsProvider(in: Support.context(profile, secrets: secrets))
        #expect(try await access.credentials() == AWSCredentials(accessKeyID: Support.keys.accessKeyID, secretAccessKey: Support.keys.secretAccessKey,
                                                                  sessionToken: "token-1"))
        #expect(await access.accountID() == "123456789012")

        let environment = ["AWS_ACCESS_KEY_ID": "AKIAENVIRONMENT00001", "AWS_SECRET_ACCESS_KEY": "environment-secret"]
        let fromEnvironment = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.environment), environment: environment))
        #expect(try await fromEnvironment.credentials().accessKeyID == "AKIAENVIRONMENT00001")

        let local = try await DynamoDBSignIn.credentialsProvider(in: Support.context(Support.profile(.localPlaceholder(accessKeyID: "pugshop"),
                                                                                                     deployment: .local)))
        #expect(try await local.credentials().accessKeyID == "pugshop")
    }

    @Test("Missing keys get a sentence before anything is sent: catches an empty secret sent to AWS, or the secret's text in the sentence")
    func missingKeys() async throws {
        let noID = Support.context(Support.profile(.accessKey(accessKeyID: " ")))
        await #expect { try await DynamoDBSignIn.credentialsProvider(in: noID) } throws: {
            ($0 as? DatabaseError)?.localizedDescription.contains("Enter the AWS access key ID") == true
        }
        let noSecret = Support.context(Support.profile(), secrets: ConnectionSecrets())
        await #expect { try await DynamoDBSignIn.credentialsProvider(in: noSecret) } throws: {
            ($0 as? DatabaseError)?.localizedDescription.contains("Enter the secret access key for AKIA…") == true
        }
        let noEnvironment = Support.context(Support.profile(.environment))
        await #expect { try await DynamoDBSignIn.credentialsProvider(in: noEnvironment) } throws: {
            ($0 as? DatabaseError)?.localizedDescription.contains("found no AWS keys in its environment") == true
        }
    }

    @Test("DynamoDB local refuses a role, single sign-on and a profile that signs in, before asking anyone: catches a local connection sent to AWS STS")
    func localRefusesSignIn() async throws {
        let role = AWSAssumeRoleSettings(roleARN: Support.analystARN)
        let sources: [(AWSKeySource, AWSAssumeRoleSettings?)] = [
            (.accessKey(accessKeyID: Support.keys.accessKeyID), role),
            (.identityCenter(AWSIdentityCenterSettings(startURL: "https://corp.awsapps.com/start", region: "us-east-1")), nil),
            (.saml(AWSSAMLFederationSettings(loginURL: "https://idp.example.com/aws")), nil),
            (.webIdentity(AWSWebIdentitySettings(issuerURL: "https://idp.example.com", clientID: "c", roleARN: Support.analystARN)), nil),
        ]
        for (keys, role) in sources {
            let context = Support.context(Support.profile(keys, role: role, deployment: .local))
            await #expect { try await DynamoDBSignIn.credentialsProvider(in: context) } throws: {
                ($0 as? DatabaseError)?.localizedDescription == DynamoDBSignIn.localSignInRefused
            }
        }
        try await RedshiftAWSProfileTests.withFolder(config: "[profile sso]\nsso_start_url = https://corp.awsapps.com/start\nsso_region = us-east-1\n"
            + "sso_account_id = 123456789012\nsso_role_name = Analyst\n", credentials: RedshiftAWSProfileTests.baseKeys) { folder in
            let sso = Support.context(Support.profile(.profile(name: "sso"), deployment: .local), files: folder)
            await #expect { try await DynamoDBSignIn.credentialsProvider(in: sso) } throws: {
                ($0 as? DatabaseError)?.localizedDescription == DynamoDBSignIn.localSignInRefused
            }
            let plain = Support.context(Support.profile(.profile(name: "base"), deployment: .local), files: folder)
            let provider = try await DynamoDBSignIn.credentialsProvider(in: plain)
            #expect(try await provider.credentials().accessKeyID == "AKIAPUGGLEDBTEST0001")
        }
    }

    @Test("A role's ARN, external ID, session name and duration are checked as AWS STS checks them, with a sentence for each")
    func roleSettings() async throws {
        let cases: [(AWSAssumeRoleSettings, String)] = [
            (AWSAssumeRoleSettings(roleARN: "Analyst"), "Enter the ARN of the IAM role"),
            (AWSAssumeRoleSettings(roleARN: "arn:aws:iam::123456789012:user/alice"), "Enter the ARN of the IAM role"),
            (AWSAssumeRoleSettings(roleARN: Support.analystARN, externalID: "x"), "The external ID must be"),
            (AWSAssumeRoleSettings(roleARN: Support.analystARN, externalID: "has space"), "The external ID must be"),
            (AWSAssumeRoleSettings(roleARN: Support.analystARN, roleSessionName: "a:b"), "The role session name must be"),
            (AWSAssumeRoleSettings(roleARN: Support.analystARN, durationSeconds: 600), "A role session lasts from 15 minutes to 12 hours"),
            (AWSAssumeRoleSettings(roleARN: Support.analystARN, durationSeconds: 50_000), "A role session lasts from 15 minutes to 12 hours"),
        ]
        for (role, sentence) in cases {
            let context = Support.context(Support.profile(role: role))
            await #expect { try await DynamoDBSignIn.credentialsProvider(in: context) } throws: {
                ($0 as? DatabaseError)?.localizedDescription.hasPrefix(sentence) == true
            }
        }
        #expect(DynamoDBSignInFlow.isExternalID("ext=1,a.b@c:d/e-f_g+h") && !DynamoDBSignInFlow.isExternalID(String(repeating: "a", count: 1225)))
        #expect(DynamoDBSignInFlow.isSessionName("pug.gle@db-1") && !DynamoDBSignInFlow.isSessionName(String(repeating: "a", count: 65)))
        // A role ARN that's blank isn't a role: the access key is used as it is.
        let blank = Support.context(Support.profile(role: AWSAssumeRoleSettings(roleARN: "  ")))
        #expect(try await DynamoDBSignIn.credentialsProvider(in: blank).credentials().accessKeyID == Support.keys.accessKeyID)
    }

    @Test("Single sign-on's settings get a sentence when something's missing: catches a plain-HTTP start URL or an empty client ID passing")
    func singleSignOnSettings() async throws {
        let cases: [(AWSKeySource, String)] = [
            (.identityCenter(AWSIdentityCenterSettings(region: "us-east-1")), "Enter the AWS access portal’s start URL"),
            (.identityCenter(AWSIdentityCenterSettings(startURL: "https://corp.awsapps.com/start")), "Enter the region IAM Identity Center is in"),
            (.saml(AWSSAMLFederationSettings()), "Enter the identity provider’s sign-in address"),
            (.webIdentity(AWSWebIdentitySettings(issuerURL: "https://idp.example.com", clientID: "c")), "Enter the ARN of the IAM role the identity"),
            (.webIdentity(AWSWebIdentitySettings(issuerURL: "https://idp.example.com", roleARN: Support.analystARN)), "Enter the client ID"),
            (.profile(name: " "), "Choose the AWS profile"),
            (.profile(name: "analytics"), "To use the AWS profile “analytics”, allow PuggleDB to read the AWS folder"),
        ]
        for (keys, sentence) in cases {
            let context = Support.context(Support.profile(keys))
            await #expect { try await DynamoDBSignIn.credentialsProvider(in: context) } throws: { error in
                let text = (error as? AWSSignInError)?.message ?? (error as? DatabaseError)?.localizedDescription ?? ""
                return text.hasPrefix(sentence)
            }
        }
        let plainHTTP = Support.context(Support.profile(.identityCenter(AWSIdentityCenterSettings(startURL: "http://corp.awsapps.com/start",
                                                                                                    region: "us-east-1"))))
        await #expect(throws: AWSSignInError.self) { try await DynamoDBSignIn.credentialsProvider(in: plainHTTP) }
    }

    @Test("FIPS and dual-stack connections ask AWS STS, IAM Identity Center's OIDC service and its portal at their FIPS and dual-stack hosts")
    func signInHosts() {
        func profile(fips: Bool = false, dual: Bool = false, deployment: DynamoDBDeployment = .aws) -> DynamoDBProfile {
            DynamoDBProfile(deployment: deployment, region: "us-east-1", usesFIPS: fips, usesDualStack: dual)
        }
        typealias Hosts = DynamoDBSignInEndpoints
        #expect(Hosts.sts(region: "us-east-1", profile: profile()) == nil)
        #expect(Hosts.sts(region: "us-east-1", profile: profile(fips: true))?.absoluteString == "https://sts-fips.us-east-1.amazonaws.com")
        #expect(Hosts.sts(region: "eu-west-1", profile: profile(fips: true)) == nil)
        #expect(Hosts.sts(region: "eu-west-1", profile: profile(dual: true))?.absoluteString == "https://sts.eu-west-1.api.aws")
        #expect(Hosts.sts(region: "us-east-2", profile: profile(fips: true, dual: true))?.absoluteString == "https://sts-fips.us-east-2.api.aws")
        #expect(Hosts.sts(region: "us-gov-west-1", profile: profile(fips: true)) == nil)
        #expect(Hosts.oidc(region: "us-east-1", profile: profile(fips: true))?.absoluteString == "https://oidc-fips.us-east-1.api.aws")
        #expect(Hosts.oidc(region: "eu-west-1", profile: profile(dual: true))?.absoluteString == "https://oidc.eu-west-1.api.aws")
        #expect(Hosts.portal(region: "us-east-1", profile: profile(fips: true)) == nil)
        #expect(Hosts.portal(region: "eu-west-1", profile: profile(dual: true))?.absoluteString == "https://portal.sso.eu-west-1.api.aws")
        #expect(Hosts.sts(region: "us-east-1", profile: profile(fips: true, deployment: .dax))?.absoluteString == "https://sts-fips.us-east-1.amazonaws.com")
        #expect(Hosts.sts(region: "us-east-1", profile: profile(fips: true, deployment: .customEndpoint)) == nil)
    }
}
