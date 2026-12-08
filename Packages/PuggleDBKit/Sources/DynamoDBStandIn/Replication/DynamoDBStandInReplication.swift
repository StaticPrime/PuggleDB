import AuroraStandIn
import Foundation
import os

/// Rule area A3, replication and capacity: the metrics DynamoDB sends Amazon CloudWatch and the CloudWatch API that
/// reads them, Application Auto Scaling and replica auto scaling, global table replicas (version 2019.11.21) and their
/// replication, Kinesis Data Streams destinations, and Contributor Insights, none of which DynamoDB local has.
///
/// Hooks it fills, one line each in the front's files: `DynamoDBStandInRouter.owned` (`operations`) and `.services`
/// (`services`), `DynamoDBStandInFront.requestFilters` (`beforeRequest`), `.observers` (`afterRequest`), `.settlers`
/// (`settle`), `.controls` (`controls`), `DynamoDBStandInOverlay.decorators` (`decorate`), and the rule table
/// (`DynamoDBStandInRules.replicationRules`).
package enum DynamoDBStandInReplication {
    /// Every DynamoDB operation the area answers, by X-Amz-Target.
    package static let operations: [String: DynamoDBStandInOperation] = DynamoDBStandInReplicaAutoScaling.operations
        .merging(DynamoDBStandInKinesisDestinations.operations) { first, _ in first }
        .merging(DynamoDBStandInContributorInsights.operations) { first, _ in first }

    /// The other services the area answers, by signing name.
    package static let services: [String: DynamoDBStandInServiceHandler] = [
        "monitoring": { call in await DynamoDBStandInCloudWatch.answer(call) },
        "application-autoscaling": { call in await DynamoDBStandInAutoScaling.answer(call) },
        "kinesis": { call in await DynamoDBStandInKinesis.answer(call) },
    ]

    /// The request filter: notes when a request reached the front, for its latency, carries the account's global
    /// tables' outstanding changes, reads the items a write to a table with a Kinesis destination is about to change,
    /// and answers UpdateTable's replica updates.
    package static let beforeRequest: DynamoDBStandInRequestFilter = { call in
        DynamoDBStandInMetrics.started(call)
        await DynamoDBStandInGlobalTables.catchUp(call)
        await DynamoDBStandInKinesisDestinations.sweep(account: call.account, region: call.region, front: call.front)
        await DynamoDBStandInKinesisDestinations.capture(call)
        return try await DynamoDBStandInGlobalTables.filter(&call)
    }

    /// The observer: records the metrics a request makes, keeps a global table's replicas in step, writes a Kinesis
    /// destination's change records and counts Contributor Insights' keys.
    package static let afterRequest: DynamoDBStandInObserver = { call, status, body in
        await DynamoDBStandInMetrics.record(call, status: status, body: body)
        await DynamoDBStandInGlobalTables.observe(call, status: status)
        await DynamoDBStandInKinesisDestinations.emit(call, status: status)
        DynamoDBStandInContributorInsights.count(call, status: status, body: body)
    }

    /// The decorator: a global table's replicas in every region.
    package static let decorate: DynamoDBStandInDecorator = DynamoDBStandInGlobalTables.decorate

    /// The settler: every replica, Kinesis destination and Contributor Insights change ends now, and the replicas catch
    /// up.
    package static let settle: DynamoDBStandInSettler = { front, scope in
        await DynamoDBStandInGlobalTables.settle(front, scope: scope)
        DynamoDBStandInKinesisDestinations.settle(front, scope: scope)
        // Time to Live's deletes are found for every table: finding them changes no table's status.
        await DynamoDBStandInKinesisDestinations.sweep(account: nil, region: nil, front: front)
        DynamoDBStandInContributorInsights.settle(front, scope: scope)
    }

    /// The control commands the area adds: `POST autoscale` and `POST replicate`.
    package static let controls: [String: DynamoDBStandInControl] = [
        "POST autoscale": { front, request in await DynamoDBStandInAutoScaling.control(front, request) },
        "POST replicate": { front, request in await DynamoDBStandInReplicator.control(front, request) },
    ]
}

