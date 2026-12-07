import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// PuggleDB's own Redshift Serverless calls against the local Redshift stand-in's fake AWS endpoint: workgroups and
/// their capacity, namespaces, snapshots, and the IAM identity's temporary credentials.
@Suite("Redshift stand-in AWS: Serverless", .serialized, .timeLimit(.minutes(1)))
struct RedshiftStandInAWSServerlessTests {
    typealias Support = RedshiftStandInAWSTestSupport

    @Test("The Kit lists and reads the seeded workgroup and namespace as Redshift Serverless describes them, and a missing one is ResourceNotFoundException: catches JSON 1.1 replies the Kit misreads")
    func describe() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let workgroups = try await client.workgroups()
            #expect(workgroups.map(\.name) == ["puggledb-wg"])
            let workgroup = try await client.workgroup("puggledb-wg")
            #expect(workgroup.namespaceName == "puggledb-ns" && workgroup.isAvailable && workgroup.baseCapacity == 4 && workgroup.maxCapacity == 8)
            #expect(workgroup.address == standIn.configuration.host(ofWorkgroup: "puggledb-wg") && workgroup.port == 5439)
            #expect(workgroup.arn?.hasPrefix("arn:aws:redshift-serverless:us-east-1:123456789012:workgroup/") == true && workgroup.createdAt != nil)
            let namespaces = try await client.namespaces()
            #expect(namespaces.map(\.name) == ["puggledb-ns"])
            let namespace = try await client.namespace("puggledb-ns")
            #expect(namespace.adminUser == "puggle_admin" && namespace.databaseName == "dev" && namespace.isAvailable)
            #expect(namespace.iamRoleARNs == ["arn:aws:iam::123456789012:role/puggledb-copy"])
            #expect(namespace.adminPasswordSecretARN?.contains(":secret:redshift!puggledb-ns-puggle_admin-") == true)
            let missing = await Support.awsError { try await client.workgroup("puggledb-nope") }
            #expect(missing?.code == "ResourceNotFoundException" && missing?.isNotFound == true)
            let noNamespace = await Support.awsError { try await client.namespace("puggledb-nope") }
            #expect(noNamespace?.code == "ResourceNotFoundException")
            #expect(await Support.requests(host).first == "redshift-serverless ListWorkgroups 200")
        }
    }

    @Test("Capacity changes move the workgroup through MODIFYING and back, one setting a request, with the Kit's ordering when both change; a change during another or a base above the maximum is refused: catches the capacity sheet failing on AWS's one-at-a-time rule")
    func capacity() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let modifying = try await client.setMaxCapacity(of: "puggledb-wg", to: 32)
            #expect(modifying.status == "MODIFYING" && modifying.maxCapacity == 32)
            let busy = await Support.awsError { try await client.setBaseCapacity(of: "puggledb-wg", to: 8) }
            #expect(busy?.code == "ConflictException")
            let available = try await Support.waitFor({ try await client.workgroup("puggledb-wg") }, until: { $0.isAvailable })
            let both = try await client.setCapacity(of: available, base: 64, max: 128, pollInterval: .milliseconds(50), timeout: .seconds(10))
            #expect(both.baseCapacity == 64 && both.maxCapacity == 128)
            let settled = try await Support.waitFor({ try await client.workgroup("puggledb-wg") }, until: { $0.isAvailable })
            let aboveMax = await Support.awsError { try await client.setBaseCapacity(of: "puggledb-wg", to: 256) }
            #expect(settled.baseCapacity == 64 && aboveMax?.code == "ValidationException" && aboveMax?.message.contains("maximum") == true)
            let odd = await Support.awsError { try await client.setBaseCapacity(of: "puggledb-wg", to: 12) }
            #expect(odd?.code == "ValidationException")
            #expect(await Support.states(host).filter { $0.hasPrefix("puggledb-wg ") }.prefix(2) == ["puggledb-wg MODIFYING", "puggledb-wg AVAILABLE"])
        }
    }

    @Test("Namespace snapshots: the seeded one is listed, a new one is made and becomes available, and an unknown namespace is ResourceNotFoundException: catches Serverless snapshots the Kit can't list")
    func snapshots() async throws {
        try await Support.withStandIn { standIn, _ in
            let client = Support.client(standIn)
            let seeded = try await client.serverlessSnapshots(of: "puggledb-ns")
            #expect(seeded.map(\.name) == ["puggledb-ns-first"] && seeded[0].status == "AVAILABLE" && seeded[0].namespaceName == "puggledb-ns")
            let made = try await client.createServerlessSnapshot(of: "puggledb-ns", name: "puggledb-ns-before", retentionDays: 3)
            #expect(made.status == "CREATING" && made.retentionDays == 3)
            let listed = try await Support.waitFor({ try await client.serverlessSnapshots(of: "puggledb-ns") },
                                                   until: { $0.first(where: { $0.name == "puggledb-ns-before" })?.status == "AVAILABLE" })
            #expect(listed.map(\.name) == ["puggledb-ns-before", "puggledb-ns-first"])
            let unknown = await Support.awsError { try await client.serverlessSnapshots(of: "puggledb-nope") }
            #expect(unknown?.code == "ResourceNotFoundException")
            let taken = await Support.awsError { try await client.createServerlessSnapshot(of: "puggledb-ns", name: "puggledb-ns-first") }
            #expect(taken != nil)
        }
    }

    @Test("GetCredentials gives the IAM identity's user for the workgroup, by name or by its custom domain in any case, which ListCustomDomainAssociations also finds: catches Serverless sign-ins through a custom domain never tried")
    func credentials() async throws {
        try await Support.withStandIn { standIn, host in
            let client = Support.client(standIn)
            let byName = try await client.databaseCredentials(for: .workgroup("puggledb-wg"), as: .iamIdentity, durationSeconds: 3600)
            #expect(byName.user == "IAM:puggledb-tester" && byName.nextRefresh != nil && byName.expiration.timeIntervalSinceNow > 3000)
            await host.withControlPlane { plane in
                if let index = plane.workgroups.firstIndex(where: { $0.name == "puggledb-wg" }) { plane.workgroups[index].customDomainName = "Lake.PuggleDB.test" }
            }
            #expect(try await client.workgroupName(forCustomDomain: "lake.puggledb.test") == "puggledb-wg")
            let byDomain = try await client.databaseCredentials(for: .workgroup("", customDomain: "lake.puggledb.test"), as: .iamIdentity)
            #expect(byDomain.user == "IAM:puggledb-tester")
            let issued = await host.credentials
            #expect(issued.map(\.source) == [.serverlessCredentials, .serverlessCredentials])
            #expect(issued.allSatisfy { $0.target == "puggledb-wg" && $0.deployment == .serverless && $0.createsUser && $0.sessionUser == "IAM:puggledb-tester" })
            let missing = await Support.awsError { try await client.databaseCredentials(for: .workgroup("puggledb-nope"), as: .iamIdentity) }
            #expect(missing?.code == "ResourceNotFoundException")
        }
    }
}
