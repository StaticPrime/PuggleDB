import Foundation

/// What a restore doesn't carry to the new table, read from the source: a restored table gets the source's keys,
/// indexes, items, billing and encryption, but none of its time to live, tags, stream, deletion protection,
/// point-in-time recovery, table class, Contributor Insights, auto scaling, resource policy, IAM policies, Amazon
/// CloudWatch alarms or Amazon Kinesis Data Streams destination. Each entry says what the source has; those PuggleDB
/// can set on the new table (`canReapply`) it sets with `reapply(_:to:client:)` once the restore is done.
public struct DynamoDBRestoreChecklist: Hashable, Sendable {
    /// One setting a restore leaves behind.
    public enum Setting: String, Hashable, Sendable, Codable, CaseIterable {
        case timeToLive
        case tags
        case stream
        case deletionProtection
        case pointInTimeRecovery
        case tableClass
        case contributorInsights
        case autoScaling
        case resourcePolicy
        case iamPolicies
        case alarms
        case kinesisDestination

        /// The checklist's name for it.
        public var title: String {
            switch self {
            case .timeToLive: "Time to live"
            case .tags: "Tags"
            case .stream: "DynamoDB Streams"
            case .deletionProtection: "Deletion protection"
            case .pointInTimeRecovery: "Point-in-time recovery"
            case .tableClass: "Table class"
            case .contributorInsights: "Contributor Insights"
            case .autoScaling: "Auto scaling"
            case .resourcePolicy: "Resource-based policy"
            case .iamPolicies: "IAM policies"
            case .alarms: "Amazon CloudWatch alarms"
            case .kinesisDestination: "Amazon Kinesis Data Streams destination"
            }
        }
    }

    /// A tag of the source table.
    public struct Tag: Hashable, Sendable {
        public var key: String
        public var value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    /// What reapplying a setting sets.
    enum Reapply: Hashable, Sendable {
        case timeToLive(attribute: String)
        case tags([Tag])
        case stream(viewType: String)
        case deletionProtection
        case pointInTimeRecovery(days: Int?)
        case tableClass(String)
        case contributorInsights
    }

    /// One line of the checklist.
    public struct Entry: Hashable, Sendable, Identifiable {
        public var setting: Setting
        /// What the source has, in a few words: "On, attribute “expiresAt”", "3 tags", "Off", "Couldn’t read: …".
        public var source: String
        /// Whether there's something to set up on the new table.
        public var needsAttention: Bool
        var reapply: Reapply?

        init(_ setting: Setting, _ source: String, needsAttention: Bool, reapply: Reapply? = nil) {
            self.setting = setting
            self.source = source
            self.needsAttention = needsAttention
            self.reapply = reapply
        }

        public var id: Setting { setting }

        /// Whether PuggleDB can set it on the new table.
        public var canReapply: Bool { reapply != nil }
    }

    public var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    /// The entries PuggleDB can set on the new table.
    public var reappliable: [Entry] { entries.filter(\.canReapply) }

    // MARK: Reading the source

