import Foundation

/// An error the fake AWS endpoint sends, with AWS's own code, message and HTTP status.
struct RedshiftStandInAWSError: Error, Sendable, Hashable {
    var code: String
    var message: String
    var status: Int
    /// The resource a Redshift Serverless `ResourceNotFoundException` names in its `resourceName`.
    var resourceName: String?

    init(code: String, message: String, status: Int = 400, resourceName: String? = nil) {
        self.code = code
        self.message = message
        self.status = status
        self.resourceName = resourceName
    }

    /// Amazon Redshift's ClusterNotFound (404).
    static func clusterNotFound(_ identifier: String) -> Self {
        RedshiftStandInAWSError(code: "ClusterNotFound", message: "Cluster \(identifier) not found.", status: 404)
    }

    /// Amazon Redshift's InvalidClusterState, for an action the cluster's state doesn't allow.
    static func invalidClusterState(_ identifier: String, status: String, action: String) -> Self {
        RedshiftStandInAWSError(code: "InvalidClusterState", message: "Cluster \(identifier) can't be \(action) while its status is \(status).")
    }

    /// Redshift Serverless's ResourceNotFoundException for a workgroup.
    static func workgroupNotFound(_ name: String) -> Self {
        RedshiftStandInAWSError(code: "ResourceNotFoundException", message: "Workgroup \(name) not found.", resourceName: name)
    }

    /// Redshift Serverless's ResourceNotFoundException for a namespace.
    static func namespaceNotFound(_ name: String) -> Self {
        RedshiftStandInAWSError(code: "ResourceNotFoundException", message: "Namespace \(name) not found.", resourceName: name)
    }

    /// A missing request parameter (the Query protocol's MissingParameter).
    static func missing(_ name: String) -> Self {
        RedshiftStandInAWSError(code: "MissingParameter", message: "The request must contain the parameter \(name).")
    }

    /// A parameter value AWS refuses (the Query protocol's InvalidParameterValue).
    static func invalid(_ message: String) -> Self {
        RedshiftStandInAWSError(code: "InvalidParameterValue", message: message)
    }

    /// Redshift Serverless's ValidationException.
    static func validation(_ message: String) -> Self {
        RedshiftStandInAWSError(code: "ValidationException", message: message)
    }

    /// Something AWS does that the stand-in doesn't.
    static func unsupported(_ what: String) -> Self {
        RedshiftStandInAWSError(code: "UnsupportedOperation", message: "The local Redshift stand-in doesn't support \(what).")
    }
}

/// The made-up names, ARNs and IDs the fake AWS endpoint gives things, worked out from the region, the account and the
/// thing's name, so they're the same on every run.
struct RedshiftStandInAWSNames: Sendable {
    let region: String
    let account: String

    init(region: String, account: String) {
        self.region = region
        self.account = account
    }

    init(configuration: RedshiftStandInConfiguration) {
        self.init(region: configuration.region, account: configuration.account)
    }

    /// The name of the secret Redshift keeps an admin password in: "redshift!puggledb-test-puggle_admin".
    static func managedSecretName(of target: String, user: String) -> String {
        "redshift!\(target)-\(user)"
    }

    /// A secret's ARN: "arn:aws:secretsmanager:us-east-1:123456789012:secret:<name>-AbCdEf", where AWS adds six
    /// characters of its own.
    func secretARN(_ name: String) -> String {
        "arn:aws:secretsmanager:\(region):\(account):secret:\(name)-\(Self.suffix(for: name))"
    }

    /// Six letters and digits worked out from `name`, as AWS adds to a secret's ARN.
    static func suffix(for name: String) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String(RedshiftStandInDigest.sha256(Array(("secret|" + name).utf8)).prefix(6).map { letters[Int($0) % letters.count] })
    }

    /// A made-up UUID in lower case that's always the same for `text`.
    func uuid(for text: String) -> String {
        let hex = Array(RedshiftStandInDigest.hex(RedshiftStandInDigest.sha256(Array("\(account)|\(region)|\(text)".utf8))))
        // Version 4 and variant bits, so it reads as a UUID.
        return String(hex[0..<8]) + "-" + String(hex[8..<12]) + "-4" + String(hex[13..<16]) + "-8" + String(hex[17..<20]) + "-" + String(hex[20..<32])
    }

    /// "arn:aws:redshift:us-east-1:123456789012:cluster:puggledb-test".
    func clusterARN(_ identifier: String) -> String {
        "arn:aws:redshift:\(region):\(account):cluster:\(identifier)"
    }

    /// A cluster's namespace: "arn:aws:redshift:us-east-1:123456789012:namespace:<uuid>".
    func clusterNamespaceARN(of identifier: String) -> String {
        "arn:aws:redshift:\(region):\(account):namespace:\(uuid(for: "cluster-namespace/" + identifier))"
    }

    /// "arn:aws:redshift:us-east-1:123456789012:snapshot:puggledb-test/before-resize".
    func clusterSnapshotARN(_ identifier: String, of cluster: String) -> String {
        "arn:aws:redshift:\(region):\(account):snapshot:\(cluster)/\(identifier)"
    }

    /// "arn:aws:redshift-serverless:us-east-1:123456789012:workgroup/<uuid>".
    func workgroupARN(id: String) -> String {
        "arn:aws:redshift-serverless:\(region):\(account):workgroup/\(id)"
    }

    /// "arn:aws:redshift-serverless:us-east-1:123456789012:namespace/<uuid>".
    func namespaceARN(id: String) -> String {
        "arn:aws:redshift-serverless:\(region):\(account):namespace/\(id)"
    }

    /// "arn:aws:redshift-serverless:us-east-1:123456789012:snapshot/<uuid>".
    func serverlessSnapshotARN(_ name: String) -> String {
        "arn:aws:redshift-serverless:\(region):\(account):snapshot/\(uuid(for: "snapshot/" + name))"
    }

    /// The IAM user the test keys belong to: "arn:aws:iam::123456789012:user/puggledb-tester".
    var testUserARN: String { "arn:aws:iam::\(account):user/\(Self.testUserName)" }

    /// The IAM user the test keys belong to.
    static let testUserName = "puggledb-tester"

    /// The test user's unique ID, as GetCallerIdentity gives it.
    static let testUserID = "AIDAPUGGLEDBTESTER001"
}

extension RedshiftStandInAWSNames {
    /// A made-up resource ID always the same for `text`: "vpc-0a1b2c3d4e5f60718".
    func resourceID(_ prefix: String, for text: String) -> String {
        prefix + "-0" + String(RedshiftStandInDigest.hex(RedshiftStandInDigest.sha256(Array("\(account)|\(region)|\(text)".utf8))).prefix(16))
    }

    /// The made-up certificate a custom domain uses: "arn:aws:acm:us-east-1:123456789012:certificate/<uuid>".
    func certificateARN(for domain: String) -> String {
        "arn:aws:acm:\(region):\(account):certificate/\(uuid(for: "certificate/" + domain))"
    }
}
