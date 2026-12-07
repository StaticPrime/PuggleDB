import Foundation
import Testing
@testable import PuggleDBKit

/// The cluster and workgroup tools' own logic, without AWS: how a state is shown, what AWS would refuse now, the
/// reviews' words and requests, the maintenance window, the resize, capacity and snapshot choices, and following a
/// change until it settles.
@Suite("Redshift cluster tools", .timeLimit(.minutes(1)))
struct RedshiftClusterToolTests {
    static func cluster(_ status: String = "available", availability: String? = "Available", nodeType: String = "ra3.xlplus", nodes: Int = 2,
                        elastic: [Int] = [1, 3, 4]) -> RedshiftAWSCluster {
        var cluster = RedshiftAWSCluster(identifier: "pugshop", status: status, nodeType: nodeType, numberOfNodes: nodes)
        cluster.availability = availability
        cluster.automatedSnapshotRetentionDays = 1
        cluster.elasticResizeNodeCounts = elastic
        return cluster
    }

    static func workgroup(_ status: String = "AVAILABLE", base: Int? = 8, max: Int? = 64) -> RedshiftAWSWorkgroup {
        RedshiftAWSWorkgroup(name: "pugshop", namespaceName: "pugshop-ns", status: status, baseCapacity: base, maxCapacity: max)
    }

    // MARK: Status

    @Test("A cluster's headline is AWS's availability with its free-form status beside it, and its tone follows the status first: catches a resize shown as plain Available, or a paused cluster shown as a fault")
    func status() {
        let available = RedshiftClusterStatus(Self.cluster())
        #expect(available.headline == "Available" && available.awsStatus == "available" && available.tone == .ready && available.explanation == nil)
        let paused = RedshiftClusterStatus(Self.cluster("paused", availability: "Unavailable"))
        #expect(paused.headline == "Unavailable" && paused.awsStatus == "paused" && paused.tone == .stopped)
        #expect(paused.explanation?.contains("is paused") == true)
        let resizing = RedshiftClusterStatus(Self.cluster("available, prep-for-resize", availability: "Modifying"))
        #expect(resizing.headline == "Modifying" && resizing.awsStatus == "available, prep-for-resize" && resizing.tone == .changing)
        #expect(RedshiftClusterStatus(Self.cluster("storage-full", availability: "Failed")).tone == .trouble)
        #expect(RedshiftClusterStatus(Self.cluster("incompatible-something-new", availability: nil)).tone == .trouble)
        let rebooting = RedshiftClusterStatus(Self.cluster("rebooting", availability: nil))
        #expect(rebooting.headline == "Rebooting" && rebooting.tone == .changing)
        #expect(RedshiftClusterStatus(Self.cluster("available", availability: "Maintenance")).tone == .changing)
        #expect(RedshiftClusterStatus(Self.cluster("a-status-aws-adds-later", availability: nil)).tone == .changing)
    }

    @Test("A workgroup's status is told in plain words with AWS's word kept: catches MODIFYING shown as available, or an unknown status dropped")
    func workgroupStatus() {
        let available = RedshiftWorkgroupStatus(Self.workgroup())
        #expect(available.headline == "Available" && available.tone == .ready && available.explanation == nil)
        let modifying = RedshiftWorkgroupStatus(Self.workgroup("MODIFYING"))
        #expect(modifying.headline == "Being changed" && modifying.awsStatus == "MODIFYING" && modifying.tone == .changing && modifying.explanation != nil)
        #expect(RedshiftWorkgroupStatus(Self.workgroup("DELETING")).tone == .trouble)
        #expect(RedshiftWorkgroupStatus(Self.workgroup("SOMETHING_NEW")).headline == "Something_new")
    }

    // MARK: What AWS would refuse

