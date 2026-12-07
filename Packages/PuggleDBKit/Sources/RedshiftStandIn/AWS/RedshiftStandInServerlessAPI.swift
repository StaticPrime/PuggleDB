import AuroraStandIn
import Foundation
import PuggleDBKit

/// Amazon Redshift Serverless's API (JSON 1.1, `X-Amz-Target: RedshiftServerless.<Operation>`) as the fake AWS endpoint
/// plays it, from the control plane in the stand-in's shared state: workgroups and their capacity, namespaces, their
/// snapshots, custom domains, and GetCredentials's temporary database passwords, which the fronts then take.
struct RedshiftStandInServerlessAPI: Sendable {
    typealias Workgroup = RedshiftStandInControlPlane.Workgroup

    /// The settings UpdateWorkgroup can change, one at a time.
    static let updatable = ["baseCapacity", "maxCapacity", "enhancedVpcRouting", "configParameters", "publiclyAccessible", "subnetIds",
                            "securityGroupIds", "port", "ipAddressType", "pricePerformanceTarget", "trackName"]

    let configuration: RedshiftStandInConfiguration
    let names: RedshiftStandInAWSNames
    let host: any RedshiftStandInAWSHost

    /// Answers `operation` with the JSON `body`, signed by `caller` for `region`.
    func answer(_ operation: String, _ body: Data, region: String, caller: RedshiftStandInAWSCaller, requestID: String,
                at date: Date) async throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        guard let input = RedshiftStandInAWSFormat.object(body) else {
            throw RedshiftStandInAWSError(code: "SerializationException", message: "The request body isn't a JSON object.")
        }
        let inRegion = region == configuration.region
        let plane = inRegion ? await host.controlPlane : RedshiftStandInControlPlane()
        if caller.isCopyRole {
            let resource = Self.text(input["workgroupName"]).flatMap { plane.workgroup($0) }.map { names.workgroupARN(id: $0.id) } ?? "*"
            throw caller.denied("redshift-serverless:" + operation, on: resource, json: true)
        }
        switch operation {
        case "GetCredentials":
            return try await credentials(input, plane: plane, caller: caller, requestID: requestID, at: date)
        case "ListWorkgroups":
            let page = try Self.page(plane.workgroups, input)
            return RedshiftStandInAWSFormat.json(Self.listing("workgroups", page.items.map { workgroup($0, at: date) }, next: page.next), requestID: requestID)
        case "GetWorkgroup":
            let name = try Self.required("workgroupName", in: input)
            guard let workgroup = plane.workgroup(name) else { throw .workgroupNotFound(name) }
            return RedshiftStandInAWSFormat.json(["workgroup": self.workgroup(workgroup, at: date)], requestID: requestID)
        case "UpdateWorkgroup":
            return try await updateWorkgroup(input, region: region, inRegion: inRegion, requestID: requestID, at: date)
        case "ListNamespaces":
            let page = try Self.page(plane.namespaces, input)
            return RedshiftStandInAWSFormat.json(Self.listing("namespaces", page.items.map(namespace), next: page.next), requestID: requestID)
        case "GetNamespace":
            let name = try Self.required("namespaceName", in: input)
            guard let namespace = plane.namespace(name) else { throw .namespaceNotFound(name) }
            return RedshiftStandInAWSFormat.json(["namespace": self.namespace(namespace)], requestID: requestID)
        case "ListSnapshots":
            var snapshots = plane.serverlessSnapshots
            if let name = Self.text(input["namespaceName"]) ?? Self.text(input["namespaceArn"]).flatMap({ arn in
                plane.namespaces.first { names.namespaceARN(id: $0.id) == arn }?.name ?? arn
            }) {
                guard plane.namespace(name) != nil else { throw .namespaceNotFound(name) }
                snapshots = snapshots.filter { $0.namespaceName == name }
            }
            snapshots.sort { $0.createdAt > $1.createdAt }
            let page = try Self.page(snapshots, input)
            let items = page.items.map { snapshot($0, plane: plane, at: date) }
            return RedshiftStandInAWSFormat.json(Self.listing("snapshots", items, next: page.next), requestID: requestID)
        case "CreateSnapshot":
            return try await createSnapshot(input, inRegion: inRegion, requestID: requestID, at: date)
        case "ListCustomDomainAssociations":
            return try customDomainAssociations(input, plane: plane, requestID: requestID, at: date)
        default:
            throw RedshiftStandInAWSError(code: "UnknownOperationException", message: "The local Redshift stand-in doesn't play RedshiftServerless.\(operation).")
        }
    }

    // MARK: GetCredentials

    /// GetCredentials: a temporary password for the caller's own `IAM:` user or `IAMR:` role, for the workgroup named or
    /// found by its custom domain.
    private func credentials(_ input: [String: Any], plane: RedshiftStandInControlPlane, caller: RedshiftStandInAWSCaller, requestID: String,
                             at date: Date) async throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let workgroup: Workgroup
        if let name = Self.text(input["workgroupName"]) {
            guard let found = plane.workgroup(name) else { throw .workgroupNotFound(name) }
            workgroup = found
        } else if let domain = Self.text(input["customDomainName"])?.lowercased() {
            guard let found = plane.workgroups.first(where: { $0.customDomainName?.lowercased() == domain }) else {
                throw RedshiftStandInAWSError(code: "ResourceNotFoundException", message: "No workgroup uses the custom domain name \(domain).",
                                              resourceName: domain)
            }
            workgroup = found
        } else {
            throw .validation("Either workgroupName or customDomainName must be specified.")
        }
        let duration = try Self.int("durationSeconds", in: input) ?? RedshiftStandInRedshiftAPI.defaultDuration
        guard RedshiftStandInRedshiftAPI.durations.contains(duration) else {
            throw .validation("1 validation error detected: Value '\(duration)' at 'durationSeconds' failed to satisfy constraint: Member must have value "
                + "between \(RedshiftStandInRedshiftAPI.durations.lowerBound) and \(RedshiftStandInRedshiftAPI.durations.upperBound)")
        }
        let user = caller.databaseUser
        let password = RedshiftStandInAWSFormat.password()
        let expiration = date.addingTimeInterval(TimeInterval(duration))
        await host.issue(RedshiftStandInDatabaseCredential(source: .serverlessCredentials, signInUser: user, password: password, expiration: expiration,
                                                           target: workgroup.name, deployment: .serverless, database: Self.text(input["dbName"]),
                                                           sessionUser: user, createsUser: true, groups: [], requestedBy: caller.arn))
        let refresh = RedshiftStandInRedshiftAPI.nextRefresh(expiration, duration: duration)
        return RedshiftStandInAWSFormat.json(["dbUser": user, "dbPassword": password, "expiration": RedshiftStandInAWSFormat.epoch(expiration),
                                              "nextRefreshTime": RedshiftStandInAWSFormat.epoch(refresh)], requestID: requestID)
    }

    // MARK: Workgroups

    /// UpdateWorkgroup: a new base or maximum capacity, one setting a request, which leaves the workgroup MODIFYING for a
    /// while. Other settings are refused as ones the stand-in doesn't change.
    private func updateWorkgroup(_ input: [String: Any], region: String, inRegion: Bool, requestID: String,
                                 at date: Date) async throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let name = try Self.required("workgroupName", in: input)
        let changed = Self.updatable.filter { input[$0] != nil }
        guard changed.count <= 1 else {
            throw .validation("You can't update multiple workgroup parameters in one request. This request updates " + changed.joined(separator: " and ") + ".")
        }
        guard let setting = changed.first else { throw .validation("The request doesn't update any workgroup parameter.") }
        guard ["baseCapacity", "maxCapacity"].contains(setting) else {
            throw .validation("The local Redshift stand-in doesn't change a workgroup's \(setting).")
        }
        guard let value = RedshiftStandInAWSFormat.int(input[setting]) else {
            throw RedshiftStandInAWSError(code: "SerializationException", message: "\(setting) must be a whole number.")
        }
        guard inRegion else { throw .workgroupNotFound(name) }
        let base = setting == "baseCapacity" ? value : nil
        let maximum = setting == "maxCapacity" ? value : nil
        let outcome: Swift.Result<Workgroup, RedshiftStandInAWSError> = await host.withControlPlane { plane in
            do throws(RedshiftStandInAWSError) {
                return .success(try plane.updateWorkgroup(name, baseCapacity: base, maxCapacity: maximum, region: region, at: date))
            } catch {
                return .failure(error)
            }
        }
        let workgroup = try outcome.get()
        await host.record(.stateChanged(resource: workgroup.name, status: workgroup.status(at: date)))
        return RedshiftStandInAWSFormat.json(["workgroup": self.workgroup(workgroup, at: date)], requestID: requestID)
    }

    /// A workgroup as Redshift Serverless describes one.
    func workgroup(_ workgroup: Workgroup, at date: Date) -> [String: Any] {
        let subnets = ["a", "b", "c"].map { names.resourceID("subnet", for: "subnet-" + $0) }
        let settings: [(String, String)] = [("auto_mv", "true"), ("datestyle", "ISO, MDY"), ("enable_case_sensitive_identifier", "false"),
                                            ("enable_user_activity_logging", "true"), ("query_group", "default"), ("require_ssl", "true"),
                                            ("search_path", "$user, public"), ("max_query_execution_time", "14400")]
        let parameters: [[String: String]] = settings.map { ["parameterKey": $0.0, "parameterValue": $0.1] }
        var interface: [String: Any] = ["networkInterfaceId": names.resourceID("eni", for: "eni/" + workgroup.name), "subnetId": subnets[0]]
        interface["privateIpAddress"] = "10.0.1.20"
        interface["availabilityZone"] = configuration.region + "a"
        var vpcEndpoint: [String: Any] = ["vpcEndpointId": names.resourceID("vpce", for: "endpoint/" + workgroup.name)]
        vpcEndpoint["vpcId"] = names.resourceID("vpc", for: "vpc")
        vpcEndpoint["networkInterfaces"] = [interface]
        var endpoint: [String: Any] = ["address": workgroup.address, "port": workgroup.port]
        endpoint["vpcEndpoints"] = [vpcEndpoint]
        var object: [String: Any] = ["workgroupId": workgroup.id, "workgroupArn": names.workgroupARN(id: workgroup.id), "workgroupName": workgroup.name]
        object["namespaceName"] = workgroup.namespaceName
        object["baseCapacity"] = workgroup.baseCapacity
        object["maxCapacity"] = workgroup.maxCapacity
        object["enhancedVpcRouting"] = false
        object["configParameters"] = parameters
        object["securityGroupIds"] = [names.resourceID("sg", for: "security-group")]
        object["subnetIds"] = subnets
        object["status"] = workgroup.status(at: date)
        object["endpoint"] = endpoint
        object["publiclyAccessible"] = false
        object["creationDate"] = RedshiftStandInAWSFormat.iso(workgroup.createdAt)
        object["port"] = workgroup.port
        object["workgroupVersion"] = configuration.build
        object["patchVersion"] = "patch 191"
        object["crossAccountVpcs"] = [String]()
        object["ipAddressType"] = "ipv4"
        object["pricePerformanceTarget"] = ["status": "DISABLED"]
        object["trackName"] = "current"
        if let domain = workgroup.customDomainName {
            object["customDomainName"] = domain
            object["customDomainCertificateArn"] = names.certificateARN(for: domain)
            object["customDomainCertificateExpiryTime"] = RedshiftStandInAWSFormat.iso(workgroup.createdAt.addingTimeInterval(395 * 86_400))
        }
        return object
    }

    // MARK: Namespaces

    /// A namespace as Redshift Serverless describes one; its IAM roles written out as AWS writes them.
    func namespace(_ namespace: RedshiftStandInControlPlane.Namespace) -> [String: Any] {
        var object: [String: Any] = ["namespaceArn": names.namespaceARN(id: namespace.id), "namespaceId": namespace.id, "namespaceName": namespace.name]
        object["adminUsername"] = namespace.adminUser
        object["dbName"] = namespace.databaseName
        object["kmsKeyId"] = "AWS_OWNED_KMS_KEY"
        object["iamRoles"] = namespace.iamRoles.map { "IamRole(applyStatus=in-sync, iamRoleArn=\($0))" }
        object["logExports"] = ["useractivitylog", "userlog", "connectionlog"]
        object["status"] = namespace.status
        object["creationDate"] = RedshiftStandInAWSFormat.iso(namespace.createdAt)
        if let role = namespace.iamRoles.first { object["defaultIamRoleArn"] = role }
        if let secret = namespace.adminPasswordSecretARN {
            object["adminPasswordSecretArn"] = secret
            object["adminPasswordSecretKmsKeyId"] = "AWS_OWNED_KMS_KEY"
        }
        return object
    }

    // MARK: Snapshots

    private func createSnapshot(_ input: [String: Any], inRegion: Bool, requestID: String,
                                at date: Date) async throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let namespaceName = try Self.required("namespaceName", in: input)
        let name = try Self.required("snapshotName", in: input)
        guard RedshiftStandInRedshiftAPI.isIdentifier(name) else {
            throw .validation("The snapshot name \(name) isn't valid: it must start with a letter, hold only letters, digits and hyphens, have at most "
                + "255 characters, and not end with a hyphen or hold two hyphens in a row.")
        }
        let retention = try Self.int("retentionPeriod", in: input) ?? -1
        guard retention == -1 || (1...3653).contains(retention) else {
            throw .validation("The retention period must be from 1 to 3653 days, or -1 to keep the snapshot until it's deleted.")
        }
        guard inRegion else { throw .namespaceNotFound(namespaceName) }
        let outcome: Swift.Result<RedshiftStandInControlPlane.ServerlessSnapshot, RedshiftStandInAWSError> = await host.withControlPlane { plane in
            do throws(RedshiftStandInAWSError) {
                return .success(try plane.createServerlessSnapshot(name, of: namespaceName, retentionDays: retention, at: date))
            } catch {
                return .failure(error)
            }
        }
        let snapshot = try outcome.get()
        await host.record(.stateChanged(resource: snapshot.name, status: snapshot.status(at: date)))
        let plane = await host.controlPlane
        return RedshiftStandInAWSFormat.json(["snapshot": self.snapshot(snapshot, plane: plane, at: date)], requestID: requestID)
    }

    /// A snapshot as Redshift Serverless describes one.
    func snapshot(_ snapshot: RedshiftStandInControlPlane.ServerlessSnapshot, plane: RedshiftStandInControlPlane, at date: Date) -> [String: Any] {
        let status = snapshot.status(at: date)
        let length = snapshot.readyAt.map { max(1, $0.timeIntervalSince(snapshot.createdAt)) }
        let fraction = status == "AVAILABLE" ? 1 : length.map { min(1, max(0, date.timeIntervalSince(snapshot.createdAt) / $0)) } ?? 0.5
        let rate = status == "AVAILABLE" ? 0 : length.map { (snapshot.sizeMB / $0 * 10).rounded() / 10 } ?? 0
        let remaining = status == "AVAILABLE" ? 0 : snapshot.readyAt.map { max(0, Int($0.timeIntervalSince(date).rounded(.up))) } ?? -1
        let elapsed = Int((status == "AVAILABLE" ? snapshot.readyAt ?? date : date).timeIntervalSince(snapshot.createdAt))
        var object: [String: Any] = ["namespaceName": snapshot.namespaceName, "snapshotName": snapshot.name, "status": status]
        object["snapshotCreateTime"] = RedshiftStandInAWSFormat.iso(snapshot.createdAt)
        object["adminUsername"] = snapshot.adminUser
        object["kmsKeyId"] = "AWS_OWNED_KMS_KEY"
        object["ownerAccount"] = configuration.account
        object["totalBackupSizeInMegaBytes"] = snapshot.sizeMB
        object["actualIncrementalBackupSizeInMegaBytes"] = snapshot.sizeMB
        object["backupProgressInMegaBytes"] = (snapshot.sizeMB * fraction * 10).rounded() / 10
        object["currentBackupRateInMegaBytesPerSecond"] = rate
        object["estimatedSecondsToCompletion"] = remaining
        object["elapsedTimeInSeconds"] = elapsed
        object["snapshotRetentionPeriod"] = snapshot.retentionDays
        object["snapshotRetentionStartTime"] = RedshiftStandInAWSFormat.iso(snapshot.createdAt)
        object["snapshotArn"] = names.serverlessSnapshotARN(snapshot.name)
        object["accountsWithRestoreAccess"] = [String]()
        object["accountsWithProvisionedRestoreAccess"] = [String]()
        if let namespace = plane.namespace(snapshot.namespaceName) { object["namespaceArn"] = names.namespaceARN(id: namespace.id) }
        if snapshot.retentionDays > 0 {
            object["snapshotRemainingDays"] = max(0, snapshot.retentionDays - Int(date.timeIntervalSince(snapshot.createdAt) / 86_400))
        }
        return object
    }

    // MARK: Custom domains

    private func customDomainAssociations(_ input: [String: Any], plane: RedshiftStandInControlPlane, requestID: String,
                                          at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        let domain = Self.text(input["customDomainName"])?.lowercased()
        let certificate = Self.text(input["customDomainCertificateArn"])
        let associated = plane.workgroups.compactMap { workgroup in workgroup.customDomainName.map { (domain: $0, workgroup: workgroup) } }
            .filter { association in
                (domain == nil || association.domain.lowercased() == domain) && (certificate == nil || names.certificateARN(for: association.domain) == certificate)
            }
        let page = try Self.page(associated, input, invalid: RedshiftStandInAWSError(code: "InvalidPaginationException", message: "The next token isn't valid."))
        let items: [[String: Any]] = page.items.map { association in
            ["customDomainCertificateArn": names.certificateARN(for: association.domain),
             "customDomainCertificateExpiryTime": RedshiftStandInAWSFormat.iso(association.workgroup.createdAt.addingTimeInterval(395 * 86_400)),
             "customDomainName": association.domain, "workgroupName": association.workgroup.name]
        }
        return RedshiftStandInAWSFormat.json(Self.listing("associations", items, next: page.next), requestID: requestID)
    }

    // MARK: Reading the request

    /// A string member without the whitespace around it; nil when it's missing, empty or not a string.
    static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// A string member the operation needs, or ValidationException.
    static func required(_ name: String, in input: [String: Any]) throws(RedshiftStandInAWSError) -> String {
        guard let value = text(input[name]) else {
            throw .validation("1 validation error detected: Value null at '\(name)' failed to satisfy constraint: Member must not be null")
        }
        return value
    }

    /// A whole-number member; nil when it's missing, SerializationException when it isn't a number.
    static func int(_ name: String, in input: [String: Any]) throws(RedshiftStandInAWSError) -> Int? {
        guard let value = input[name] else { return nil }
        guard let number = RedshiftStandInAWSFormat.int(value) else {
            throw RedshiftStandInAWSError(code: "SerializationException", message: "\(name) must be a whole number.")
        }
        return number
    }

    /// The page `maxResults` (1 to 100, 100 when it isn't given) and `nextToken` ask for.
    static func page<Item>(_ items: [Item], _ input: [String: Any],
                           invalid: RedshiftStandInAWSError = .validation("The next token isn't valid.")) throws(RedshiftStandInAWSError)
        -> (items: [Item], next: String?) {
        let size = try int("maxResults", in: input) ?? 100
        guard (1...100).contains(size) else {
            throw .validation("1 validation error detected: Value '\(size)' at 'maxResults' failed to satisfy constraint: Member must have value "
                + "between 1 and 100")
        }
        return try RedshiftStandInAWSFormat.page(items, size: size, marker: text(input["nextToken"]), invalid: invalid)
    }

    /// A list reply: `{"<name>": […], "nextToken": …}`.
    static func listing(_ name: String, _ items: [[String: Any]], next: String?) -> [String: Any] {
        var object: [String: Any] = [name: items]
        if let next { object["nextToken"] = next }
        return object
    }
}
