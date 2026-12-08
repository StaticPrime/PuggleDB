import Foundation

/// DescribeEndpoints, which DynamoDB local lacks: the one endpoint the request was signed for, cached for a day.
enum DynamoDBStandInEndpointsAPI {
    /// The operations this file answers.
    static let operations: [String: DynamoDBStandInOperation] = [
        DynamoDBStandInRouter.dynamoDBPrefix + ".DescribeEndpoints": { call in describeEndpoints(call) },
    ]

    /// `{"Endpoints":[{"Address":…,"CachePeriodInMinutes":1440}]}` with the host the request was signed for (FIPS,
    /// dual-stack and account-based names kept) [de].
    /// [de] https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_DescribeEndpoints.html
    static let describeEndpointsRule = DynamoDBStandInRule(
        "endpoints.describe", sources: ["https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_DescribeEndpoints.html"],
        summary: "DescribeEndpoints answers one endpoint, the host the request was signed for, with CachePeriodInMinutes 1440, as the page's "
            + "example shows; what AWS answers for FIPS and account-based hosts is for the live round.", runSheet: "q26")

    static func describeEndpoints(_ call: DynamoDBStandInCall) -> DynamoDBStandInReply {
        .json(["Endpoints": [["Address": .string(call.host), "CachePeriodInMinutes": 1440]]])
    }
}

extension DynamoDBStandInRules {
    /// The rules of the operations the front answers itself.
    package static let endpointRules: [DynamoDBStandInRule] = [DynamoDBStandInEndpointsAPI.describeEndpointsRule]
}