    @Test("An available cluster can be paused, resized, rebooted and snapshotted, but not resumed or have a resize cancelled: catches commands offered that AWS refuses")
    func refusalsWhenAvailable() {
        let cluster = Self.cluster()
        #expect(cluster.refusal(of: .pause) == nil && cluster.refusal(of: .resize) == nil && cluster.refusal(of: .reboot) == nil
            && cluster.refusal(of: .createSnapshot) == nil)
        #expect(cluster.refusal(of: .resume) == "“pugshop” isn’t paused.")
        #expect(cluster.refusal(of: .cancelResize) == "“pugshop” isn’t being resized.")
    }

    @Test("A paused cluster can only be resumed, and the other refusals say to resume it first: catches Resize or Reboot offered on a paused cluster")
    func refusalsWhenPaused() {
        let cluster = Self.cluster("paused", availability: "Unavailable")
        #expect(cluster.refusal(of: .resume) == nil)
        #expect(cluster.refusal(of: .pause) == "“pugshop” is already paused.")
        for action in [RedshiftClusterAction.resize, .reboot, .createSnapshot] {
            #expect(cluster.refusal(of: action)?.hasSuffix("AWS says “pugshop” is “paused”. Resume it first.") == true)
        }
        #expect(Self.cluster("pausing", availability: "Unavailable").refusal(of: .resume) == "“pugshop” is still pausing. Resume it once it’s paused.")
    }

    @Test("AWS's own rules for pausing are told before asking: an HSM cluster, or one with automated snapshots off, can't be paused")
    func pauseRules() {
        var hsm = Self.cluster()
        hsm.usesHSM = true
        #expect(hsm.refusal(of: .pause)?.contains("hardware security module") == true)
        var noSnapshots = Self.cluster()
        noSnapshots.automatedSnapshotRetentionDays = 0
        #expect(noSnapshots.refusal(of: .pause)?.contains("automated snapshots are off") == true)
    }

    @Test("A resize can be cancelled only when AWS allows it, and not twice: catches Cancel Resize offered for an elastic resize")
    func cancelResizeRules() {
        var elastic = Self.cluster("resizing", availability: "Modifying")
        elastic.resize = RedshiftAWSCluster.ResizeInfo(type: "ElasticResize", allowsCancel: false)
        #expect(elastic.refusal(of: .cancelResize) == "AWS doesn’t allow this resize of “pugshop” to be cancelled.")
        #expect(elastic.refusal(of: .resize) == "“pugshop” is already being resized.")
        var classic = elastic
        classic.resize = RedshiftAWSCluster.ResizeInfo(type: "ClassicResize", allowsCancel: true)
        #expect(classic.refusal(of: .cancelResize) == nil)
        classic.status = "cancelling-resize"
        #expect(classic.refusal(of: .cancelResize) == "The resize of “pugshop” is already being cancelled.")
    }

    @Test("A workgroup takes capacity changes only while it's available, and a snapshot only while its namespace is: catches changes sent to a workgroup that's busy")
    func workgroupRefusals() {
        #expect(Self.workgroup().refusal(of: .changeCapacity, namespace: nil) == nil)
        #expect(Self.workgroup("MODIFYING").refusal(of: .changeCapacity, namespace: nil) == "AWS changes a workgroup only while it’s available. AWS says “pugshop” is “MODIFYING”.")
        #expect(Self.workgroup().refusal(of: .createSnapshot, namespace: RedshiftAWSNamespace(name: "pugshop-ns")) == nil)
        #expect(Self.workgroup().refusal(of: .createSnapshot, namespace: RedshiftAWSNamespace(name: "pugshop-ns", status: "MODIFYING"))?
            .contains("“pugshop-ns” is “MODIFYING”") == true)
    }

    // MARK: Reviews

    @Test("Pause's review says sessions end and queries stop, compute billing stops while storage is still billed, shows PauseCluster, and is confirmed by typing: catches a pause sent on one click")
    func pauseReview() {
        let review = RedshiftClusterReview.pause(Self.cluster(), region: "us-west-2")
        #expect(review.request == "Action=PauseCluster\nClusterIdentifier=pugshop")
        #expect(review.confirmName == "pugshop" && review.isDisruptive && review.service == "Amazon Redshift" && review.region == "us-west-2")
        #expect(review.interruption.contains("Every session on it ends") && review.interruption.contains("running queries stop"))
        #expect(review.cost?.contains("stops billing its compute") == true && review.cost?.contains("storage and backups are still billed") == true)
        let resume = RedshiftClusterReview.resume(Self.cluster("paused"), region: "us-west-2")
        #expect(resume.request == "Action=ResumeCluster\nClusterIdentifier=pugshop" && resume.confirmName == nil && !resume.isDisruptive)
    }

    @Test("Reboot's review says sessions end and lists the changes waiting for a reboot")
    func rebootReview() {
        var cluster = Self.cluster()
        cluster.pending = RedshiftAWSCluster.PendingChanges(nodeType: "ra3.4xlarge", numberOfNodes: 4)
        let review = RedshiftClusterReview.reboot(cluster, region: "us-west-2")
        #expect(review.request == "Action=RebootCluster\nClusterIdentifier=pugshop" && review.confirmName == "pugshop")
        #expect(review.summary.hasSuffix("Waiting now: node type ra3.4xlarge, 4 nodes.") && review.interruption.contains("Every session on it ends"))
        #expect(RedshiftClusterReview.reboot(Self.cluster(), region: "us-west-2").summary.hasSuffix("are made."))
    }

    @Test("An elastic resize's review says it drops connections briefly and what the new size costs per node-hour, with ResizeCluster's parameters as the client sends them")
    func elasticResizeReview() {
        let review = RedshiftClusterReview.resize(Self.cluster(), to: RedshiftAWSResize(nodeType: "ra3.xlplus", numberOfNodes: 4), region: "us-west-2")
        #expect(review.summary == "An elastic resize changes “pugshop” from 2 ra3.xlplus nodes to 4 ra3.xlplus nodes. It usually takes about 10 minutes.")
        #expect(review.interruption.contains("dropped briefly"))
        #expect(review.cost == "Compute is billed per node-hour, so 4 nodes cost twice what 2 do.")
        #expect(review.request == "Action=ResizeCluster\nClusterIdentifier=pugshop\nNodeType=ra3.xlplus\nClusterType=multi-node\nNumberOfNodes=4")
        #expect(review.confirmName == "pugshop" && review.isDisruptive)
    }

    @Test("A classic resize's review says it may be read-only for longer, makes a single-node cluster for one node, and sends Classic=true")
    func classicResizeReview() {
        let review = RedshiftClusterReview.resize(Self.cluster(), to: RedshiftAWSResize(nodeType: "ra3.xlplus", numberOfNodes: 1, isClassic: true),
                                                  region: "us-west-2")
        #expect(review.summary.hasPrefix("A classic resize copies the data") && review.interruption.contains("read-only"))
        #expect(review.cost == "Compute is billed per node-hour, so 1 node costs half what 2 do.")
        #expect(review.request.hasSuffix("ClusterType=single-node\nNumberOfNodes=1\nClassic=true"))
    }

    @Test("A resize to another node type says rates differ and reserved nodes don't follow, without quoting a price")
    func nodeTypeChangeReview() {
        let review = RedshiftClusterReview.resize(Self.cluster(), to: RedshiftAWSResize(nodeType: "ra3.4xlarge", numberOfNodes: 2), region: "us-west-2")
        #expect(review.cost?.contains("billed at a different rate") == true && review.cost?.contains("Reserved ra3.xlplus nodes") == true)
        #expect(review.cost?.contains("$") == false && review.interruption.contains("read-only"))
    }

    @Test("Node-hour multiples read as words where they're common, and as a number otherwise")
    func multiples() {
        #expect(RedshiftClusterReview.multiple(3, of: 2) == "one and a half times")
        #expect(RedshiftClusterReview.multiple(1, of: 4) == "a quarter of")
        #expect(RedshiftClusterReview.multiple(4, of: 3) == "about 1.33 times")
        #expect(RedshiftClusterReview.multiple(16, of: 4) == "four times")
        #expect(RedshiftClusterReview.multiple(5, of: 2) == "about 2.5 times")
    }

    @Test("A snapshot's review names it and how long it's kept, sends the retention only when one is chosen, and says nothing is interrupted")
    func snapshotReviews() {
        let kept = RedshiftClusterReview.clusterSnapshot(of: Self.cluster(), name: "pugshop-before", retentionDays: 7, region: "us-west-2")
        #expect(kept.request == "Action=CreateClusterSnapshot\nSnapshotIdentifier=pugshop-before\nClusterIdentifier=pugshop\nManualSnapshotRetentionPeriod=7")
        #expect(kept.summary.contains("named “pugshop-before”, kept for 7 days") && kept.interruption.hasPrefix("Nothing is interrupted"))
        let forever = RedshiftClusterReview.clusterSnapshot(of: Self.cluster(), name: "keep", retentionDays: nil, region: "us-west-2")
        #expect(!forever.request.contains("Retention") && forever.summary.contains("kept until it’s deleted"))
        let serverless = RedshiftClusterReview.serverlessSnapshot(of: "pugshop-ns", workgroup: "pugshop", name: "nightly", retentionDays: 3653,
                                                                 region: "us-west-2")
        #expect(serverless.request == #"CreateSnapshot {"namespaceName":"pugshop-ns","snapshotName":"nightly","retentionPeriod":3653}"#)
        #expect(serverless.summary.contains("kept for 3,653 days") && serverless.service == "Redshift Serverless")
    }

    @Test("A capacity change's review sends one UpdateWorkgroup a setting, the maximum first when the new base is above the old maximum, and says what an RPU-hour is without a price")
    func capacityReview() {
        let both = RedshiftClusterReview.capacity(of: Self.workgroup(), base: 32, max: 128, region: "us-west-2")
        #expect(both.request == """
            UpdateWorkgroup {"workgroupName":"pugshop","baseCapacity":32}
            UpdateWorkgroup {"workgroupName":"pugshop","maxCapacity":128}
            """)
        #expect(both.summary.contains("its base capacity from 8 to 32 RPUs and its maximum capacity from 64 to 128 RPUs"))
        #expect(both.isDisruptive && both.interruption.contains("may cancel some running queries"))
        let above = RedshiftClusterReview.capacity(of: Self.workgroup(), base: 128, max: 256, region: "us-west-2")
        #expect(above.request.hasPrefix(#"UpdateWorkgroup {"workgroupName":"pugshop","maxCapacity":256}"#))
        let maxOnly = RedshiftClusterReview.capacity(of: Self.workgroup(), base: 8, max: 512, region: "us-west-2")
        #expect(maxOnly.request == #"UpdateWorkgroup {"workgroupName":"pugshop","maxCapacity":512}"# && !maxOnly.isDisruptive)
        #expect(maxOnly.interruption.contains("usually doesn’t disturb"))
        let cost = both.cost ?? ""
        #expect(cost.contains("RPU-hours") && cost.contains("us-west-2") && cost.contains("only while queries run") && !cost.contains("$"))
    }

    @Test("JSON bodies escape what JSON must")
    func jsonEscaping() {
        #expect(RedshiftClusterReview.json([("a", .text("say \"hi\"\\\n")), ("b", .number(3))]) == #"{"a":"say \"hi\"\\\n","b":3}"#)
    }

    // MARK: The maintenance window

    @Test("The maintenance window is read from AWS's form and told in words in UTC, across days too: catches windows that wrap past midnight or the week")
    func maintenanceWindow() throws {
        let window = try #require(RedshiftMaintenanceWindow("sun:05:00-sun:05:30"))
        #expect(window.startDay == 1 && window.startMinute == 300 && window.endMinute == 330 && window.durationMinutes == 30)
        #expect(window.utcDescription == "Sundays, 05:00–05:30 UTC")
        let across = try #require(RedshiftMaintenanceWindow("sun:23:15-mon:03:15"))
        #expect(across.durationMinutes == 240 && across.utcDescription == "Sundays 23:15 to Mondays 03:15 UTC")
        #expect(RedshiftMaintenanceWindow("sat:23:30-sun:00:30")?.durationMinutes == 60)
        #expect(RedshiftMaintenanceWindow("Wed:07:30-WED:08:00")?.startDay == 4)
        for bad in ["", "funday:05:00-sun:05:30", "sun:25:00-sun:05:30", "sun:05:00", "sun:05-sun:06"] {
            #expect(RedshiftMaintenanceWindow(bad) == nil)
        }
    }

    @Test("The window is told in the Mac's time zone as that week has it, and its next start is found")
    func maintenanceWindowLocal() throws {
        let window = try #require(RedshiftMaintenanceWindow("sun:05:00-sun:05:30"))
        let wednesday = try #require(ISO8601DateFormatter().date(from: "2026-12-09T12:00:00Z"))
        let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))
        #expect(window.description(in: pacific, now: wednesday) == "Saturdays, 21:00–21:30 PST")
        #expect(window.nextStart(after: wednesday) == ISO8601DateFormatter().date(from: "2026-12-13T05:00:00Z"))
    }

    // MARK: Resize choices

    @Test("Resize offers AWS's sizes without the cluster's own, its own node type first, and says which sizes an elastic resize can make: catches an elastic resize offered that AWS refuses")
    func resizeChoices() {
        let options = [
            RedshiftAWSNodeOption(nodeType: "ra3.4xlarge", numberOfNodes: 2), RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 8),
            RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 2), RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 3),
            RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 3), RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 1),
        ]
        let choices = RedshiftResizeChoices(cluster: Self.cluster(), options: options)
        #expect(choices.nodeTypes == ["ra3.xlplus", "ra3.4xlarge"])
        #expect(choices.options(for: "ra3.xlplus").map(\.numberOfNodes) == [1, 3, 8])
        #expect(choices.elastic(nodeType: "ra3.xlplus", count: 3) == .offered)
        #expect(choices.elastic(nodeType: "ra3.xlplus", count: 8).sentence
            == "Only a classic resize can make “pugshop” 8 ra3.xlplus nodes: an elastic resize can make it 1, 3 or 4 nodes.")
        #expect(!choices.elastic(nodeType: "ra3.xlplus", count: 8).isPossible)
        #expect(choices.elastic(nodeType: "ra3.4xlarge", count: 2).isPossible && choices.elastic(nodeType: "ra3.4xlarge", count: 2).sentence != nil)
        #expect(choices.suggested == RedshiftAWSNodeOption(nodeType: "ra3.xlplus", numberOfNodes: 3))
        let noElastic = RedshiftResizeChoices(cluster: Self.cluster(elastic: []), options: options)
        #expect(noElastic.elastic(nodeType: "ra3.xlplus", count: 3).sentence?.contains("AWS lists no sizes") == true)
    }

    // MARK: Capacity and snapshot choices

    @Test("Capacity offers AWS's base capacities for the region and maximums from the base up to AWS's limit, and refuses a maximum below the base")
    func capacityChoices() {
        let oregon = RedshiftCapacityChoices.bases(in: "us-west-2", current: 8)
        #expect(oregon.first == 4 && oregon.last == 1024 && oregon.contains(544))
        let milan = RedshiftCapacityChoices.bases(in: "eu-south-1", current: 8)
        #expect(milan.first == 8 && milan.last == 512)
        #expect(RedshiftCapacityChoices.bases(in: "eu-south-1", current: 1024).last == 1024)
        let maximums = RedshiftCapacityChoices.maximums(base: 32, current: 88)
        #expect(maximums.first == 32 && maximums.last == 5632 && maximums.contains(88) && maximums.contains(128) && maximums == maximums.sorted())
        #expect(Set(maximums).count == maximums.count)
        #expect(RedshiftCapacityChoices.maximumProblem(16, base: 32) == "The maximum can’t be below the base capacity, 32 RPUs.")
        #expect(RedshiftCapacityChoices.maximumProblem(5640, base: 32) == "The maximum can be at most 5,632 RPUs.")
        #expect(RedshiftCapacityChoices.maximumProblem(100, base: 32) == "Make the maximum a multiple of 8 RPUs.")
        #expect(RedshiftCapacityChoices.maximumProblem(64, base: 32) == nil)
        #expect(RedshiftCapacityChoices.baseProblem(12, in: "us-west-2") != nil && RedshiftCapacityChoices.baseProblem(32, in: "us-west-2") == nil)
    }

    @Test("A suggested snapshot name is one AWS takes, whatever the cluster or namespace is called: catches names starting with a digit or holding two hyphens")
    func snapshotNames() throws {
        let date = try #require(ISO8601DateFormatter().date(from: "2026-12-07T04:12:30Z"))
        #expect(RedshiftSnapshotChoices.suggestedName(for: "pugshop", at: date) == "pugshop-2026-12-07-0412")
        #expect(RedshiftSnapshotChoices.suggestedName(for: "PugShop__Prod", at: date) == "pugshop-prod-2026-12-07-0412")
        #expect(RedshiftSnapshotChoices.suggestedName(for: "9lives", at: date) == "snapshot-9lives-2026-12-07-0412")
        #expect(RedshiftSnapshotChoices.suggestedName(for: "", at: date) == "snapshot-2026-12-07-0412")
        for source in ["pugshop", "PugShop__Prod", "9lives", "", "-x-", String(repeating: "a", count: 300)] {
            let name = RedshiftSnapshotChoices.suggestedName(for: source, at: date)
            #expect(RedshiftAWSClient.snapshotNameProblem(name) == nil, "\(name)")
        }
        #expect(RedshiftSnapshotChoices.retentionProblem(0) != nil && RedshiftSnapshotChoices.retentionProblem(3653) == nil
            && RedshiftSnapshotChoices.retentionProblem(3654) != nil)
        #expect(RedshiftSnapshotChoices.retentionTitle(nil) == "Until deleted" && RedshiftSnapshotChoices.retentionTitle(1) == "1 day")
    }

    // MARK: Following a change

    @Test("A pause is followed until AWS says paused, and an early 'available' isn't taken as the end: catches polling that stops before AWS has begun")
    func followPause() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var follow = RedshiftClusterFollow(.pause, started: start)
        let before = follow.isSettled(by: Self.cluster("available"), at: start.addingTimeInterval(5))
        let pausing = follow.isSettled(by: Self.cluster("pausing", availability: "Unavailable"), at: start.addingTimeInterval(15))
        #expect(!before && !pausing && follow.hasSeenItUnderWay)
        let paused = follow.isSettled(by: Self.cluster("paused", availability: "Unavailable"), at: start.addingTimeInterval(400))
        #expect(paused)
        var stale = RedshiftClusterFollow(.pause, started: start)
        let late = stale.isSettled(by: Self.cluster("available"), at: start.addingTimeInterval(61))
        #expect(late)
    }

    @Test("A change is under way in whatever words AWS's free-form status uses, until the cluster is available or AWS says it failed: catches a pause taken as over when AWS says 'modifying', or a failed cluster followed for hours")
    func followByAvailability() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var pause = RedshiftClusterFollow(.pause, started: start)
        let modifying = pause.isSettled(by: Self.cluster("modifying", availability: "Modifying"), at: start.addingTimeInterval(120))
        #expect(!modifying && pause.hasSeenItUnderWay)
        let backAgain = pause.isSettled(by: Self.cluster("available"), at: start.addingTimeInterval(130))
        #expect(backAgain)
        var resume = RedshiftClusterFollow(.resume, started: start)
        let unknown = resume.isSettled(by: Self.cluster("a-status-aws-adds-later", availability: "Unavailable"), at: start.addingTimeInterval(20))
        let resumed = resume.isSettled(by: Self.cluster(), at: start.addingTimeInterval(40))
        #expect(!unknown && resumed)
        var cancel = RedshiftClusterFollow(.cancelResize, started: start)
        let cancelling = cancel.isSettled(by: Self.cluster("cancelling-resize", availability: "Modifying"), at: start.addingTimeInterval(20))
        let cleaning = cancel.isSettled(by: Self.cluster("available, resize-cleanup", availability: "Available"), at: start.addingTimeInterval(40))
        let cancelled = cancel.isSettled(by: Self.cluster(), at: start.addingTimeInterval(60))
        #expect(!cancelling && !cleaning && cancelled)
        for change in [RedshiftClusterFollow.Change.pause, .resume, .reboot, .resize(classic: true), .cancelResize] {
            var follow = RedshiftClusterFollow(change, started: start)
            let failed = follow.isSettled(by: Self.cluster("hardware-failure", availability: "Failed"), at: start.addingTimeInterval(5))
            #expect(failed, "\(change)")
        }
        var capacity = RedshiftClusterFollow(.capacity(base: 32, max: nil), started: start)
        let byFailedCluster = capacity.isSettled(by: Self.cluster("hardware-failure", availability: "Failed"), at: start.addingTimeInterval(5))
        #expect(!byFailedCluster)
    }

    @Test("A reboot or resize settles only once AWS has described it under way, or after a minute: catches a reboot shown done before it started")
    func followRebootAndResize() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var reboot = RedshiftClusterFollow(.reboot, started: start)
        let early = reboot.isSettled(by: Self.cluster(), at: start.addingTimeInterval(10))
        let rebooting = reboot.isSettled(by: Self.cluster("rebooting", availability: "Modifying"), at: start.addingTimeInterval(20))
        let back = reboot.isSettled(by: Self.cluster(), at: start.addingTimeInterval(30))
        #expect(!early && !rebooting && back)
        var resize = RedshiftClusterFollow(.resize(classic: false), started: start)
        var resizing = Self.cluster("resizing", availability: "Modifying")
        resizing.resize = RedshiftAWSCluster.ResizeInfo(type: "ElasticResize", allowsCancel: false)
        let underWay = resize.isSettled(by: resizing, resize: RedshiftAWSResizeProgress(status: "IN_PROGRESS"), at: start.addingTimeInterval(20))
        let stillCopying = resize.isSettled(by: Self.cluster(), resize: RedshiftAWSResizeProgress(status: "IN_PROGRESS"), at: start.addingTimeInterval(200))
        let done = resize.isSettled(by: Self.cluster(nodes: 4), resize: RedshiftAWSResizeProgress(status: "SUCCEEDED"), at: start.addingTimeInterval(600))
        #expect(!underWay && !stillCopying && done)
    }

    @Test("A capacity change settles when the workgroup is available with the new values, and a snapshot when it's no longer being made")
    func followCapacityAndSnapshots() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var capacity = RedshiftClusterFollow(.capacity(base: 32, max: nil), started: start)
        let modifying = capacity.isSettled(by: Self.workgroup("MODIFYING", base: 32), at: start.addingTimeInterval(10))
        let oldValue = capacity.isSettled(by: Self.workgroup("AVAILABLE", base: 8), at: start.addingTimeInterval(20))
        let changed = capacity.isSettled(by: Self.workgroup("AVAILABLE", base: 32), at: start.addingTimeInterval(30))
        let byCluster = capacity.isSettled(by: Self.cluster(), at: start.addingTimeInterval(30))
        #expect(!modifying && !oldValue && changed && !byCluster)
        let snapshot = RedshiftClusterFollow(.snapshot("nightly"), started: start)
        #expect(!snapshot.isSettled(bySnapshotStatus: "creating") && !snapshot.isSettled(bySnapshotStatus: "CREATING")
            && !snapshot.isSettled(bySnapshotStatus: nil))
        #expect(snapshot.isSettled(bySnapshotStatus: "available") && snapshot.isSettled(bySnapshotStatus: "FAILED"))
    }

    @Test("Following asks AWS gently, more slowly as a change goes on, and gives up after a limit")
    func followPace() {
        let pause = RedshiftClusterFollow(.pause)
        #expect(pause.interval(after: 0) == .seconds(10) && pause.interval(after: 300) == .seconds(20) && pause.interval(after: 900) == .seconds(30))
        let classic = RedshiftClusterFollow(.resize(classic: true))
        #expect(classic.interval(after: 0) == .seconds(60) && classic.interval(after: 3600) == .seconds(120) && classic.limit == 24 * 3600)
        #expect(RedshiftClusterFollow(.capacity(base: nil, max: 64)).interval(after: 0) == .seconds(10))
        #expect(RedshiftClusterFollow(.reboot).limit == 20 * 60 && RedshiftClusterFollow(.resume).title == "Resuming…")
    }
}
