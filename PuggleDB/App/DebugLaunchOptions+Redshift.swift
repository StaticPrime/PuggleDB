#if DEBUG
import AppKit
import PuggleDBKit

/// Amazon Redshift's launch options. Redshift connections sign in to the made-up account (`SampleRedshift`) in the
/// self-test and in a Redshift window's sample run (`-DBWindowKind redshift -DBConnect 1`), whose library then holds the
/// sample connection; other sample runs keep the real connector. With `-DBConnect`, for screenshots:
/// - `-DBRedshiftDeployment serverless`: the sample connection reaches the made-up Serverless workgroup instead of the
///   provisioned cluster;
/// - `-DBRedshiftTab console|table|structure`: that tab, open on `-DBRedshiftObject` (customers unless given) in
///   dev.public.
///
/// `-DBManager redshift-new` opens a new Redshift connection's editor (`setUpRedshiftEditor`); with
/// `-DBRedshiftChooser sample`, Choose Cluster… on made-up clusters and workgroups.
extension DebugLaunchOptions {
    /// Whether Redshift connections go to the made-up account.
    static var usesSampleRedshift: Bool {
        defaults.bool(forKey: "DBSelfTest") || usesSampleRedshiftWindow
    }

    /// A Redshift window's sample run, whose library holds the sample connection.
    static var usesSampleRedshiftWindow: Bool {
        windowKind == .redshift && defaults.string(forKey: "DBConnect") != nil
    }

    /// The sample Redshift connection: to the made-up cluster, or with `-DBRedshiftDeployment serverless` the workgroup.
    static var sampleRedshiftConnection: SavedConnection {
        SampleRedshift.connection(deployment: defaults.string(forKey: "DBRedshiftDeployment")?.lowercased() == "serverless" ? .serverless : .provisioned)
    }

    /// `-DBManager redshift-new`'s editor, set up as the launch arguments say: `-DBEditorTab` (one of its tabs), and
    /// `-DBRedshiftChooser sample` (Choose Cluster… on made-up clusters and workgroups, `SampleRedshiftChooser`, with made-up
    /// keys in their Region).
    static func setUpRedshiftEditor(_ editor: RedshiftConnectionEditorState) {
        if let name = defaults.string(forKey: "DBEditorTab"),
           let tab = RedshiftConnectionEditorState.Tab.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) {
            editor.tab = tab
        }
        if defaults.string(forKey: "DBRedshiftChooser") == "sample" {
            editor.draft.awsKeys = .accessKey
            editor.draft.accessKeyID = SampleRedshiftChooser.accessKeyID
            editor.draft.awsSecretAccessKey = SampleRedshiftChooser.secretAccessKey
            editor.draft.profile.region = SampleRedshiftChooser.region
            editor.clusterLoader = SampleRedshiftChooser.loader
            editor.chooseCluster()
        }
    }

    static func connectSampleRedshift(_ connect: String, in controller: RedshiftWindowController, app: AppModel) {
        Task { @MainActor in
            let samples = app.library.connections.filter { $0.kind == .redshift }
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
            guard open.session != nil, let tab = defaults.string(forKey: "DBRedshiftTab") else { return }
            let ref = RelationalObjectRef(database: "dev", schema: "public", name: defaults.string(forKey: "DBRedshiftObject") ?? "customers")
            switch tab {
            case "console": _ = workspace.openConsole(in: open, database: "dev")
            case "table": _ = workspace.openTable(ref, in: open)
            case "structure": _ = workspace.openStructure(ref, in: open)
            default: break
            }
        }
    }
}
#endif
