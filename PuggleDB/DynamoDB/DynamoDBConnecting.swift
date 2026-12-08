import Foundation
import PuggleDBKit

/// How a DynamoDB window's connections connect: the app's connector (`AppModel.dynamoDBConnector`, which signs in as each
/// connection's AWS settings say), or the made-up account's (`SampleDynamoDB.connector`) in the self-test and sample
/// windows.
nonisolated protocol DynamoDBConnecting: Sendable {
    /// A session for a saved DynamoDB connection, with its secrets (AWS keys, tokens, the SSH and proxy secrets).
    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> DynamoDBSession
}

/// The Kit's connector as it is: requests signed with the keys the connection's AWS settings name, sent to AWS (or
/// DynamoDB local), or answered by the connector's exchange instead (the made-up account).
nonisolated struct DynamoDBKitConnector: DynamoDBConnecting {
    let connector: DynamoDBConnector

    init(_ connector: DynamoDBConnector = DynamoDBConnector()) {
        self.connector = connector
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> DynamoDBSession {
        try await connector.connect(saved, secrets: secrets)
    }
}
