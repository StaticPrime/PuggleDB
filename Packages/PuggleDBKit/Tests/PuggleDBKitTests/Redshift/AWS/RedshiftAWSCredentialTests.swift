import Foundation
import Testing
@testable import PuggleDBKit

/// IAM's temporary database credentials for clusters and workgroups, custom domains, and finding where a cluster or
/// workgroup takes connections. Every request goes to a scripted AWS endpoint on 127.0.0.1.
@Suite("Redshift IAM credentials and endpoints", .timeLimit(.minutes(1)))
struct RedshiftAWSCredentialTests {
    typealias Support = RedshiftAWSTestSupport

    static let clusterCredentials = """
        <DbUser>IAMA:analyst</DbUser>
        <Expiration>2019-12-27T19:44:51.001Z</Expiration>
        <DbPassword>AMAFUyyuros/QjxPTtgzcsuQsqzIasdzJEN04aCtWDzXx1O9d6UmpkBtvEeqFly/EXAMPLE==</DbPassword>
        """

    @Test("GetClusterCredentials names the user, database, cluster, duration, auto-create and groups, signed for redshift: catches a sign-in AWS refuses for a missing DbUser")
    func clusterUserCredentials() async throws {
        let (credentials, calls) = try await ScriptedAWSEndpoint.with({ _ in Support.redshift("GetClusterCredentials", Self.clusterCredentials) }) { endpoint in
            let credentials = try await Support.client(region: "us-west-2").databaseCredentials(
                for: .cluster(" examplecluster "), as: .databaseUser(" analyst ", autoCreate: true, groups: ["readers", " ", "loaders"]), database: "sales",
                durationSeconds: 7200)
            return (credentials, endpoint.calls)
        }
        let call = try #require(calls.first)
        #expect(calls.count == 1 && call.service == "redshift" && call.region == "us-west-2" && call.signatureMatches)
        #expect(call.form == ["Action": "GetClusterCredentials", "Version": "2012-12-01", "DbUser": "analyst", "DbName": "sales",
                              "DurationSeconds": "3600", "AutoCreate": "true", "DbGroups.DbGroup.1": "readers", "DbGroups.DbGroup.2": "loaders",
                              "ClusterIdentifier": "examplecluster"])
        #expect(credentials.user == "IAMA:analyst" && credentials.password.hasSuffix("EXAMPLE==") && credentials.nextRefresh == nil)
        #expect(abs(credentials.expiration.timeIntervalSince1970 - 1_577_475_891.001) < 0.0005)
        #expect(!String(describing: credentials).contains("EXAMPLE") && String(describing: credentials).contains("****"))
        #expect(!credentials.isFresh(at: credentials.expiration.addingTimeInterval(-30)) && credentials.isFresh(at: credentials.expiration.addingTimeInterval(-120)))
    }

    @Test("The IAM identity's credentials use GetClusterCredentialsWithIAM without a user, and its NextRefreshTime: catches IAM's own user asked for by name")
    func clusterIdentityCredentials() async throws {
        let result = """
            <DbUser>IAMR:Analyst</DbUser><DbPassword>pass/word+1</DbPassword>
            <Expiration>2026-12-07T13:00:00Z</Expiration><NextRefreshTime>2026-12-07T12:45:00Z</NextRefreshTime>
            """
        let (credentials, calls) = try await ScriptedAWSEndpoint.with({ _ in Support.redshift("GetClusterCredentialsWithIAM", result) }) { endpoint in
            (try await Support.client().databaseCredentials(for: .cluster("examplecluster"), as: .iamIdentity, database: " "), endpoint.calls)
        }
        #expect(calls.first?.form == ["Action": "GetClusterCredentialsWithIAM", "Version": "2012-12-01", "ClusterIdentifier": "examplecluster"])
        #expect(credentials.user == "IAMR:Analyst" && credentials.password == "pass/word+1")
        let refresh = try #require(credentials.nextRefresh)
        #expect(!credentials.isFresh(at: refresh.addingTimeInterval(1)) && credentials.isFresh(at: refresh.addingTimeInterval(-1)))
    }

    @Test("A workgroup's IAM identity uses Redshift Serverless's GetCredentials, and a database user the cluster API's redshift-serverless-<workgroup>: catches Serverless sign-ins sent to the cluster API by name")
    func serverlessCredentials() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ call in
            call.action == "GetCredentials"
                ? AWSReplies.json(#"{"dbUser": "IAMR:Analyst", "dbPassword": "sls/pass", "expiration": 1796130000, "nextRefreshTime": 1796129100}"#)
                : Support.redshift("GetClusterCredentials", Self.clusterCredentials)
        }) { endpoint in
            let client = Support.client()
            let identity = try await client.databaseCredentials(for: .workgroup("default-workgroup"), as: .iamIdentity, database: "dev", durationSeconds: 900)
            #expect(identity.user == "IAMR:Analyst" && identity.password == "sls/pass")
            #expect(identity.expiration == Date(timeIntervalSince1970: 1_796_130_000) && identity.nextRefresh == Date(timeIntervalSince1970: 1_796_129_100))
            let user = try await client.databaseCredentials(for: .workgroup("default-workgroup"), as: .databaseUser("analyst"))
            #expect(user.user == "IAMA:analyst")
            return endpoint.calls
        }
        #expect(calls.count == 2)
        #expect(calls[0].service == "redshift-serverless" && calls[0].target == "RedshiftServerless.GetCredentials" && calls[0].signatureMatches)
        #expect(calls[0].headers["content-type"] == "application/x-amz-json-1.1")
        #expect(calls[0].json == AWSJSONValue.parse(Data(#"{"workgroupName": "default-workgroup", "dbName": "dev", "durationSeconds": 900}"#.utf8)))
        #expect(calls[1].service == "redshift" && calls[1].form["ClusterIdentifier"] == "redshift-serverless-default-workgroup")
        #expect(calls[1].form["DbUser"] == "analyst" && calls[1].form["AutoCreate"] == nil && calls[1].form["DurationSeconds"] == nil)
    }

    @Test("A cluster known only by its custom domain is asked for by the domain, then by the cluster the domain's association names: catches IAM sign-ins through a custom domain that never work")
    func clusterCustomDomain() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ call in
            switch (call.action, call.form["CustomDomainName"]) {
            case ("GetClusterCredentials", _?):
                return Support.redshiftError("UnsupportedOperation", "Custom domain name isn't supported for this operation.")
            case ("DescribeCustomDomainAssociations", _):
                return Support.redshift("DescribeCustomDomainAssociations", """
                    <Associations><Association><CustomDomainCertificateArn>arn:aws:acm:us-east-1:123456789012:certificate/abc</CustomDomainCertificateArn>
                    <CertificateAssociations>
                      <CertificateAssociation><CustomDomainName>other.example.com</CustomDomainName><ClusterIdentifier>other</ClusterIdentifier></CertificateAssociation>
                      <CertificateAssociation><CustomDomainName>warehouse.example.com</CustomDomainName><ClusterIdentifier>examplecluster</ClusterIdentifier></CertificateAssociation>
                    </CertificateAssociations></Association></Associations>
                    """)
            default:
                return Support.redshift("GetClusterCredentials", Self.clusterCredentials)
            }
        }) { endpoint in
            let credentials = try await Support.client().databaseCredentials(for: .cluster("", customDomain: "Warehouse.Example.com."),
                                                                             as: .databaseUser("analyst"))
            #expect(credentials.user == "IAMA:analyst")
            return endpoint.calls
        }
        #expect(calls.map(\.action) == ["GetClusterCredentials", "DescribeCustomDomainAssociations", "GetClusterCredentials"])
        #expect(calls[0].form["CustomDomainName"] == "warehouse.example.com" && calls[0].form["ClusterIdentifier"] == nil)
        #expect(calls[1].form["CustomDomainName"] == "warehouse.example.com" && calls[1].form["MaxRecords"] == "100")
        #expect(calls[2].form["ClusterIdentifier"] == "examplecluster" && calls[2].form["CustomDomainName"] == nil)
    }

    @Test("Keys AWS refuses aren't tried another way, and the refusal says why: catches a custom domain lookup hiding an unknown access key")
    func refusedKeysNotRetried() async throws {
        let unknown = AWSCredentials(accessKeyID: "AKIAUNKNOWN000000000", secretAccessKey: "wrong")
        let (error, calls) = try await ScriptedAWSEndpoint.with({ _ in Support.redshift("GetClusterCredentials", Self.clusterCredentials) }) { endpoint in
            let error = await #expect(throws: AWSServiceError.self) {
                try await Support.client(credentials: unknown).databaseCredentials(for: .cluster("", customDomain: "warehouse.example.com"),
                                                                                   as: .databaseUser("analyst"))
            }
            return (error, endpoint.calls)
        }
        #expect(calls.count == 1 && error?.code == "InvalidClientTokenId")
        #expect(error?.errorDescription?.contains("doesn’t recognize the access key ID") == true)
    }

    @Test("A workgroup known only by its custom domain is asked for by the domain, then by the workgroup the association names: catches Serverless custom domains that never sign in")
    func workgroupCustomDomain() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ call in
            switch call.action {
            case "GetCredentials" where call.json?["customDomainName"] != nil:
                return AWSReplies.jsonError("ValidationException", "Custom domain isn't associated.", status: 400)
            case "ListCustomDomainAssociations":
                return AWSReplies.json(#"{"associations": [{"customDomainName": "sls.example.com", "workgroupName": "analytics"}]}"#)
            default:
                return AWSReplies.json(#"{"dbUser": "IAM:alice", "dbPassword": "p", "expiration": 1796130000}"#)
            }
        }) { endpoint in
            let credentials = try await Support.client().databaseCredentials(for: .workgroup(" ", customDomain: "sls.example.com"), as: .iamIdentity)
            #expect(credentials.user == "IAM:alice" && credentials.nextRefresh == nil)
            return endpoint.calls
        }
        #expect(calls.map(\.action) == ["GetCredentials", "ListCustomDomainAssociations", "GetCredentials"])
        #expect(calls[1].json?["customDomainName"] == .string("sls.example.com") && calls[1].json?["maxResults"] == .number(100))
        #expect(calls[2].json?["workgroupName"] == .string("analytics") && calls[2].json?["customDomainName"] == nil)
    }

    @Test("What's missing is said before AWS is asked, and AWS's refusals name the cluster and the region: catches “AWS refused the request” for a mistyped cluster")
    func missingAndRefused() async throws {
        let client = Support.client()
        let calls = try await ScriptedAWSEndpoint.with({ call in
            call.form["ClusterIdentifier"] == "missing"
                ? Support.redshiftError("ClusterNotFound", "Cluster missing not found.", status: 404)
                : Support.redshiftError("AccessDenied", "User: arn:aws:iam::123456789012:user/alice is not authorized to perform: "
                    + "redshift:GetClusterCredentials on resource: arn:aws:redshift:us-east-1:123456789012:dbuser:examplecluster/analyst", status: 403)
        }) { endpoint in
            let noUser = await #expect(throws: AWSServiceError.self) {
                try await client.databaseCredentials(for: .cluster("examplecluster"), as: .databaseUser("  "))
            }
            #expect(noUser?.errorDescription == "Enter the database user to sign in as with IAM.")
            let noCluster = await #expect(throws: AWSServiceError.self) {
                try await client.databaseCredentials(for: .cluster(""), as: .iamIdentity)
            }
            #expect(noCluster?.errorDescription == "Enter the Amazon Redshift cluster’s identifier to sign in to it with IAM.")
            let noWorkgroup = await #expect(throws: AWSServiceError.self) {
                try await client.databaseCredentials(for: .workgroup(""), as: .databaseUser("analyst"))
            }
            #expect(noWorkgroup?.errorDescription?.hasPrefix("Enter the Redshift Serverless workgroup’s name") == true)
            #expect(endpoint.calls.isEmpty)
            let notFound = await #expect(throws: AWSServiceError.self) {
                try await client.databaseCredentials(for: .cluster("missing"), as: .databaseUser("analyst"))
            }
            #expect(notFound?.errorDescription == "There’s no Amazon Redshift cluster “missing” in us-east-1. Check the cluster’s identifier and the region.")
            let denied = await #expect(throws: AWSServiceError.self) {
                try await client.databaseCredentials(for: .cluster("examplecluster"), as: .databaseUser("analyst"))
            }
            #expect(denied?.errorDescription?.contains("aren’t allowed to call redshift:GetClusterCredentials") == true)
            return endpoint.calls
        }
        #expect(calls.count == 2)
    }

    @Test("A cluster's or workgroup's endpoint comes from DescribeClusters or GetWorkgroup, and a paused cluster says so: catches connecting by identifier to a cluster that's paused")
    func endpoints() async throws {
        try await ScriptedAWSEndpoint.with({ call in
            switch (call.action, call.form["ClusterIdentifier"]) {
            case ("DescribeClusters", "paused"?):
                return Support.clusters([Support.cluster("paused", status: "paused", availability: "Unavailable")])
            case ("DescribeClusters", "creating"?):
                return Support.clusters([Support.cluster("creating", status: "creating", availability: "Unavailable")])
            case ("DescribeClusters", let identifier?):
                return Support.clusters([Support.cluster(identifier, port: 5440)])
            default:
                return AWSReplies.json(#"{"workgroup": \#(Support.workgroup("default-workgroup", port: 5441))}"#)
            }
        }) { endpoint in
            let client = Support.client()
            let cluster = try await client.endpoint(of: .cluster("examplecluster"))
            #expect(cluster.host == "examplecluster.c0ffee123abc.us-east-1.redshift.amazonaws.com" && cluster.port == 5440)
            let workgroup = try await client.endpoint(of: .workgroup("default-workgroup"))
            #expect(workgroup.host == "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com" && workgroup.port == 5441)
            let paused = await #expect(throws: AWSServiceError.self) { try await client.endpoint(of: .cluster("paused")) }
            #expect(paused?.errorDescription == "The Amazon Redshift cluster “paused” is paused, so it takes no connections. Resume it, then connect again.")
            let creating = await #expect(throws: AWSServiceError.self) { try await client.endpoint(of: .cluster("creating")) }
            #expect(creating?.errorDescription?.contains("is still being made") == true)
            #expect(endpoint.calls.map(\.action) == ["DescribeClusters", "GetWorkgroup", "DescribeClusters", "DescribeClusters"])
            #expect(endpoint.calls[1].json == .object(["workgroupName": .string("default-workgroup")]))
        }
    }

    @Test("After a connection fails, AWS says why when it can: paused, missing, or nothing when it's available or the keys may not ask: catches “couldn’t connect” for a paused cluster")
    func unavailability() async throws {
        try await ScriptedAWSEndpoint.with({ call in
            switch call.form["ClusterIdentifier"] ?? call.json?.string("workgroupName") ?? "" {
            case "paused": Support.clusters([Support.cluster("paused", status: "paused", availability: "Unavailable")])
            case "resizing": Support.clusters([Support.cluster("resizing", status: "resizing", availability: "Modifying")])
            case "missing": Support.redshiftError("ClusterNotFound", "Cluster missing not found.", status: 404)
            case "secret": Support.redshiftError("AccessDenied", "not authorized", status: 403)
            case "busy": AWSReplies.json(#"{"workgroup": \#(Support.workgroup("busy", status: "MODIFYING"))}"#)
            case "gone": AWSReplies.jsonError("ResourceNotFoundException", "Workgroup gone not found.", status: 400)
            default: Support.clusters([Support.cluster("examplecluster")])
            }
        }) { _ in
            let client = Support.client()
            #expect(await client.unavailability(of: .cluster("paused"))?.contains("is paused") == true)
            #expect(await client.unavailability(of: .cluster("resizing"))?.contains("is being resized") == true)
            #expect(await client.unavailability(of: .cluster("missing")) == "There’s no Amazon Redshift cluster “missing” in us-east-1. Check the cluster’s "
                + "identifier and the region.")
            #expect(await client.unavailability(of: .cluster("secret")) == nil)
            #expect(await client.unavailability(of: .cluster("examplecluster")) == nil)
            #expect(await client.unavailability(of: .workgroup("busy"))?.contains("is being changed") == true)
            #expect(await client.unavailability(of: .workgroup("gone"))?.hasPrefix("There’s no Redshift Serverless workgroup “gone” in us-east-1") == true)
        }
    }

    @Test("A cluster's states read as AWS words them, with sentences for the ones that keep connections out: catches a paused cluster shown as available")
    func clusterStates() {
        var cluster = RedshiftAWSCluster(identifier: "examplecluster")
        cluster.automatedSnapshotRetentionDays = 1
        #expect(cluster.isAvailable && cluster.canPause && !cluster.canResume && cluster.unavailableSentence == nil && cluster.connectionBlocker == nil)
        cluster.automatedSnapshotRetentionDays = 0
        #expect(!cluster.canPause)
        cluster.status = "Paused"
        #expect(cluster.isPaused && cluster.canResume && cluster.connectionBlocker?.contains("is paused") == true)
        cluster.status = "available, prep-for-resize"
        #expect(cluster.isResizing && !cluster.isAvailable && cluster.connectionBlocker == nil && cluster.unavailableSentence?.contains("being resized") == true)
        cluster.status = "incompatible-network"
        #expect(cluster.unavailableSentence?.contains("“incompatible-network”") == true)
        cluster.status = "available"
        cluster.availability = "Maintenance"
        #expect(cluster.unavailableSentence?.contains("being maintained") == true)
        let workgroup = RedshiftAWSWorkgroup(name: "wg", namespaceName: "ns", status: "CREATING")
        #expect(!workgroup.isAvailable && workgroup.connectionBlocker?.contains("still being made") == true)
    }
}