    /// Reads the source table's settings. `table` is the source as DescribeTable last described it (nil when it's
    /// gone, as after a restore from the backup of a deleted table); `backup` what DescribeBackup told of it. A setting
    /// that can't be read says why, and the rest are read regardless.
    public static func read(sourceTable tableName: String, table: DynamoDBTableDescription?, backup: DynamoDBBackupDescription? = nil,
                            client: DynamoDBClient) async -> DynamoDBRestoreChecklist {
        var entries: [Entry] = []
        let tableJSON = table.flatMap { try? DynamoDBWire.object($0.raw, operation: DynamoDBDescribeTableRequest.operation) }
        let exists = table != nil
        let gone = "The source table isn’t there to read."

        // Time to live.
        if exists {
            do {
                let reply = try await client.send(DynamoDBChecklistCalls.DescribeTimeToLive(tableName: tableName))
                let ttl = reply.wireMember("TimeToLiveDescription")
                let status = ttl?.wireMember("TimeToLiveStatus")?.wireString ?? "DISABLED"
                if ["ENABLED", "ENABLING"].contains(status), let attribute = ttl?.wireMember("AttributeName")?.wireString {
                    entries.append(Entry(.timeToLive, "On, attribute “\(attribute)”", needsAttention: true, reapply: .timeToLive(attribute: attribute)))
                } else {
                    entries.append(Entry(.timeToLive, "Off", needsAttention: false))
                }
            } catch {
                entries.append(Entry(.timeToLive, unread(error), needsAttention: true))
            }
        } else if let attribute = backup?.timeToLiveAttribute {
            entries.append(Entry(.timeToLive, "On when backed up, attribute “\(attribute)”", needsAttention: true,
                                 reapply: .timeToLive(attribute: attribute)))
        } else {
            entries.append(Entry(.timeToLive, backup == nil ? gone : "Off when backed up", needsAttention: false))
        }

        // Tags.
        if exists, let arn = table?.tableARN {
            do {
                var tags: [Tag] = []
                var token: String?
                repeat {
                    let reply = try await client.send(DynamoDBChecklistCalls.ListTags(resourceARN: arn, nextToken: token))
                    tags += (reply.wireMember("Tags")?.wireArray ?? []).compactMap { entry in
                        entry.wireMember("Key")?.wireString.map { Tag(key: $0, value: entry.wireMember("Value")?.wireString ?? "") }
                    }
                    token = reply.wireMember("NextToken")?.wireString
                } while token != nil
                entries.append(tags.isEmpty ? Entry(.tags, "None", needsAttention: false)
                                            : Entry(.tags, tags.count == 1 ? "1 tag" : "\(tags.count) tags", needsAttention: true, reapply: .tags(tags)))
            } catch {
                entries.append(Entry(.tags, unread(error), needsAttention: true))
            }
        } else {
            entries.append(Entry(.tags, gone, needsAttention: false))
        }

        // The stream.
        let stream = tableJSON?.wireMember("StreamSpecification")
        if exists {
            if stream?.wireMember("StreamEnabled")?.wireBool == true, let view = stream?.wireMember("StreamViewType")?.wireString {
                entries.append(Entry(.stream, "On, \(view)", needsAttention: true, reapply: .stream(viewType: view)))
            } else {
                entries.append(Entry(.stream, "Off", needsAttention: false))
            }
        } else if let view = backup?.streamViewType {
            entries.append(Entry(.stream, "On when backed up, \(view)", needsAttention: true, reapply: .stream(viewType: view)))
        } else {
            entries.append(Entry(.stream, backup == nil ? gone : "Off when backed up", needsAttention: false))
        }

        // Deletion protection.
        if let table {
            entries.append(table.deletionProtectionEnabled ? Entry(.deletionProtection, "On", needsAttention: true, reapply: .deletionProtection)
                                                           : Entry(.deletionProtection, "Off", needsAttention: false))
        } else {
            entries.append(Entry(.deletionProtection, gone, needsAttention: false))
        }

        // Point-in-time recovery.
        if exists {
            do {
                let backups = try await client.send(DynamoDBDescribeContinuousBackupsRequest(tableName: tableName))
                if backups.isEnabled || backups.pointInTimeRecoveryStatus == "ENABLING" {
                    let days = backups.recoveryPeriodInDays
                    entries.append(Entry(.pointInTimeRecovery, "On" + (days.map { ", \($0) days" } ?? ""), needsAttention: true,
                                         reapply: .pointInTimeRecovery(days: days)))
                } else {
                    entries.append(Entry(.pointInTimeRecovery, "Off", needsAttention: false))
                }
            } catch {
                entries.append(Entry(.pointInTimeRecovery, unread(error), needsAttention: true))
            }
        } else {
            entries.append(Entry(.pointInTimeRecovery, gone, needsAttention: false))
        }

        // The table class: a restore always makes a Standard table.
        let tableClass = tableJSON?.wireMember("TableClassSummary")?.wireMember("TableClass")?.wireString ?? "STANDARD"
        if exists, tableClass != "STANDARD" {
            entries.append(Entry(.tableClass, tableClass, needsAttention: true, reapply: .tableClass(tableClass)))
        } else {
            entries.append(Entry(.tableClass, exists ? "STANDARD" : gone, needsAttention: false))
        }

        // Contributor Insights.
        if exists {
            do {
                let reply = try await client.send(DynamoDBChecklistCalls.DescribeContributorInsights(tableName: tableName))
                let status = reply.wireMember("ContributorInsightsStatus")?.wireString ?? "DISABLED"
                entries.append(["ENABLED", "ENABLING"].contains(status)
                    ? Entry(.contributorInsights, "On for the table", needsAttention: true, reapply: .contributorInsights)
                    : Entry(.contributorInsights, "Off", needsAttention: false))
            } catch {
                entries.append(Entry(.contributorInsights, unread(error), needsAttention: true))
            }
        } else {
            entries.append(Entry(.contributorInsights, gone, needsAttention: false))
        }

        // Auto scaling, only for provisioned capacity.
        let provisioned = (table?.billingMode ?? backup?.billingMode) == "PROVISIONED"
            || (table?.billingMode == nil && (table?.provisionedThroughput?.readCapacityUnits ?? 0) > 0)
        entries.append(Entry(.autoScaling, provisioned ? "Check Application Auto Scaling for the source’s settings" : "On-demand capacity",
                             needsAttention: provisioned))

        // The resource-based policy names the source table, so it's for the person to write again.
        if exists, let arn = table?.tableARN {
            do {
                let reply = try await client.send(DynamoDBChecklistCalls.GetResourcePolicy(resourceARN: arn))
                let hasPolicy = !(reply.wireMember("Policy")?.wireString ?? "").isEmpty
                entries.append(Entry(.resourcePolicy, hasPolicy ? "Has one, which names the source table" : "None", needsAttention: hasPolicy))
            } catch let error as DynamoDBError where error.code == "PolicyNotFoundException" || error.isNotFound {
                entries.append(Entry(.resourcePolicy, "None", needsAttention: false))
            } catch {
                entries.append(Entry(.resourcePolicy, unread(error), needsAttention: true))
            }
        } else {
            entries.append(Entry(.resourcePolicy, gone, needsAttention: false))
        }

        entries.append(Entry(.iamPolicies, "Policies that name the source table’s ARN don’t cover the new table", needsAttention: true))
        entries.append(Entry(.alarms, "Alarms on the source table’s metrics don’t watch the new table", needsAttention: true))

        // Amazon Kinesis Data Streams.
        if exists {
            do {
                let reply = try await client.send(DynamoDBChecklistCalls.DescribeKinesisDestination(tableName: tableName))
                let active = (reply.wireMember("KinesisDataStreamDestinations")?.wireArray ?? []).filter {
                    ["ACTIVE", "ENABLING", "UPDATING"].contains($0.wireMember("DestinationStatus")?.wireString ?? "")
                }
                entries.append(active.isEmpty ? Entry(.kinesisDestination, "None", needsAttention: false)
                                              : Entry(.kinesisDestination, active.count == 1 ? "1 stream" : "\(active.count) streams",
                                                      needsAttention: true))
            } catch {
                entries.append(Entry(.kinesisDestination, unread(error), needsAttention: true))
            }
        } else {
            entries.append(Entry(.kinesisDestination, gone, needsAttention: false))
        }
        return DynamoDBRestoreChecklist(entries: entries)
    }

