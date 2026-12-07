import Foundation
import Testing
@testable import PuggleDBKit

/// What Choose Cluster… lists: a region's provisioned clusters and Serverless workgroups, asked for side by side, and what
/// it says when AWS refuses one list or both, or can't be reached. Every request goes to a scripted AWS endpoint on
/// 127.0.0.1.
@Suite("Redshift Choose Cluster…'s AWS listing", .timeLimit(.minutes(1)))
struct RedshiftAWSDirectoryTests {
    typealias Support = RedshiftAWSTestSupport

    /// AWS's refusal of an Amazon Redshift API action, as the Query protocol sends it.
    static func deniedXML(_ action: String) -> TestHTTPServer.Response {
        Support.redshiftError("AccessDenied", "User: arn:aws:iam::123456789012:user/pug is not authorized to perform: \(action) on resource: *", status: 403)
    }

    /// AWS's refusal of a Redshift Serverless operation, as JSON 1.1 sends it.
    static func deniedJSON(_ action: String) -> TestHTTPServer.Response {
        AWSReplies.jsonError("AccessDeniedException", "User: arn:aws:iam::123456789012:user/pug is not authorized to perform: \(action) on resource: *",
                             status: 400)
    }

    /// Workgroups in a `ListWorkgroups` reply.
    static func workgroups(_ workgroups: [String], next: String? = nil) -> TestHTTPServer.Response {
        AWSReplies.json(#"{"workgroups": [\#(workgroups.joined(separator: ", "))]\#(next.map { #", "nextToken": "\#($0)""# } ?? "")}"#)
    }

    @Test("Both lists are read, every page, signed for the region, in name order: catches a second page left out, or a list in AWS's order")
    func bothListed() async throws {
        let (directory, calls) = try await ScriptedAWSEndpoint.with({ call in
            switch call.action {
            case "DescribeClusters":
                call.form["Marker"] == nil
                    ? Support.clusters([Support.cluster("warehouse"), Support.cluster("archive", status: "paused", availability: "Unavailable")],
                                       marker: "page-2")
                    : Support.clusters([Support.cluster("analytics")])
            default:
                call.json?["nextToken"] == nil
                    ? Self.workgroups([Support.workgroup("reports")], next: "page-2")
                    : Self.workgroups([Support.workgroup("default-workgroup", namespace: "default-namespace")])
            }
        }) { endpoint in
            (try await Support.client(region: "eu-west-1").directory(), endpoint.calls)
        }
        #expect(directory.region == "eu-west-1" && directory.problem == nil && !directory.listedNothing)
        #expect(directory.clusters.map(\.identifier) == ["analytics", "archive", "warehouse"])
        #expect(directory.workgroups.map(\.name) == ["default-workgroup", "reports"])
        #expect(directory.clusters[1].isPaused && directory.clusters[0].address == "analytics.c0ffee123abc.us-east-1.redshift.amazonaws.com")
        #expect(directory.workgroups[0].address == "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com")
        #expect(calls.filter { $0.action == "DescribeClusters" }.allSatisfy { $0.service == "redshift" }
                    && calls.filter { $0.action == "ListWorkgroups" }.allSatisfy { $0.service == "redshift-serverless" })
        #expect(calls.count == 4 && calls.allSatisfy { $0.signatureMatches && $0.region == "eu-west-1" })
    }

    @Test("Keys refused one list still list the other, and the sentence names the action to allow: catches the whole list lost to one refusal")
    func oneRefused() async throws {
        let clustersRefused = try await ScriptedAWSEndpoint.with({ call in
            call.action == "DescribeClusters" ? Self.deniedXML("redshift:DescribeClusters") : Self.workgroups([Support.workgroup("reports")])
        }) { _ in
            try await Support.client().directory()
        }
        #expect(clustersRefused.clusters.isEmpty && clustersRefused.workgroups.map(\.name) == ["reports"] && !clustersRefused.listedNothing)
        #expect(clustersRefused.problem == "The provisioned clusters aren’t listed. These AWS keys aren’t allowed to call redshift:DescribeClusters. "
            + "Ask whoever manages the AWS account to allow it for the user or role the keys belong to.")

