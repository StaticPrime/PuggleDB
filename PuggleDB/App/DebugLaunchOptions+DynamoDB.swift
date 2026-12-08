#if DEBUG
import AppKit
import PuggleDBKit

/// Amazon DynamoDB's launch options. DynamoDB connections go to the made-up account (`SampleDynamoDB`) in the self-test
/// and in a DynamoDB window's sample run (`-DBWindowKind dynamodb -DBConnect 1`), whose library then holds the sample
/// connections (the account in us-west-2, then a made-up DynamoDB local); other sample runs keep the real connector.
/// With `-DBConnect`, for screenshots:
/// - `-DBDynamoDBTable orders`: that table selected in the explorer, opened to show its indexes;
/// - `-DBDynamoDBFilter text`: the explorer's tables filtered;
/// - `-DBDynamoDBExpire YES`: the account's credentials expire once the tables are listed, and the next request
///   (refreshing the table selected) finds it.
extension DebugLaunchOptions {
    /// Whether DynamoDB connections go to the made-up account.
    static var usesSampleDynamoDB: Bool {
        defaults.bool(forKey: "DBSelfTest") || usesSampleDynamoDBWindow
    }

    /// A DynamoDB window's sample run, whose library holds the sample connections.
    static var usesSampleDynamoDBWindow: Bool {
        windowKind == .dynamoDB && defaults.string(forKey: "DBConnect") != nil
    }

    /// The sample DynamoDB connections: the made-up account in us-west-2, and a made-up DynamoDB local, read-only.
    static var sampleDynamoDBConnections: [SavedConnection] {
        [SampleDynamoDB.connection(), SampleDynamoDB.connection("Pug Shop (DynamoDB local)", deployment: .local, readOnly: true)]
    }

    static func connectSampleDynamoDB(_ connect: String, in controller: DynamoDBWindowController, app: AppModel) {
        Task { @MainActor in
            let samples = app.library.connections.filter { $0.kind == .dynamoDB }
            let targets = connect == "all" ? samples : Int(connect).flatMap { samples.indices.contains($0 - 1) ? [samples[$0 - 1]] : nil } ?? []
            guard let first = targets.first else { return }
            let workspace = controller.workspace
            for saved in targets { workspace.connect(saved) }
            guard let open = workspace.connection(first.id) else { return }
            // The connection connects and lists its tables, or fails.
            for _ in 0..<250 {
                if case .connecting = open.state {} else if open.session == nil || open.tables != nil || open.tablesError != nil { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard open.session != nil else { return }
            if let filter = defaults.string(forKey: "DBDynamoDBFilter") { controller.explorer.setFilter(filter) }
            if let table = defaults.string(forKey: "DBDynamoDBTable") {
                await open.describe(table)
                workspace.treeSelection = .table(open.id, table: table)
                controller.explorer.reveal(.table(open.id, table: table))
            }
            if defaults.bool(forKey: "DBDynamoDBExpire") {
                SampleDynamoDB.account.expireCredentials()
                controller.refreshTree(nil)
            }
        }
    }
}
#endif
