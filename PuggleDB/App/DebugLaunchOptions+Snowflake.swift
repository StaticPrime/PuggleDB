#if DEBUG
import AppKit
import PuggleDBKit

/// Snowflake's launch options. Snowflake connections sign in to the made-up account (`SampleSnowflake`) in the self-test
/// and in a Snowflake window's sample run (`-DBWindowKind snowflake -DBConnect 1`), whose library then holds the sample
/// connection; other sample runs keep the real connector. With `-DBConnect`, for screenshots:
/// - `-DBSnowflakeWarehouse ""`: the sample connection starts with no warehouse (or the one named);
/// - `-DBSnowflakeTab console|table|structure`: that tab, open on `-DBSnowflakeObject` (CUSTOMERS unless given), in
///   SHOP.PUBLIC; `users`, `roles` or `privileges` (the table's): Users and Roles or Privileges.
extension DebugLaunchOptions {
    /// Whether Snowflake connections go to the made-up account.
    static var usesSampleSnowflake: Bool {
        defaults.bool(forKey: "DBSelfTest") || usesSampleSnowflakeWindow
    }

    /// A Snowflake window's sample run, whose library holds the sample connection.
    static var usesSampleSnowflakeWindow: Bool {
        windowKind == .snowflake && defaults.string(forKey: "DBConnect") != nil
    }

    /// The sample Snowflake connection, with `-DBSnowflakeWarehouse`'s warehouse when given.
    static var sampleSnowflakeConnection: SavedConnection {
        SampleSnowflake.connection(warehouse: defaults.string(forKey: "DBSnowflakeWarehouse") ?? "COMPUTE_WH")
    }

    static func connectSampleSnowflake(_ connect: String, in controller: SnowflakeWindowController, app: AppModel) {
        Task { @MainActor in
            let samples = app.library.connections.filter { $0.kind == .snowflake }
            let targets = connect == "all" ? samples : Int(connect).flatMap { samples.indices.contains($0 - 1) ? [samples[$0 - 1]] : nil } ?? []
            guard let first = targets.first else { return }
            let workspace = controller.workspace
            for saved in targets { workspace.connect(saved) }
            guard let open = workspace.connection(first.id) else { return }
            // The connection signs in and lists its databases, or fails.
            for _ in 0..<250 {
                if case .connecting = open.state {} else if open.session == nil || open.databases != nil || open.databasesError != nil { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard open.session != nil, let tab = defaults.string(forKey: "DBSnowflakeTab") else { return }
            let ref = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: defaults.string(forKey: "DBSnowflakeObject") ?? "CUSTOMERS")
            switch tab {
            case "console": _ = workspace.openConsole(in: open, database: "SHOP")
            case "table": _ = workspace.openTable(ref, in: open)
            case "structure": _ = workspace.openStructure(ref, in: open)
            case "users", "roles": controller.openUsersAndRoles(on: open, pane: tab == "users" ? .users : .roles)
            case "privileges": controller.openSnowflakePrivileges(of: .schemaObject(.table, ref), on: open)
            default: break
            }
        }
    }
}
#endif
