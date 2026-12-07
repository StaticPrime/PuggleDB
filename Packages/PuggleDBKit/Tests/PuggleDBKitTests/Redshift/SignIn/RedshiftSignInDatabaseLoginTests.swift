import Foundation
import Testing
@testable import PuggleDBKit

private typealias Support = RedshiftSignInTestSupport

/// The database password a federated sign-in gets with the IAM role's temporary keys, from a scripted AWS endpoint on
/// 127.0.0.1: GetClusterCredentials for a cluster, Redshift Serverless's GetCredentials for a workgroup, and AWS's
/// refusals.
@Suite("Redshift sign-in database passwords", .timeLimit(.minutes(1)))
struct RedshiftSignInDatabaseLoginTests {
    /// The keys `Support.assumed` gives the role.
    static let roleKeys = AWSCredentials(accessKeyID: "ASIAPUGGLEDBROLE0003", secretAccessKey: "PuggleDBRoleSecret/0000+0000000000000003",
                                         sessionToken: "FwoGZXIvYXdzEJr//////////wEaDpug+token==")

    static var logins: RedshiftSignInDatabaseLogins { RedshiftSignInDatabaseLogins(http: Support.aws) }

    /// What the sign-in asks for "alice" on the cluster, joining a group and made if she isn't there.
    static func aliceOnCluster() throws -> RedshiftDatabaseLoginRequest {
        try RedshiftDatabaseLoginRequest(target: Support.target(user: "alice"), settings: RedshiftSSOSettings(dbGroups: ["Readers"], autoCreate: true),
                                         saml: nil, tokenUser: nil)
    }

    @Test("A cluster's user gets GetClusterCredentials and a workgroup GetCredentials, signed with the role's keys and its session token, for no one database: catches a password asked for with the wrong keys or only good for one database")
    func clusterAndWorkgroup() async throws {
        let cluster = try Self.aliceOnCluster()
        let workgroup = try RedshiftDatabaseLoginRequest(target: Support.target(user: "alice", serverless: true), settings: RedshiftSSOSettings(),
                                                         saml: nil, tokenUser: nil)
        let calls = try await ScriptedAWSEndpoint.with(credentials: [Self.roleKeys], { call in
            call.action == "GetCredentials"
                ? AWSReplies.json(#"{"dbUser": "IAMR:Analyst", "dbPassword": "sls/pass", "expiration": 1796130000}"#)
                : RedshiftAWSTestSupport.redshift("GetClusterCredentials", """
                    <DbUser>IAMA:alice</DbUser><DbPassword>cluster/pass+1</DbPassword><Expiration>2026-12-07T13:00:00Z</Expiration>
                    """)
        }) { endpoint in
            let password = try await Self.logins.databaseLogin(cluster, using: Self.roleKeys)
            #expect(password.user == "IAMA:alice" && password.password == "cluster/pass+1")
            #expect(password.expiration == Date(timeIntervalSince1970: 1_796_648_400))
            let serverless = try await Self.logins.databaseLogin(workgroup, using: Self.roleKeys)
            #expect(serverless.user == "IAMR:Analyst" && serverless.password == "sls/pass" && serverless.expiration == Date(timeIntervalSince1970: 1_796_130_000))
            return endpoint.calls
        }
        #expect(calls.count == 2 && calls.allSatisfy { $0.signatureMatches && $0.accessKeyID == Self.roleKeys.accessKeyID && $0.region == "us-west-2" })
        #expect(calls.allSatisfy { $0.headers["x-amz-security-token"] == Self.roleKeys.sessionToken })
        #expect(calls.first?.service == "redshift")
        #expect(calls.first?.form == ["Action": "GetClusterCredentials", "Version": "2012-12-01", "DbUser": "alice", "DurationSeconds": "900",
                                      "AutoCreate": "true", "DbGroups.DbGroup.1": "Readers", "ClusterIdentifier": "examplecluster"])
        #expect(calls.last?.service == "redshift-serverless" && calls.last?.target == "RedshiftServerless.GetCredentials")
        #expect(calls.last?.json == AWSJSONValue.parse(Data(#"{"workgroupName": "analytics", "durationSeconds": 900}"#.utf8)))
    }

    @Test("A cluster that can't take connections says why in AWS's words, a missing one names its identifier and region, and a role that may not ask is told what to allow: catches a paused cluster reported as a refused password")
    func refusals() async throws {
        let request = try Self.aliceOnCluster()
        let paused = try await ScriptedAWSEndpoint.with(credentials: [Self.roleKeys], { call in
            call.action == "DescribeClusters"
                ? RedshiftAWSTestSupport.clusters([RedshiftAWSTestSupport.cluster("examplecluster", status: "paused", availability: "Unavailable")])
                : RedshiftAWSTestSupport.redshiftError("InvalidClusterState", "Cluster examplecluster is paused.")
        }) { endpoint in
            let error = try await #require(throws: RedshiftSignInError.self) { try await Self.logins.databaseLogin(request, using: Self.roleKeys) }
            #expect(endpoint.calls.map(\.action) == ["GetClusterCredentials", "DescribeClusters"])
            return error
        }
        #expect(paused.reason == .unreachable && paused.message.contains("examplecluster") && paused.message.contains("paused"))
        #expect(paused.detail?.contains("examplecluster is paused") == true)

        // The role may only ask for passwords, so AWS's own word on the cluster is all there is.
        let missing = try await ScriptedAWSEndpoint.with(credentials: [Self.roleKeys], { call in
            call.action == "DescribeClusters"
                ? RedshiftAWSTestSupport.redshiftError("AccessDenied", "Not authorized to perform redshift:DescribeClusters", status: 403)
                : RedshiftAWSTestSupport.redshiftError("ClusterNotFound", "Cluster examplecluster not found.", status: 404)
        }) { endpoint in
            let error = try await #require(throws: AWSServiceError.self) { try await Self.logins.databaseLogin(request, using: Self.roleKeys) }
            #expect(endpoint.calls.map(\.action) == ["GetClusterCredentials", "DescribeClusters"])
            return request.refusal(error, role: Support.analyst.roleARN)
        }
        let notFound = try #require(missing as? RedshiftSignInError)
        #expect(notFound.reason == .configuration && notFound.message.contains("“examplecluster” in us-west-2") && notFound.message.contains("Analyst"))
        #expect(notFound.detail == "AWS said: Cluster examplecluster not found. (ClusterNotFound)")

        let denied = try await ScriptedAWSEndpoint.with(credentials: [Self.roleKeys], { _ in
            RedshiftAWSTestSupport.redshiftError("AccessDenied", "User is not authorized to perform redshift:GetClusterCredentials", status: 403)
        }) { endpoint in
            let error = try await #require(throws: AWSServiceError.self) { try await Self.logins.databaseLogin(request, using: Self.roleKeys) }
            #expect(endpoint.calls.count == 1)
            return request.refusal(error, role: Support.analyst.roleARN)
        }
        let refused = try #require(denied as? RedshiftSignInError)
        #expect(refused.reason == .refused)
        #expect(refused.message == "The IAM role Analyst isn’t allowed to call redshift:GetClusterCredentials and redshift:JoinGroup and redshift:CreateClusterUser for this cluster and user. Ask whoever manages the AWS account to allow it.")
    }
}
