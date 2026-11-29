#if DEBUG
import AppKit
import PuggleDBKit

extension DebugLaunchOptions {
    /// The Connect area's own launch options, applied after `-DBConnect` has opened a Redis connection and the shared
    /// options (`-DBRedisTab`, `-DBRedisDrawer`, `-DBRedisInspector`) have run:
    /// - `-DBRedisConnect editor`: the Connection Manager's Redis editor for a new connection, on `-DBRedisEditorTab
    ///   server|authentication|tls|ssh|proxy|advanced`, with `-DBRedisEditorDeployment automatic|standalone|cluster|sentinel`.
    ///   `-DBRedisEditorFill YES` fills in sample settings on every tab (tags, certificates, SSH, a proxy, other options);
    ///   `-DBRedisEditorGroups YES` lists a made-up sentinel's groups (Find Groups, for Sentinel); `-DBRedisEditorTest YES`
    ///   runs Test Connection (against the made-up sentinel with `-DBRedisEditorGroups YES`, which then offers to switch to
    ///   Sentinel); `-DBRedisEditorProblem YES` shows the sentence for settings without a host.
    /// - `-DBRedisConnect manager`: the Connection Manager with tagged connections; `-DBRedisTagFilter env:production`
    ///   narrows it to a tag, and `-DBRedisSearch text` searches it.
    /// - `-DBRedisConnect import`: the results of importing a sample file, with connections imported, partly imported and
    ///   not imported.
    /// - `-DBRedisConnect export`: the export sheet, with the passwords box ticked by `-DBRedisExportSecrets YES`.
    static func applyRedisConnectOptions(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        guard let screen = defaults.string(forKey: "DBRedisConnect"), let window = controller.window else { return }
        let app = controller.app
        switch screen.lowercased() {
        case "editor": showRedisEditor(app: app, over: window)
        case "manager": await showTaggedConnectionManager(app: app, over: window)
        case "import": await showRedisImportResults(app: app, over: window)
        case "export": await showRedisExportSheet(app: app, over: window, connection: connection)
        default: break
        }
    }

