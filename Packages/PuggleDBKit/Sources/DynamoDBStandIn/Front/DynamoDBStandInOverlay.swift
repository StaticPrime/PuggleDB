import Foundation

/// Changes a rule area makes to the table description DynamoDB local returns, in the account and region of the request
/// (statuses, replicas, encodings, settings DynamoDB local doesn't keep). It gets the front, for its area's state
/// (`front.state(_:)`), as several stand-ins may run in one process.
package typealias DynamoDBStandInDecorator = @Sendable (_ front: DynamoDBStandInFront, _ account: String, _ region: String, _ table: String,
                                                        _ description: inout DynamoDBStandInJSON) async -> Void

/// What the stand-in lays over DynamoDB local's table descriptions.
///
/// **Hook** (one line per rule area; on merge conflicts keep both sides): add `<Area>.decorate` to `decorators`. Each
/// runs in order on the `Table` of DescribeTable's reply and the `TableDescription` of CreateTable's, UpdateTable's and
/// DeleteTable's, after the ARNs are in the caller's form. An owned operation that returns a table description runs
/// them with `decorate(_:operation:account:region:front:)`.
package enum DynamoDBStandInOverlay {
    /// The decorators, in order: one line per rule area.
    package static let decorators: [DynamoDBStandInDecorator] = [
        DynamoDBStandInTableStatus.decorate,
        DynamoDBStandInProtection.decorate,
        DynamoDBStandInReplication.decorate,
        DynamoDBStandInTableSettings.decorate,
    ]

    /// The member each operation's reply holds its table description in.
    package static let descriptionMember: [String: String] = [
        "DescribeTable": "Table", "CreateTable": "TableDescription", "UpdateTable": "TableDescription", "DeleteTable": "TableDescription",
    ]

    /// `body` (a reply of `operation`) with every decorator run on its table description, each given `front`; `body`
    /// itself when the operation has none, there are no decorators, or the body isn't one.
    package static func decorate(_ body: Data, operation: String, account: String, region: String, front: DynamoDBStandInFront) async -> Data {
        guard !decorators.isEmpty, let member = descriptionMember[operation], var reply = DynamoDBStandInJSON(data: body),
              var description = reply[member], let table = description["TableName"]?.string else { return body }
        for decorator in decorators {
            await decorator(front, account, region, table, &description)
        }
        reply[member] = description
        return reply.data
    }
}
