import Foundation
@testable import PuggleDBKit

/// What the Ops suites share: an AWS-region client whose requests a closure answers by operation, and table
/// descriptions read as DescribeTable gives them.
enum DynamoDBOpsTest {
    /// A connection to an AWS region (`us-east-1` unless told), which never reaches the network: `exchange` answers.
    static func awsProfile(region: String = "us-east-1", isReadOnly: Bool = false, fips: Bool = false) -> DynamoDBProfile {
        var profile = DynamoDBProfile(name: "Ops", deployment: .aws, region: region,
                                      aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: DynamoDBUnitTest.keys.accessKeyID)), isReadOnly: isReadOnly)
        profile.usesFIPS = fips
        return profile
    }

    /// A client of `profile` whose requests `answer` answers by operation, recording them in the exchange.
    static func client(profile: DynamoDBProfile = awsProfile(),
                       _ answer: @escaping @Sendable (DynamoDBExchangeRequest) -> DynamoDBExchangeReply) -> (DynamoDBClient, DynamoDBScriptedExchange) {
        let exchange = DynamoDBScriptedExchange { request in answer(request) }
        return (DynamoDBUnitTest.client(exchange, profile: profile), exchange)
    }

    /// A table's description from DescribeTable's `Table` JSON.
    static func description(_ table: String) throws -> DynamoDBTableDescription {
        try DynamoDBDescribeTableRequest.response(from: Data(#"{"Table":"# .utf8) + Data(table.utf8) + Data("}".utf8))
    }

    /// The Ops view of a table's description.
    static func table(_ json: String, region: String = "us-east-1") throws -> DynamoDBOpsTable {
        DynamoDBOpsTable(try description(json), connectionRegion: region)
    }

    /// A request's body as a dictionary.
    static func body(_ request: DynamoDBExchangeRequest) -> NSDictionary {
        DynamoDBUnitTest.object(request.body) ?? [:]
    }
}