    /// `-DBRedisConnect editor`.
    private static func showRedisEditor(app: AppModel, over window: NSWindow) {
        let deployment = defaults.string(forKey: "DBRedisEditorDeployment").flatMap { RedisDeployment(rawValue: $0.lowercased()) } ?? .automatic
        let showsGroups = defaults.bool(forKey: "DBRedisEditorGroups")
        var draft = RedisConnectionDraft()
        draft.profile.name = "Pug Sessions"
        draft.profile.color = .orange
        let editor = RedisConnectionEditorState(app: app, draft: draft, isNew: true,
                                                connector: showsGroups ? SelfTestSentinelConnector(log: SelfTestSentinelConnector.Log()) : nil)
        editor.setDeployment(deployment)
        if defaults.bool(forKey: "DBRedisEditorFill") { fillSampleSettings(editor) }
        ConnectionManager.show(app: app, over: window)
        ConnectionManager.shownState?.page = .redisEditor(editor)
        if let name = defaults.string(forKey: "DBRedisEditorTab"),
           let tab = RedisConnectionEditorState.Tab.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) {
            editor.tab = tab
        }
        if showsGroups, deployment == .sentinel { editor.findSentinelGroups() }
        if defaults.bool(forKey: "DBRedisEditorTest") {
            if showsGroups, deployment != .sentinel { editor.draft.hosts = [HostRow(host: "sentinel-1.pugshop.example", port: "26379")] }
            editor.test()
        }
        if defaults.bool(forKey: "DBRedisEditorProblem") {
            editor.draft.hosts = [HostRow(host: "", port: "")]
            editor.problem = editor.validate()
        }
    }

    /// Something on every tab of the editor.
    private static func fillSampleSettings(_ editor: RedisConnectionEditorState) {
        editor.draft.tags = [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "team", value: "cache"), ConnectionTag(key: "region", value: "eu-west")]
        switch editor.draft.profile.deployment {
        case .sentinel:
            editor.draft.hosts = [HostRow(host: "sentinel-1.pugshop.example", port: ""), HostRow(host: "sentinel-2.pugshop.example", port: "")]
            editor.draft.profile.sentinel = RedisSentinelSettings(group: "pugs", username: "watcher")
            editor.draft.sentinelPassword = "sample"
        case .cluster:
            editor.draft.hosts = [HostRow(host: "node-1.pugshop.example", port: "7000"), HostRow(host: "node-2.pugshop.example", port: "7001"),
                                  HostRow(host: "node-3.pugshop.example", port: "7002")]
        case .automatic, .standalone:
            editor.draft.hosts = [HostRow(host: "cache.pugshop.example", port: "6380")]
        }
        editor.draft.database = "2"
        editor.draft.profile.username = "pug"
        editor.draft.password = "sample"
        editor.draft.profile.environment = .production
        editor.draft.profile.tls.isEnabled = true
        editor.draft.profile.tls.caCertificate = CACertificate(fileName: "pugshop-ca.pem", pem: "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n")
        editor.draft.profile.tls.allowsInvalidHostnames = true
        editor.draft.profile.tlsServerName = "cache.internal"
        editor.draft.clientCertificate = Data("sample".utf8)
        editor.draft.clientCertificateName = "pug.p12"
        editor.draft.profile.transport = .ssh
        editor.draft.profile.ssh = SSHSettings(host: "bastion.pugshop.example", username: "deploy", authMethod: .password)
        editor.draft.sshPassword = "sample"
        editor.draft.profile.proxy = ProxySettings(kind: .socks5, host: "proxy.pugshop.example", port: 1080, username: "puggle")
        editor.draft.profile.protocolPreference = .resp3
        editor.draft.profile.connectTimeoutSeconds = 5
        editor.draft.profile.commandTimeoutSeconds = 60
        editor.draft.profile.clientName = "pug-shop"
        editor.draft.profile.keyDelimiters = [":", "/"]
        editor.draft.profile.compression = .gzip
        editor.draft.profile.extraParameters = ["health_check_interval": "30", "retry_on_timeout": "yes"]
    }

    /// `-DBRedisConnect manager`: tags on the sample connections, and two more Redis connections.
    private static func showTaggedConnectionManager(app: AppModel, over window: NSWindow) async {
        let tags: [String: [ConnectionTag]] = [
            "Pug Shop (local)": [ConnectionTag(key: "env", value: "development"), ConnectionTag(key: "team", value: "shop")],
            "Pug Shop (production)": [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "team", value: "shop")],
            "Pug Shop (PostgreSQL)": [ConnectionTag(key: "env", value: "staging")],
            "Pug Cache (Redis)": [ConnectionTag(key: "env", value: "development"), ConnectionTag(key: "team", value: "cache")],
        ]
        for var connection in app.library.connections {
            guard let tags = tags[connection.name] else { continue }
            connection.tags = tags
            try? await app.library.save(connection, secrets: nil)
        }
        var sessions = SavedConnection(redis: RedisProfile(name: "Pug Sessions (Redis)", color: .red, deployment: .cluster,
                                                           hosts: [RedisHost(host: "node-1.pugshop.example", port: 7000)], tls: TLSSettings(isEnabled: true),
                                                           environment: .production))
        sessions.tags = [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "team", value: "cache"), ConnectionTag(key: "region", value: "eu-west"),
                         ConnectionTag(key: "owner", value: "rosie")]
        var queue = SavedConnection(redis: RedisProfile(name: "Pug Queue (Redis)", color: .teal, deployment: .sentinel,
                                                        hosts: [RedisHost(host: "sentinel-1.pugshop.example", port: 26379)],
                                                        sentinel: RedisSentinelSettings(group: "jobs")))
        queue.tags = [ConnectionTag(key: "env", value: "staging"), ConnectionTag(key: "team", value: "shop")]
        for connection in [sessions, queue] { try? await app.library.save(connection, secrets: ConnectionSecrets()) }
        ConnectionManager.show(app: app, over: window)
        if let text = rawArgument("DBRedisTagFilter"), case .success(let tag) = ConnectionTagInput.tag(from: text, besides: []) {
            ConnectionManager.shownState?.tagFilter = [tag]
        }
        if let search = rawArgument("DBRedisSearch") { ConnectionManager.shownState?.filter = search }
    }

    /// `-DBRedisConnect import`: a sample file imported, and its results.
    private static func showRedisImportResults(app: AppModel, over window: NSWindow) async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Pug Shop connections.json")
        let file = #"""
        [
          {"name": "Pug Cache", "host": "cache.pugshop.example", "port": 6379, "tags": [{"key": "env", "value": "production"}]},
          {"name": "Pug Queue", "host": "sentinel-1.pugshop.example", "port": 26379, "connectionType": "SENTINEL", "sentinelMaster": {"name": "jobs"}},
          {"name": "Pug Sessions", "host": "sessions.pugshop.example", "port": 6380, "tls": true, "compressor": "LZMA",
           "caCert": {"name": "ca", "certificate": "/Users/rosie/certs/pugshop-ca.pem"}},
          {"name": "Pug Search", "port": 6379}
        ]
        """#
        try? Data(file.utf8).write(to: url)
        guard let report = try? await RedisConnectionTransfer.importConnections(from: url, into: app.library) else { return }
        RedisImportResultsSheet.show(report, over: window, showConnections: {})
    }

    /// `-DBRedisConnect export`: the export sheet, over a few Redis connections.
    private static func showRedisExportSheet(app: AppModel, over window: NSWindow, connection: RedisOpenConnection) async {
        for (name, color) in [("Pug Sessions (Redis)", ConnectionColor.red), ("Pug Queue (Redis)", .teal)] {
            try? await app.library.save(SavedConnection(redis: RedisProfile(name: name, color: color, hosts: [RedisHost(host: "cache.pugshop.example")])),
                                        secrets: ConnectionSecrets())
        }
        let state = RedisConnectionExportSheet.show(app: app, preselecting: [connection.id], over: window)
        state.includesSecrets = defaults.bool(forKey: "DBRedisExportSecrets")
    }
}
#endif