    /// "Couldn’t read: …" with the error's sentence.
    private static func unread(_ error: any Error) -> String {
        "Couldn’t read: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }

    // MARK: Setting them again

    /// Sets the chosen settings on the restored table, which must be ACTIVE, one at a time, waiting for the table
    /// after each change. Returns what happened to each: nil when it was set, else why not, in AWS's words.
    public func reapply(_ settings: Set<Setting>, to tableName: String, client: DynamoDBClient, waiter: DynamoDBStatusWaiter? = nil,
                        progress: @escaping @Sendable (String) async -> Void = { _ in }) async -> [Setting: String?] {
        let waiter = waiter ?? DynamoDBStatusWaiter(client: client)
        var results: [Setting: String?] = [:]
        var tableARN: String?
        for entry in entries where settings.contains(entry.setting) {
            guard let reapply = entry.reapply else { continue }
            await progress("Setting \(entry.setting.title.lowercased()) on “\(tableName)”…")
            do {
                switch reapply {
                case .timeToLive(let attribute):
                    _ = try await client.send(DynamoDBChecklistCalls.UpdateTimeToLive(tableName: tableName, attributeName: attribute))
                case .tags(let tags):
                    if tableARN == nil { tableARN = try await client.send(DynamoDBDescribeTableRequest(tableName: tableName)).tableARN }
                    guard let arn = tableARN else { throw DynamoDBError(code: DynamoDBError.ownPrefix + "NoARN", message: "The new table has no ARN.") }
                    for start in stride(from: 0, to: tags.count, by: 50) {
                        _ = try await client.send(DynamoDBChecklistCalls.TagResource(resourceARN: arn, tags: Array(tags[start..<min(start + 50, tags.count)])))
                    }
                case .stream(let viewType):
                    var stream = DynamoDBWireObject()
                    stream.set("StreamEnabled", true)
                    stream.set("StreamViewType", viewType)
                    _ = try await client.send(DynamoDBChecklistCalls.UpdateTable(tableName: tableName, member: "StreamSpecification", value: stream.json))
                    try await waiter.tableReady(tableName)
                case .deletionProtection:
                    _ = try await client.send(DynamoDBChecklistCalls.UpdateTable(tableName: tableName, member: "DeletionProtectionEnabled", value: .bool(true)))
                    try await waiter.tableReady(tableName)
                case .pointInTimeRecovery(let days):
                    _ = try await client.send(DynamoDBUpdateContinuousBackupsRequest(tableName: tableName, isEnabled: true, recoveryPeriodInDays: days))
                case .tableClass(let tableClass):
                    _ = try await client.send(DynamoDBChecklistCalls.UpdateTable(tableName: tableName, member: "TableClass", value: .string(tableClass)))
                    try await waiter.tableReady(tableName)
                case .contributorInsights:
                    _ = try await client.send(DynamoDBChecklistCalls.UpdateContributorInsights(tableName: tableName))
                }
                results[entry.setting] = .some(nil)
            } catch is CancellationError {
                results[entry.setting] = .some("Stopped before it was set.")
                break
            } catch {
                results[entry.setting] = .some((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
        return results
    }
}

// MARK: The calls

/// A call the checklist makes: its members, and its reply as JSON.
protocol DynamoDBChecklistCall: DynamoDBRequest where Response == RelationalJSONValue {
    static var changes: Bool { get }
    var members: DynamoDBWireObject { get }
}

extension DynamoDBChecklistCall {
    var isWrite: Bool { Self.changes }

    func body() throws -> Data { members.data }

    static func response(from data: Data) throws -> RelationalJSONValue {
        try DynamoDBWire.object(data, operation: operation)
    }
}

/// The calls the checklist reads and sets the source's settings with. (The tables area has its own, fuller requests
/// for these settings.)
enum DynamoDBChecklistCalls {
    struct DescribeTimeToLive: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "DescribeTimeToLive"
        static let changes = false
        var tableName: String
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("TableName", tableName)
            return object
        }
    }

    struct UpdateTimeToLive: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "UpdateTimeToLive"
        static let changes = true
        var tableName: String
        var attributeName: String
        var members: DynamoDBWireObject {
            var specification = DynamoDBWireObject()
            specification.set("Enabled", true)
            specification.set("AttributeName", attributeName)
            var object = DynamoDBWireObject()
            object.set("TableName", tableName)
            object.set("TimeToLiveSpecification", specification.json)
            return object
        }
    }

    struct ListTags: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "ListTagsOfResource"
        static let changes = false
        var resourceARN: String
        var nextToken: String?
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("ResourceArn", resourceARN)
            object.set("NextToken", nextToken)
            return object
        }
    }

