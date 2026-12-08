import Foundation

/// The AWS services a DynamoDB connection talks to: DynamoDB itself, DynamoDB Streams, Application Auto Scaling, Amazon
/// CloudWatch, AWS KMS, Amazon Kinesis Data Streams and DAX's management API, each a JSON protocol `POST /` naming its
/// operation in `X-Amz-Target`; and Amazon S3, whose REST API (`GET /<bucket>/<key>`, answered in XML) reads what an
/// export to S3 wrote (`DynamoDBS3Reader`).
public enum DynamoDBService: String, Hashable, Sendable, CaseIterable {
    case dynamoDB
    case streams
    case applicationAutoScaling
    case cloudWatch
    case kms
    case kinesis
    case daxManagement
    case s3

    /// Whether its requests are a JSON protocol's `POST /` with `X-Amz-Target` (every service but Amazon S3), which
    /// `DynamoDBClient.send(_:)` sends.
    public var usesJSONProtocol: Bool { self != .s3 }

    /// The JSON protocol's version: "1.0" or "1.1"; empty for Amazon S3, whose REST API isn't a JSON protocol.
    public var jsonVersion: String {
        switch self {
        case .dynamoDB, .streams, .cloudWatch: "1.0"
        case .applicationAutoScaling, .kms, .kinesis, .daxManagement: "1.1"
        case .s3: ""
        }
    }

    /// The requests' content type: `application/x-amz-json-1.0` or `-1.1`; Amazon S3's replies are
    /// `application/xml`.
    public var contentType: String { self == .s3 ? "application/xml" : "application/x-amz-json-" + jsonVersion }

    /// What `X-Amz-Target` starts with, before the operation: "DynamoDB_20120810"; empty for Amazon S3, which names
    /// its operations by method and path rather than by a target.
    public var targetPrefix: String {
        switch self {
        case .dynamoDB: "DynamoDB_20120810"
        case .streams: "DynamoDBStreams_20120810"
        case .applicationAutoScaling: "AnyScaleFrontendService"
        case .cloudWatch: "GraniteServiceVersion20100801"
        case .kms: "TrentService"
        case .kinesis: "Kinesis_20131202"
        case .daxManagement: "AmazonDAXV3"
        case .s3: ""
        }
    }

    /// The service name requests are signed for (Signature Version 4): `dynamodb` for DynamoDB and DynamoDB Streams
    /// alike.
    public var signingName: String {
        switch self {
        case .dynamoDB, .streams: "dynamodb"
        case .applicationAutoScaling: "application-autoscaling"
        case .cloudWatch: "monitoring"
        case .kms: "kms"
        case .kinesis: "kinesis"
        case .daxManagement: "dax"
        case .s3: "s3"
        }
    }

    /// What IAM policies call the service's actions: "dynamodb:GetItem", "cloudwatch:GetMetricData".
    public var actionPrefix: String {
        switch self {
        case .dynamoDB, .streams: "dynamodb"
        case .applicationAutoScaling: "application-autoscaling"
        case .cloudWatch: "cloudwatch"
        case .kms: "kms"
        case .kinesis: "kinesis"
        case .daxManagement: "dax"
        case .s3: "s3"
        }
    }

    /// The service as people know it: "Amazon DynamoDB", "AWS KMS".
    public var displayName: String {
        switch self {
        case .dynamoDB: "Amazon DynamoDB"
        case .streams: "DynamoDB Streams"
        case .applicationAutoScaling: "Application Auto Scaling"
        case .cloudWatch: "Amazon CloudWatch"
        case .kms: "AWS KMS"
        case .kinesis: "Amazon Kinesis Data Streams"
        case .daxManagement: "DynamoDB Accelerator (DAX)"
        case .s3: "Amazon S3"
        }
    }

    /// `X-Amz-Target` for an operation: "DynamoDB_20120810.GetItem"; for Amazon S3, which sends none, the operation
    /// alone ("GetObject"), as its exchange requests name it.
    public func target(_ operation: String) -> String {
        targetPrefix.isEmpty ? operation : targetPrefix + "." + operation
    }

    /// The IAM action of an operation: "dynamodb:GetItem".
    public func action(_ operation: String) -> String {
        actionPrefix + ":" + operation
    }
}
