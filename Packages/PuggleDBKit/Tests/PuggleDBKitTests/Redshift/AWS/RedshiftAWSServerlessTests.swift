import Foundation
import Testing
@testable import PuggleDBKit

/// The workgroup tools' Redshift Serverless calls: workgroups and their capacity, namespaces, and snapshots. Every
/// request goes to a scripted AWS endpoint on 127.0.0.1.
@Suite("Redshift Serverless tools' AWS calls", .timeLimit(.minutes(1)))
struct RedshiftAWSServerlessTests {
    typealias Support = RedshiftAWSTestSupport

    @Test("ListWorkgroups is read a page at a time and each workgroup with its endpoint, capacity and settings: catches a second page of workgroups never shown")
    func listWorkgroups() async throws {
        let (workgroups, calls) = try await ScriptedAWSEndpoint.with({ call in
            call.json?["nextToken"] == nil
                ? AWSReplies.json(#"{"workgroups": [\#(Support.workgroup("default-workgroup"))], "nextToken": "page-2"}"#)
                : AWSReplies.json(#"{"workgroups": [\#(Support.workgroup("analytics", namespace: "sales", status: "MODIFYING", base: 8, max: 64))]}"#)
        }) { endpoint in
            (try await Support.client().workgroups(), endpoint.calls)
        }
        #expect(calls.count == 2 && calls.allSatisfy { $0.target == "RedshiftServerless.ListWorkgroups" && $0.json?["maxResults"] == .number(100) })
        #expect(calls[1].json?["nextToken"] == .string("page-2") && calls.allSatisfy(\.signatureMatches))
        #expect(workgroups.map(\.name) == ["default-workgroup", "analytics"])
        let workgroup = workgroups[0]
        #expect(workgroup.isAvailable && workgroup.unavailableSentence == nil && workgroup.namespaceName == "default-namespace")
        #expect(workgroup.baseCapacity == 128 && workgroup.maxCapacity == 512 && workgroup.port == 5439)
        #expect(workgroup.address == "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com")
        #expect(workgroup.configParameters.first == RedshiftAWSWorkgroup.Parameter(key: "datestyle", value: "ISO, MDY"))
        #expect(workgroup.pricePerformanceLevel == 50 && workgroup.track == "current" && workgroup.pendingTrack == "trailing")
        #expect(workgroup.hasEnhancedVPCRouting && !workgroup.isPubliclyAccessible && workgroup.version == "1.0.88543")
        #expect(workgroup.createdAt.map { abs($0.timeIntervalSince1970 - 1_791_220_916.123456) < 0.001 } == true)
        #expect(workgroups[1].status == "MODIFYING" && workgroups[1].unavailableSentence?.contains("being changed") == true)
    }

    @Test("Capacity changes send one setting per UpdateWorkgroup and aren't sent twice after a server error: catches both settings in one request, which AWS refuses")
    func capacity() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ call in
            call.json?["maxCapacity"] == .number(1024)
                ? AWSReplies.jsonError("InternalServerException", "Internal error.", status: 500)
                : AWSReplies.json(#"{"workgroup": \#(Support.workgroup("default-workgroup", status: "MODIFYING", base: 64))}"#)
        }) { endpoint in
            let client = Support.client()
            #expect(try await client.setBaseCapacity(of: "default-workgroup", to: 64).baseCapacity == 64)
            _ = try await client.setMaxCapacity(of: " default-workgroup ", to: 256)
            await #expect(throws: AWSServiceError.self) { try await client.setMaxCapacity(of: "default-workgroup", to: 1024) }
            return endpoint.calls
        }
        #expect(calls.map { $0.json } == [.object(["workgroupName": .string("default-workgroup"), "baseCapacity": .number(64)]),
                                          .object(["workgroupName": .string("default-workgroup"), "maxCapacity": .number(256)]),
                                          .object(["workgroupName": .string("default-workgroup"), "maxCapacity": .number(1024)])])
        #expect(calls.allSatisfy { $0.target == "RedshiftServerless.UpdateWorkgroup" })
    }

    @Test("Changing both capacities raises the maximum first when the base goes above it, and waits for the workgroup between: catches a ConflictException halfway through")
    func bothCapacities() async throws {
        let state = LockedValue((base: 32, max: 64, busyReads: 0))
        let calls = try await ScriptedAWSEndpoint.with({ call in
            let reply: String = state.withLock { state in
                switch call.action {
                case "UpdateWorkgroup":
                    if case .number(let base)? = call.json?["baseCapacity"] { state.base = Int(base) }
                    if case .number(let max)? = call.json?["maxCapacity"] { state.max = Int(max) }
                    state.busyReads = 2
                    return Support.workgroup("default-workgroup", status: "MODIFYING", base: state.base, max: state.max)
                default:
                    state.busyReads -= 1
                    return Support.workgroup("default-workgroup", status: state.busyReads > 0 ? "MODIFYING" : "AVAILABLE", base: state.base, max: state.max)
                }
            }
            return AWSReplies.json(#"{"workgroup": \#(reply)}"#)
        }) { endpoint in
            let current = RedshiftAWSWorkgroup(name: "default-workgroup", namespaceName: "default-namespace", baseCapacity: 32, maxCapacity: 64)
            let changed = try await Support.client().setCapacity(of: current, base: 128, max: 256, pollInterval: .milliseconds(10))
            #expect(changed.baseCapacity == 128 && changed.maxCapacity == 256)
            let unchanged = try await Support.client().setCapacity(of: changed, base: 128, max: 256, pollInterval: .milliseconds(10))
            #expect(unchanged == changed)
            return endpoint.calls
        }
        #expect(calls.map(\.action) == ["UpdateWorkgroup", "GetWorkgroup", "GetWorkgroup", "UpdateWorkgroup"])
        #expect(calls[0].json?["maxCapacity"] == .number(256) && calls[0].json?["baseCapacity"] == nil)
        #expect(calls[3].json?["baseCapacity"] == .number(128) && calls[3].json?["maxCapacity"] == nil)
    }

    @Test("Lowering both capacities lowers the base first, and a workgroup that stays busy stops the change with a sentence: catches a capacity change that waits forever")
    func busyWorkgroup() async throws {
        let calls = try await ScriptedAWSEndpoint.with({ call in
            AWSReplies.json(#"{"workgroup": \#(Support.workgroup("default-workgroup", status: "MODIFYING", base: 8, max: 128))}"#)
        }) { endpoint in
            let current = RedshiftAWSWorkgroup(name: "default-workgroup", namespaceName: "default-namespace", baseCapacity: 128, maxCapacity: 512)
            let error = await #expect(throws: AWSServiceError.self) {
                try await Support.client().setCapacity(of: current, base: 8, max: 128, pollInterval: .milliseconds(10), timeout: .milliseconds(50))
            }
            #expect(error?.errorDescription?.hasPrefix("The Redshift Serverless workgroup “default-workgroup” is still being changed") == true)
            return endpoint.calls
        }
        #expect(calls.first?.json?["baseCapacity"] == .number(8) && calls.filter { $0.action == "UpdateWorkgroup" }.count == 1)
        #expect(calls.dropFirst().allSatisfy { $0.action == "GetWorkgroup" } && calls.count >= 2)
    }

    @Test("Base capacity choices follow AWS's steps, with 4 and the larger sizes only where AWS offers them: catches capacities AWS refuses in the region")
    func capacityChoices() {
        let east = RedshiftAWSClient.baseCapacityChoices(in: "us-east-1")
        #expect(east.prefix(4) == [4, 8, 16, 24] && east.contains(512) && east.contains(544) && east.last == 1024 && !east.contains(520))
        let sydney = RedshiftAWSClient.baseCapacityChoices(in: "ap-southeast-2")
        #expect(sydney.first == 4 && sydney.last == 512)
        let saoPaulo = RedshiftAWSClient.baseCapacityChoices(in: " SA-EAST-1 ")
        #expect(saoPaulo.first == 8 && saoPaulo.last == 512 && saoPaulo.count == 64)
    }

    @Test("A namespace and its snapshots are read, newest first, and a snapshot is made with its name and retention: catches role ARNs shown as AWS's written-out text")
    func namespacesAndSnapshots() async throws {
        let namespace = """
            {"namespace": {"namespaceName": "default-namespace", "namespaceId": "b1c2", "status": "AVAILABLE", "dbName": "dev", "adminUsername": "admin",
             "creationDate": "2026-10-05T17:21:56Z", "iamRoles": ["IamRole(applyStatus=in-sync, iamRoleArn=arn:aws:iam::123456789012:role/Copy)",
             "arn:aws:iam::123456789012:role/Unload"], "logExports": ["userlog", "connectionlog"], "kmsKeyId": "AWS_OWNED_KMS_KEY"}}
            """
        let calls = try await ScriptedAWSEndpoint.with({ call in
            switch call.action {
            case "GetNamespace": AWSReplies.json(namespace)
            case "ListSnapshots": AWSReplies.json(#"{"snapshots": [\#(Support.serverlessSnapshot("first", created: "2026-12-01T00:00:00Z")), "#
                + #"\#(Support.serverlessSnapshot("second", created: "2026-12-02T00:00:00Z", status: "CREATING"))]}"#)
            default: AWSReplies.json(#"{"snapshot": \#(Support.serverlessSnapshot("before-change", created: "2026-12-07T00:00:00Z", status: "CREATING"))}"#)
            }
        }) { endpoint in
            let client = Support.client()
            let found = try await client.namespace("default-namespace")
            #expect(found.isAvailable && found.databaseName == "dev" && found.adminUser == "admin" && found.logExports == ["userlog", "connectionlog"])
            #expect(found.iamRoleARNs == ["arn:aws:iam::123456789012:role/Copy", "arn:aws:iam::123456789012:role/Unload"])
            let snapshots = try await client.serverlessSnapshots(of: "default-namespace")
            #expect(snapshots.map(\.name) == ["second", "first"] && snapshots[0].status == "CREATING")
            #expect(snapshots[1].totalSizeMB == 2048 && snapshots[1].estimatedSecondsLeft == nil && snapshots[1].retentionDays == 7)
            let made = try await client.createServerlessSnapshot(of: "default-namespace", name: " before-change ", retentionDays: 7)
            #expect(made.name == "before-change" && made.namespaceName == "default-namespace")
            let unnamed = await #expect(throws: AWSServiceError.self) { try await client.createServerlessSnapshot(of: "default-namespace", name: " ") }
            #expect(unnamed?.errorDescription == "Enter a name for the snapshot.")
            return endpoint.calls
        }
        #expect(calls.map(\.action) == ["GetNamespace", "ListSnapshots", "CreateSnapshot"])
        #expect(calls[1].json?["namespaceName"] == .string("default-namespace") && calls[1].json?["maxResults"] == .number(100))
        #expect(calls[2].json == .object(["namespaceName": .string("default-namespace"), "snapshotName": .string("before-change"),
                                          "retentionPeriod": .number(7)]))
    }

    @Test("Refusals name the workgroup, namespace and region, and a busy workgroup says to wait: catches “AWS refused the request” for a mistyped workgroup")
    func refusals() async throws {
        try await ScriptedAWSEndpoint.with({ call in
            switch call.action {
            case "GetWorkgroup": AWSReplies.jsonError("ResourceNotFoundException", "Workgroup not found.", status: 400)
            case "GetNamespace": AWSReplies.jsonError("com.amazonaws.redshiftserverless#ResourceNotFoundException", "Namespace not found.", status: 400)
            default: AWSReplies.jsonError("ConflictException", "The workgroup is busy.", status: 400)
            }
        }) { _ in
            let client = Support.client(region: "eu-west-1")
            let workgroup = await #expect(throws: AWSServiceError.self) { try await client.workgroup("analytics") }
            #expect(workgroup?.errorDescription == "There’s no Redshift Serverless workgroup “analytics” in eu-west-1. Check the workgroup’s name and the region.")
            let namespace = await #expect(throws: AWSServiceError.self) { try await client.namespace("sales") }
            #expect(namespace?.errorDescription == "There’s no Redshift Serverless namespace “sales” in eu-west-1. Check the namespace’s name and the region.")
            let busy = await #expect(throws: AWSServiceError.self) { try await client.setBaseCapacity(of: "analytics", to: 16) }
            #expect(busy?.errorDescription?.hasPrefix("Redshift Serverless can’t do that right now") == true)
            let unnamed = await #expect(throws: AWSServiceError.self) { try await client.workgroup("") }
            #expect(unnamed?.errorDescription == "Enter the Redshift Serverless workgroup’s name.")
        }
    }
}