    struct TagResource: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "TagResource"
        static let changes = true
        var resourceARN: String
        var tags: [DynamoDBRestoreChecklist.Tag]
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("ResourceArn", resourceARN)
            object.set("Tags", RelationalJSONValue.array(tags.map { tag in
                var entry = DynamoDBWireObject()
                entry.set("Key", tag.key)
                entry.set("Value", tag.value)
                return entry.json
            }))
            return object
        }
    }

    struct UpdateTable: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "UpdateTable"
        static let changes = true
        var tableName: String
        var member: String
        var value: RelationalJSONValue
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("TableName", tableName)
            object.set(member, value)
            return object
        }
    }

    struct DescribeContributorInsights: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "DescribeContributorInsights"
        static let changes = false
        var tableName: String
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("TableName", tableName)
            return object
        }
    }

    struct UpdateContributorInsights: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "UpdateContributorInsights"
        static let changes = true
        var tableName: String
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("TableName", tableName)
            object.set("ContributorInsightsAction", "ENABLE")
            return object
        }
    }

    struct GetResourcePolicy: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "GetResourcePolicy"
        static let changes = false
        var resourceARN: String
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("ResourceArn", resourceARN)
            return object
        }
    }

    struct DescribeKinesisDestination: DynamoDBChecklistCall {
        static let service = DynamoDBService.dynamoDB
        static let operation = "DescribeKinesisStreamingDestination"
        static let changes = false
        var tableName: String
        var members: DynamoDBWireObject {
            var object = DynamoDBWireObject()
            object.set("TableName", tableName)
            return object
        }
    }
}
