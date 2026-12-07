import AuroraStandIn
import Foundation
import os

/// AWS Secrets Manager's GetSecretValue (JSON 1.1), with the secrets a Redshift account has: the admin password Redshift
/// keeps for each cluster and namespace (`redshift!puggledb-test-puggle_admin`), and a secret for the seeded user puggle
/// on the first cluster (`puggledb/redshift-puggle`) and the first workgroup (`puggledb/redshift-serverless-puggle`),
/// shaped as Redshift's own secrets are. A test changes a value in place, as a rotation does (`setValue(_:ofSecret:)`).
struct RedshiftStandInSecretsAPI: Sendable {
    /// The secret for the user puggle on the first cluster.
    static let clusterSecretName = "puggledb/redshift-puggle"
    /// The secret for the user puggle on the first workgroup.
    static let serverlessSecretName = "puggledb/redshift-serverless-puggle"

    let configuration: RedshiftStandInConfiguration
    let names: RedshiftStandInAWSNames

    /// One secret: its name and its value's fields.
    struct Secret: Sendable, Hashable {
        var name: String
        var fields: [String: String]
        var port: Int?
    }

    /// A secret's value changed in place: the version AWSCURRENT names (the seeded value is version 0), and the value
    /// AWSPREVIOUS names, the one before it.
    struct Change: Sendable, Hashable {
        var fields: [String: String]
        var version: Int
        var previous: [String: String]
    }

    /// The changed values, by secret name.
    private let changes = OSAllocatedUnfairLock<[String: Change]>(initialState: [:])

    /// Every secret, by name.
    var secrets: [Secret] {
        var secrets: [Secret] = []
        for cluster in configuration.clusters {
            guard let admin = configuration.user(named: cluster.masterUser) else { continue }
            secrets.append(Secret(name: RedshiftStandInAWSNames.managedSecretName(of: cluster.identifier, user: admin.name),
                                  fields: ["username": admin.name, "password": admin.password]))
        }
        for workgroup in configuration.workgroups where !secrets.contains(where: {
            $0.name == RedshiftStandInAWSNames.managedSecretName(of: workgroup.namespace, user: workgroup.adminUser)
        }) {
            guard let admin = configuration.user(named: workgroup.adminUser) else { continue }
            secrets.append(Secret(name: RedshiftStandInAWSNames.managedSecretName(of: workgroup.namespace, user: admin.name),
                                  fields: ["username": admin.name, "password": admin.password]))
        }
        if let user = configuration.user(named: RedshiftStandInConfiguration.User.puggle.name) {
            if let cluster = configuration.clusters.first {
                secrets.append(Secret(name: Self.clusterSecretName,
                                      fields: ["username": user.name, "password": user.password, "engine": "redshift",
                                               "host": configuration.host(ofCluster: cluster.identifier), "dbClusterIdentifier": cluster.identifier,
                                               "dbname": "dev"], port: 5439))
            }
            if let workgroup = configuration.workgroups.first {
                secrets.append(Secret(name: Self.serverlessSecretName,
                                      fields: ["username": user.name, "password": user.password, "engine": "redshift",
                                               "host": configuration.host(ofWorkgroup: workgroup.name), "namespaceName": workgroup.namespace,
                                               "dbname": "dev"], port: 5439))
            }
        }
        return secrets
    }

    /// GetSecretValue: the secret named by `SecretId`, its name or its ARN (whole, or without the six characters AWS adds).
    func getSecretValue(_ body: Data, region: String, caller: RedshiftStandInAWSCaller, requestID: String,
                        at date: Date) throws(RedshiftStandInAWSError) -> StandInHTTPServer.Response {
        guard let input = RedshiftStandInAWSFormat.object(body) else {
            throw RedshiftStandInAWSError(code: "SerializationException", message: "The request body isn't JSON.")
        }
        guard let id = (input["SecretId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            throw RedshiftStandInAWSError(code: "ValidationException",
                                          message: "1 validation error detected: Value null at 'secretId' failed to satisfy constraint: Member must not be null")
        }
        let notFound = RedshiftStandInAWSError(code: "ResourceNotFoundException", message: "Secrets Manager can't find the specified secret.")
        guard region == configuration.region, let secret = secret(id) else { throw notFound }
        let arn = names.secretARN(secret.name)
        if caller.isCopyRole { throw caller.denied("secretsmanager:GetSecretValue", on: arn, json: true) }
        let change = changes.withLock { $0[secret.name] }
        let stage = (input["VersionStage"] as? String) ?? "AWSCURRENT"
        let fields: [String: String]
        let version: Int
        switch stage {
        case "AWSCURRENT":
            fields = change?.fields ?? secret.fields
            version = change?.version ?? 0
        case "AWSPREVIOUS" where change != nil:
            fields = change?.previous ?? secret.fields
            version = (change?.version ?? 1) - 1
        default:
            throw RedshiftStandInAWSError(code: "ResourceNotFoundException",
                                          message: "Secrets Manager can't find the specified secret value for staging label: \(stage)")
        }
        var value: [String: Any] = fields
        if let port = secret.port { value["port"] = port }
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8), as: UTF8.self)
        let created = RedshiftStandInControlPlane.seedDate(before: date, days: 30)
        return RedshiftStandInAWSFormat.json(["ARN": arn, "Name": secret.name, "VersionId": versionID(of: secret.name, version: version),
                                              "SecretString": text, "VersionStages": [stage], "CreatedDate": RedshiftStandInAWSFormat.epoch(created)],
                                             requestID: requestID)
    }

    /// Changes the secret `id` (its name or ARN) in place, as a rotation does: each of `fields` replaces the value's
    /// member of that name, and the secret gets a new version, the value before it staying as AWSPREVIOUS. Returns false,
    /// changing nothing, when there's no such secret.
    func setValue(_ fields: [String: String], ofSecret id: String) -> Bool {
        guard let secret = secret(id) else { return false }
        changes.withLock { changes in
            let current = changes[secret.name]
            let before = current?.fields ?? secret.fields
            changes[secret.name] = Change(fields: before.merging(fields) { $1 }, version: (current?.version ?? 0) + 1, previous: before)
        }
        return true
    }

    /// The secret `id` names: its name, its ARN, or its ARN without the six characters AWS adds.
    private func secret(_ id: String) -> Secret? {
        secrets.first { secret in
            let arn = names.secretARN(secret.name)
            return id == secret.name || id == arn || id == String(arn.dropLast(7))
        }
    }

    /// The ID of a secret's `version`: the seeded value's is the one it always had.
    private func versionID(of name: String, version: Int) -> String {
        names.uuid(for: version == 0 ? "secret-version/" + name : "secret-version/\(name)/\(version)")
    }
}