/// What rule area A3 keeps for the run, behind one lock: the metrics recorded, Application Auto Scaling's targets,
/// policies and activities, global tables and the replicator's echoes, the fake Kinesis's streams, Kinesis
/// destinations, and Contributor Insights with their counts.
package final class DynamoDBStandInReplicationState: DynamoDBStandInAreaState {
    /// Everything the area keeps, changed only under the lock.
    package struct Storage: Sendable {
        /// Datapoints by metric and the minute they fell in (seconds since 1970).
        package var metrics: [DynamoDBStandInMetrics.Key: [Int64: DynamoDBStandInMetrics.Stats]] = [:]
        /// When each request still being answered reached the front, by request ID.
        package var started: [String: ContinuousClock.Instant] = [:]
        /// Application Auto Scaling's scalable targets.
        package var targets: [DynamoDBStandInAutoScaling.TargetKey: DynamoDBStandInAutoScaling.Target] = [:]
        /// Application Auto Scaling's scaling policies, by target and name.
        package var policies: [DynamoDBStandInAutoScaling.PolicyKey: DynamoDBStandInAutoScaling.Policy] = [:]
        /// Application Auto Scaling's scaling activities, oldest first.
        package var activities: [DynamoDBStandInAutoScaling.Activity] = []
        /// Global tables, by account and table name.
        package var globals: [DynamoDBStandInGlobalTables.Key: DynamoDBStandInGlobalTables.Global] = [:]
        /// The replicator's own writes of the last 30 seconds, and when each was made.
        package var echoes: [DynamoDBStandInReplicator.Echo: Date] = [:]
        /// The eventually consistent global tables with writes the replicator hasn't carried yet.
        package var pending: Set<DynamoDBStandInGlobalTables.Key> = []
        /// The fake Kinesis's streams.
        package var kinesisStreams: [DynamoDBStandInKinesis.Key: DynamoDBStandInKinesis.Stream] = [:]
        /// The accounts and regions ("<account> <region>") puggledb-changes was made in.
        package var kinesisSeeded: Set<String> = []
        /// Each table's Kinesis destinations, in the order they were added.
        package var destinations: [DynamoDBStandInProtection.TableKey: [DynamoDBStandInKinesisDestinations.Destination]] = [:]
        /// The items each write still being answered is about to change, by request ID.
        package var captures: [String: [DynamoDBStandInKinesisDestinations.Capture]] = [:]
        /// The streaming tables each PartiQL write still being answered writes, as they were before it, by request ID.
        package var partiQLSnapshots: [String: [DynamoDBStandInKinesisDestinations.Snapshot]] = [:]
        /// Each streaming table's Time to Live setting and items as last read, to find the items Time to Live deleted.
        package var ttlSnapshots: [DynamoDBStandInProtection.TableKey: DynamoDBStandInKinesisDestinations.Snapshot] = [:]
        /// The tables being looked at for Time to Live deletes now.
        package var sweeping: Set<DynamoDBStandInProtection.TableKey> = []
        /// Contributor Insights, by table or index.
        package var insights: [DynamoDBStandInContributorInsights.Key: DynamoDBStandInContributorInsights.Insight] = [:]
        /// What each Contributor Insights rule counted, by the minute and the contributor's keys.
        package var insightCounts: [DynamoDBStandInContributorInsights.RuleKey: [Int64: [[String]: DynamoDBStandInMetrics.Stats]]] = [:]
    }

    /// What keeps global tables' replicas in step.
    package let replicator = DynamoDBStandInReplicator()

    private let storage = OSAllocatedUnfairLock(initialState: Storage())
    private let clock = OSAllocatedUnfairLock<@Sendable () -> Date>(initialState: { Date() })

    package required init() {}

    /// Reads or changes what the area keeps.
    package func withStorage<Result: Sendable>(_ body: @Sendable (inout Storage) throws -> Result) rethrows -> Result {
        try storage.withLock(body)
    }

    /// The area's clock: the time now, unless a test set another clock.
    package var now: Date { clock.withLock { $0 }() }

    /// Sets the clock tests use instead of the time now.
    package func setClock(_ now: @escaping @Sendable () -> Date) {
        clock.withLock { $0 = now }
    }
}

extension DynamoDBStandInFront {
    /// Rule area A3's state.
    package var replication: DynamoDBStandInReplicationState {
        state(DynamoDBStandInReplicationState.self)
    }
}

extension DynamoDBStandInRules {
    /// Rule area A3's rules, file by file.
    package static let replicationRules: [DynamoDBStandInRule] = DynamoDBStandInMetrics.rules + DynamoDBStandInCloudWatch.rules
        + DynamoDBStandInAutoScaling.rules + DynamoDBStandInReplicaAutoScaling.rules + DynamoDBStandInGlobalTables.rules
        + DynamoDBStandInReplicator.rules + DynamoDBStandInKinesis.rules + DynamoDBStandInKinesisDestinations.rules + DynamoDBStandInContributorInsights.rules
}