        let workgroupsRefused = try await ScriptedAWSEndpoint.with({ call in
            call.action == "DescribeClusters" ? Support.clusters([Support.cluster("warehouse")]) : Self.deniedJSON("redshift-serverless:ListWorkgroups")
        }) { _ in
            try await Support.client().directory()
        }
        #expect(workgroupsRefused.clusters.map(\.identifier) == ["warehouse"] && workgroupsRefused.workgroups.isEmpty)
        #expect(workgroupsRefused.problem == "The Serverless workgroups aren’t listed. These AWS keys aren’t allowed to call "
            + "redshift-serverless:ListWorkgroups. Ask whoever manages the AWS account to allow it for the user or role the keys belong to.")
    }

    @Test("Keys refused both lists are told both actions to allow, in one sentence: catches a sentence that names only one")
    func bothRefused() async throws {
        let directory = try await ScriptedAWSEndpoint.with({ call in
            call.action == "DescribeClusters" ? Self.deniedXML("redshift:DescribeClusters") : Self.deniedJSON("redshift-serverless:ListWorkgroups")
        }) { _ in
            try await Support.client().directory()
        }
        #expect(directory.listedNothing && directory.clusters.isEmpty && directory.workgroups.isEmpty)
        #expect(directory.problem == "These AWS keys aren’t allowed to list the region’s clusters or workgroups. Ask whoever manages the AWS account to allow "
            + "redshift:DescribeClusters and redshift-serverless:ListWorkgroups for the user or role the keys belong to.")
    }

    @Test("Keys AWS doesn't take, or AWS out of reach, are said once for both lists: catches the same sentence twice")
    func sameTroubleOnce() async throws {
        let unknown = try await ScriptedAWSEndpoint.with({ call in
            call.action == "DescribeClusters"
                ? Support.redshiftError("InvalidClientTokenId", "The security token included in the request is invalid.", status: 403)
                : AWSReplies.jsonError("UnrecognizedClientException", "The security token included in the request is invalid.", status: 400)
        }) { _ in
            try await Support.client().directory()
        }
        #expect(unknown.listedNothing)
        #expect(unknown.problem == "AWS doesn’t recognize the access key ID. Check that it’s typed correctly and still active, and that the AWS account has "
            + "the region us-east-1 turned on.")

        let closed = try #require(URL(string: "http://127.0.0.1:9"))
        let unreachable = try await AWSTestHooks.withOverrides(aws: closed) {
            try await Support.client().directory()
        }
        let sentence = try #require(unreachable.problem)
        #expect(unreachable.listedNothing && sentence.hasPrefix("PuggleDB couldn’t reach AWS at 127.0.0.1: ") && sentence.hasSuffix(".")
                    && sentence.components(separatedBy: "couldn’t reach AWS").count == 2)
    }

    @Test("Different troubles for the two lists are each said, after what wasn't listed: catches one of them dropped")
    func differentTroubles() async throws {
        let directory = try await ScriptedAWSEndpoint.with({ call in
            call.action == "DescribeClusters"
                ? Self.deniedXML("redshift:DescribeClusters")
                : AWSReplies.jsonError("ValidationException", "1 validation error detected: Value at 'maxResults' failed to satisfy constraint.", status: 400)
        }) { _ in
            try await Support.client().directory()
        }
        let sentence = try #require(directory.problem)
        #expect(sentence.hasPrefix("The provisioned clusters aren’t listed. These AWS keys aren’t allowed to call redshift:DescribeClusters. "))
        #expect(sentence.contains(" The Serverless workgroups aren’t listed either. AWS refused the request: 1 validation error detected"))
    }

    @Test("A directory made without AWS keeps its lists in name order and says nothing went wrong: catches the order of what a self-test gives")
    func madeWithoutAWS() {
        let directory = RedshiftAWSDirectory(region: "us-west-2", clusters: [RedshiftAWSCluster(identifier: "zeta"), RedshiftAWSCluster(identifier: "Alpha")],
                                             workgroups: [RedshiftAWSWorkgroup(name: "wg-10", namespaceName: "ns"),
                                                          RedshiftAWSWorkgroup(name: "wg-9", namespaceName: "ns")])
        #expect(directory.clusters.map(\.identifier) == ["Alpha", "zeta"] && directory.workgroups.map(\.name) == ["wg-9", "wg-10"])
        #expect(directory.problem == nil && !directory.listedNothing)
    }
}
