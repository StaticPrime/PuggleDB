import Foundation

/// Redshift Serverless: workgroups and their capacity, namespaces, and snapshots. Each action is one Redshift
/// Serverless call (JSON 1.1); those that change something are tried again only when AWS throttled them. None of them
/// runs a query, so none is billed as the workgroup's compute.
extension RedshiftAWSClient {
    /// Every workgroup in the region the keys may see (`ListWorkgroups`, a page at a time).
    public func workgroups() async throws -> [RedshiftAWSWorkgroup] {
        try await serverlessList("ListWorkgroups", list: "workgroups").compactMap(RedshiftAWSWorkgroup.init)
    }

    /// One workgroup by its name (`GetWorkgroup`). Throws `AWSServiceError` ("There's no Redshift Serverless workgroup
    /// “x” in us-east-1…") when it isn't in the region.
    public func workgroup(_ name: String) async throws -> RedshiftAWSWorkgroup {
        let name = try checkedName(name, of: "workgroup", for: "GetWorkgroup")
        return try workgroup(in: try await serverless("GetWorkgroup", ["workgroupName": .string(name)], resource: name), action: "GetWorkgroup")
    }

    /// Sets a workgroup's base capacity (`UpdateWorkgroup`), in RPUs: what each query starts with. AWS warns that the
    /// change may cancel some running queries.
    public func setBaseCapacity(of workgroup: String, to capacity: Int) async throws -> RedshiftAWSWorkgroup {
        try await updateWorkgroup(workgroup, ["baseCapacity": .int(capacity)])
    }

    /// Sets the most a workgroup scales to (`UpdateWorkgroup`), in RPUs. Below the base capacity, AWS lowers the
    /// capacity at once, which can slow what's running.
    public func setMaxCapacity(of workgroup: String, to capacity: Int) async throws -> RedshiftAWSWorkgroup {
        try await updateWorkgroup(workgroup, ["maxCapacity": .int(capacity)])
    }

    /// Sets a workgroup's base and maximum capacity, sending only those that differ from `workgroup`'s. AWS takes one
    /// setting per `UpdateWorkgroup`, so both take two requests: the maximum first when the new base is above the old
    /// maximum, else the base first, and the second once AWS says the workgroup is available again (asked every
    /// `pollInterval`, for up to `timeout`). Returns the workgroup as AWS last described it.
    public func setCapacity(of workgroup: RedshiftAWSWorkgroup, base: Int?, max: Int?, pollInterval: Duration = .seconds(5),
                            timeout: Duration = .seconds(600)) async throws -> RedshiftAWSWorkgroup {
        let base = base == workgroup.baseCapacity ? nil : base
        let max = max == workgroup.maxCapacity ? nil : max
        var changes: [(String, Int)] = []
        if let base { changes.append(("baseCapacity", base)) }
        if let max {
            let raisesBaseAboveMax = base.map { newBase in workgroup.maxCapacity.map { newBase > $0 } ?? false } ?? false
            changes.insert(("maxCapacity", max), at: raisesBaseAboveMax ? 0 : changes.count)
        }
        var latest = workgroup
        for (index, change) in changes.enumerated() {
            if index > 0, !latest.isAvailable {
                latest = try await waitUntilAvailable(workgroup.name, pollInterval: pollInterval, timeout: timeout)
            }
            latest = try await updateWorkgroup(workgroup.name, [change.0: .int(change.1)])
        }
        return latest
    }

    /// The base capacities AWS takes for a workgroup in `region`, in RPUs: 8 to 512 in steps of 8, with 4 below them
    /// in the regions that offer it and 544 to 1024 in steps of 32 above them in the regions that allow more. (AWS's
    /// lists of those regions, from the Amazon Redshift Management Guide's "Capacity" page.)
    public static func baseCapacityChoices(in region: String) -> [Int] {
        let region = AWSRegion.named(region).code
        var choices = Array(stride(from: 8, through: 512, by: 8))
        if smallestCapacityRegions.contains(region) { choices.insert(4, at: 0) }
        if largestCapacityRegions.contains(region) { choices += Array(stride(from: 544, through: 1024, by: 32)) }
        return choices
    }

    /// The most RPUs a workgroup's maximum capacity can be.
    public static let maxCapacityLimit = 5632

    /// Regions whose workgroups can have a base capacity of 4 RPUs.
    static let smallestCapacityRegions: Set<String> = ["us-east-1", "us-east-2", "us-west-1", "us-west-2", "ap-south-1", "ap-southeast-1",
                                                       "ap-southeast-2", "ap-northeast-1", "eu-west-1", "eu-north-1"]
    /// Regions whose workgroups can have a base capacity above 512 RPUs.
    static let largestCapacityRegions: Set<String> = ["us-east-1", "us-east-2", "us-west-2", "eu-west-1", "eu-central-1"]

    // MARK: Namespaces

    /// Every namespace in the region the keys may see (`ListNamespaces`, a page at a time).
    public func namespaces() async throws -> [RedshiftAWSNamespace] {
        try await serverlessList("ListNamespaces", list: "namespaces").compactMap(RedshiftAWSNamespace.init)
    }

    /// One namespace by its name (`GetNamespace`).
    public func namespace(_ name: String) async throws -> RedshiftAWSNamespace {
        let name = try checkedName(name, of: "namespace", for: "GetNamespace")
        let reply = try await serverless("GetNamespace", ["namespaceName": .string(name)], resource: name)
        guard let namespace = reply.object("namespace").flatMap(RedshiftAWSNamespace.init) else {
            throw AWSServiceError.unreadableReply(action: "redshift-serverless:GetNamespace", status: 200, region: region)
        }
        return namespace
    }

    // MARK: Snapshots

    /// A namespace's snapshots (`ListSnapshots`, a page at a time), newest first.
    public func serverlessSnapshots(of namespace: String) async throws -> [RedshiftAWSServerlessSnapshot] {
        let namespace = try checkedName(namespace, of: "namespace", for: "ListSnapshots")
        let snapshots = try await serverlessList("ListSnapshots", list: "snapshots", ["namespaceName": .string(namespace)], resource: namespace)
            .compactMap(RedshiftAWSServerlessSnapshot.init)
        return snapshots.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    /// Takes a snapshot of a namespace (`CreateSnapshot`), kept `retentionDays` (nil for as long as it's there). AWS
    /// takes it only while the namespace is available and has a workgroup. Returns it as AWS describes it then.
    public func createServerlessSnapshot(of namespace: String, name: String, retentionDays: Int? = nil) async throws -> RedshiftAWSServerlessSnapshot {
        let namespace = try checkedName(namespace, of: "namespace", for: "CreateSnapshot")
        let name = Self.trimmed(name)
        guard !name.isEmpty else {
            throw ownError("BadSnapshotName", "Enter a name for the snapshot.", action: "redshift-serverless:CreateSnapshot")
        }
        var input: [String: JSONInput] = ["namespaceName": .string(namespace), "snapshotName": .string(name)]
        if let retentionDays { input["retentionPeriod"] = .int(retentionDays) }
        let reply = try await serverless("CreateSnapshot", input, resource: namespace, changes: true)
        guard let snapshot = reply.object("snapshot").flatMap(RedshiftAWSServerlessSnapshot.init) else {
            throw AWSServiceError.unreadableReply(action: "redshift-serverless:CreateSnapshot", status: 200, region: region)
        }
        return snapshot
    }

    // MARK: Helpers

    /// Sends one change to a workgroup and returns the workgroup as AWS describes it then.
    private func updateWorkgroup(_ name: String, _ change: [String: JSONInput]) async throws -> RedshiftAWSWorkgroup {
        let name = try checkedName(name, of: "workgroup", for: "UpdateWorkgroup")
        let reply = try await serverless("UpdateWorkgroup", change.merging(["workgroupName": .string(name)]) { mine, _ in mine }, resource: name,
                                         changes: true)
        return try workgroup(in: reply, action: "UpdateWorkgroup")
    }

    /// Asks for the workgroup every `pollInterval` until AWS says it's available, for up to `timeout`. Throws a sentence
    /// when it isn't by then, and `CancellationError` when the task is cancelled.
    private func waitUntilAvailable(_ name: String, pollInterval: Duration, timeout: Duration) async throws -> RedshiftAWSWorkgroup {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            try await Task.sleep(for: pollInterval)
            let workgroup = try await workgroup(name)
            if workgroup.isAvailable { return workgroup }
            if clock.now >= deadline {
                throw ownError("StillChanging", "The Redshift Serverless workgroup “\(name)” is still being changed (AWS says “\(workgroup.status)”), so "
                    + "the rest of the change wasn’t sent. Try it again once the workgroup is available.", action: "redshift-serverless:UpdateWorkgroup",
                    resource: name)
            }
        }
    }

    /// The workgroup in a reply's `workgroup` object.
    private func workgroup(in reply: AWSJSONValue, action: String) throws -> RedshiftAWSWorkgroup {
        guard let workgroup = reply.object("workgroup").flatMap(RedshiftAWSWorkgroup.init) else {
            throw AWSServiceError.unreadableReply(action: "redshift-serverless:" + action, status: 200, region: region)
        }
        return workgroup
    }

    /// A workgroup's or namespace's name, trimmed. Throws when it's empty.
    private func checkedName(_ name: String, of kind: String, for operation: String) throws -> String {
        let name = Self.trimmed(name)
        guard !name.isEmpty else {
            throw ownError("No" + kind.capitalized, "Enter the Redshift Serverless \(kind)’s name.", action: "redshift-serverless:" + operation)
        }
        return name
    }
}
