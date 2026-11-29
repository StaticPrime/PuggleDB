#if DEBUG
import AppKit
import PuggleDBKit

/// The Connect area's checks: the Redis connection editor, tags on every kind of connection, importing and exporting
/// Redis connections, Redis's settings and its keyboard shortcuts. Check names start with "redis connect: ".
///
/// The main self-test runs `checkRedisConnectWithSample` against the sample Redis and a scripted sentinel
/// (`SelfTestSentinelConnector`); the Redis self-test runs `checkRedisConnect` against the real server.
extension SelfTest {
    // MARK: - Against the real server (the Redis self-test)

    /// Test Connection, a refused password, Find Groups on a server that isn't a sentinel, Save & Connect, and an
    /// imported connection connecting, all against the real server (see SelfTest+Redis.swift).
    static func checkRedisConnect(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        let host = connection.profile.hosts.first ?? RedisHost(host: "127.0.0.1", port: DebugLaunchOptions.sampleRedisPort)

        // MARK: Test Connection
        // As a new connection, so the saved secrets (none) aren't read in after the password below is typed.
        let editor = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(saved: connection.saved), isNew: true)
        editor.test()
        _ = await waitFor(20) { !editor.isTesting }
        let summary = editor.testResult.map(RedisTestConnectionView.summary) ?? ""
        check("redis connect: Test Connection reaches the real server and says what it found",
              editor.testFailure == nil && summary.hasPrefix("Redis ") && editor.testSteps.contains { $0.kind == .listingDatabases && $0.outcome == .succeeded },
              editor.testFailure ?? summary)
        editor.showsTest = false
        // A user the server doesn't have (a password alone is let through by a server that has none).
        editor.draft.profile.username = "puggledb-selftest-nobody"
        editor.draft.password = "not-the-selftest-password"
        editor.test()
        _ = await waitFor(20) { !editor.isTesting }
        check("redis connect: a user and password the server refuses fail the test with a sentence that doesn't quote the password",
              editor.testResult == nil && (editor.testFailure?.isEmpty == false) && editor.testFailure?.contains("not-the-selftest-password") == false,
              editor.testFailure ?? "the test passed")
        editor.close()

        // MARK: Find Groups on a server that isn't a sentinel
        var sentinelDraft = RedisConnectionDraft()
        sentinelDraft.profile.name = "Self-Test Sentinel"
        sentinelDraft.profile.deployment = .sentinel
        sentinelDraft.profile.sentinel = RedisSentinelSettings()
        sentinelDraft.hosts = [HostRow(host: host.host, port: String(host.port))]
        let finder = RedisConnectionEditorState(app: app, draft: sentinelDraft, isNew: true)
        finder.findSentinelGroups()
        _ = await waitFor(20) { !finder.isFindingGroups }
        check("redis connect: Find Groups on a server that isn't a sentinel says so", finder.groupsProblem?.contains("isn’t a sentinel") == true,
              finder.groupsProblem ?? "\(finder.sentinelGroups ?? [])")
        finder.close()

        // MARK: Save & Connect
        var newDraft = RedisConnectionDraft()
        newDraft.profile.name = "Self-Test Redis Saved"
        newDraft.hosts = [HostRow(host: host.host, port: String(host.port))]
        newDraft.database = "2"
        newDraft.tags = [ConnectionTag(key: "env", value: "test")]
        let creator = RedisConnectionEditorState(app: app, draft: newDraft, isNew: true)
        if let saved = await creator.save() {
            controller.workspace.connect(saved)
            let open = controller.workspace.connection(saved.id)
            let connected = await waitFor(20) { open?.session != nil }
            check("redis connect: a connection the editor saves connects, in its database, with its tags",
                  connected && open?.profile.database == 2 && app.library[saved.id]?.tags == newDraft.tags, "\(String(describing: open?.state))")
            controller.workspace.disconnect(saved.id)
            await app.library.delete([saved.id])
        } else {
            check("redis connect: a connection the editor saves connects, in its database, with its tags", false, creator.problem ?? "")
        }

        // MARK: An imported connection connects
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Redis connect \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("flat.json")
        let flat = #"[{"name": "Self-Test Imported", "host": "\#(host.host)", "port": \#(host.port), "namespace_separator": ":", "timeout_connect": 5000}]"#
        try? Data(flat.utf8).write(to: file)
        do {
            let report = try await RedisConnectionTransfer.importConnections(from: file, into: app.library)
            guard let id = report.savedIDs.first, let saved = app.library[id] else {
                check("redis connect: an imported connection connects to the server", false, report.items.map { "\($0.outcome)" }.joined(separator: ", "))
                return
            }
            controller.workspace.connect(saved)
            let open = controller.workspace.connection(id)
            let connected = await waitFor(20) { open?.session != nil }
            check("redis connect: an imported connection connects to the server", connected && saved.redis?.connectTimeoutSeconds == 5,
                  "\(String(describing: open?.state))")
            controller.workspace.disconnect(id)
            await app.library.delete([id])
        } catch {
            check("redis connect: an imported connection connects to the server", false, OpenConnection.message(error))
        }
    }

    // MARK: - Against the sample (the main self-test)

    /// The editor's settings and connection strings for each deployment, its sentences about what's wrong, Find Groups
    /// and a test that finds a sentinel (scripted), Test Connection, Save and Save & Connect against the sample Redis,
    /// tags in every editor and the Connection Manager's search and filter, importing a file of each kind and exporting,
    /// the File menu's commands, Redis's settings and its keyboard shortcuts.
    static func checkRedisConnectWithSample(app: AppModel, from mongoWindow: MainWindowController) async {
        checkRedisDrafts()
        checkRedisEditorProblems(app: app)
        await checkRedisSentinelLookup(app: app)
        await checkRedisEditorWithSample(app: app, from: mongoWindow)
        await checkConnectionTags(app: app)
        await checkRedisConnectionFiles(app: app, over: mongoWindow.window)
        checkRedisSettings()
        checkRedisShortcuts()
    }

    /// A draft with something set on every tab, for a deployment.
    private static func sampleRedisDraft(_ deployment: RedisDeployment) -> RedisConnectionDraft {
        var draft = RedisConnectionDraft()
        draft.profile.name = "Self-Test Redis \(deployment.displayName)"
        draft.profile.color = .purple
        draft.tags = [ConnectionTag(key: "env", value: "staging"), ConnectionTag(key: "team", value: "cache")]
        draft.profile.deployment = deployment
        switch deployment {
        case .cluster:
            draft.hosts = [HostRow(host: "node-1.cache.example", port: "7000"), HostRow(host: "node-2.cache.example", port: "")]
        case .sentinel:
            draft.hosts = [HostRow(host: "sentinel-1.cache.example", port: ""), HostRow(host: "sentinel-2.cache.example", port: "26380")]
            draft.profile.sentinel = RedisSentinelSettings(group: "pugs", username: "watcher")
            draft.sentinelPassword = "sentinel-secret"
        case .automatic, .standalone:
            draft.hosts = [HostRow(host: "cache.example.com", port: "6380")]
        }
        draft.database = "3"
        draft.profile.username = "pug"
        draft.password = "s3cret:@/?"
        draft.profile.tls.isEnabled = true
        draft.profile.tls.allowsInvalidHostnames = true
        draft.profile.tlsServerName = "cache.internal"
        draft.profile.protocolPreference = .resp2
        draft.profile.connectTimeoutSeconds = 5
        draft.profile.commandTimeoutSeconds = 0
        draft.profile.clientName = "pug-shop"
        draft.profile.keyDelimiters = [":", "/"]
        draft.profile.environment = .production
        draft.profile.compression = .gzip
        draft.profile.keyNameFormat = .hex
        draft.profile.isReadOnly = true
        draft.profile.extraParameters = ["retry": "3"]
        return draft
    }

    // MARK: Drafts, profiles and connection strings

    private static func checkRedisDrafts() {
        var savedBack: [String] = []
        var stringBack: [String] = []
        var fromURI: [String] = []
        for deployment in RedisDeployment.allCases {
            let draft = sampleRedisDraft(deployment)
            let profile = draft.makeProfile()
            var saved = SavedConnection(redis: profile)
            saved.tags = draft.tags
            let reopened = RedisConnectionDraft(saved: saved)
            if reopened.makeProfile() != profile || reopened.tags != draft.tags || reopened.hosts.map(\.port) != draft.hosts.map(\.port) {
                savedBack.append(deployment.displayName)
            }
            // A connection string carries everything but the deployment, the sentinels' settings, TLS's certificates,
            // the tunnel and what only PuggleDB shows.
            if var parsed = try? RedisConnectionString.parse(draft.connectionString).profile {
                parsed.id = profile.id
                parsed.name = profile.name
                parsed.color = profile.color
                parsed.deployment = profile.deployment
                parsed.sentinel = profile.sentinel
                parsed.keyDelimiters = profile.keyDelimiters
                parsed.environment = profile.environment
                parsed.compression = profile.compression
                parsed.keyNameFormat = profile.keyNameFormat
                parsed.isReadOnly = profile.isReadOnly
                parsed.tls.caCertificate = profile.tls.caCertificate
                parsed.tls.usesClientCertificate = profile.tls.usesClientCertificate
                if parsed != profile { stringBack.append(deployment.displayName) }
            } else {
                stringBack.append(deployment.displayName + " (unreadable)")
            }
            // From URI with the draft's own string, onto a draft whose connection settings were cleared.
            var cleared = draft
            cleared.hosts = [HostRow(host: "elsewhere.example", port: "")]
            cleared.database = ""
            cleared.profile.username = ""
            cleared.profile.tls = TLSSettings(isEnabled: false)
            cleared.profile.tlsServerName = nil
            cleared.profile.protocolPreference = .automatic
            cleared.profile.connectTimeoutSeconds = nil
            cleared.profile.commandTimeoutSeconds = nil
            cleared.profile.clientName = nil
            cleared.profile.extraParameters = [:]
            if (try? cleared.apply(connectionString: draft.connectionString)) == nil || cleared.makeProfile() != profile
                || cleared.password != draft.password || cleared.tags != draft.tags || cleared.sentinelPassword != draft.sentinelPassword {
                fromURI.append(deployment.displayName)
            }
        }
        check("redis connect: the editor's settings come back the same from the saved connection, for each deployment", savedBack.isEmpty,
              savedBack.joined(separator: ", "))
        check("redis connect: …and a connection string carries all a string can, for each deployment", stringBack.isEmpty, stringBack.joined(separator: ", "))
        check("redis connect: …and From URI with it changes nothing, keeping the name, tags, deployment and passwords", fromURI.isEmpty,
              fromURI.joined(separator: ", "))
        let sample = sampleRedisDraft(.sentinel)
        check("redis connect: a connection string never holds a password", !sample.connectionString.contains("s3cret") && !sample.connectionString.contains("sentinel-secret"),
              sample.connectionString)

        // Ports, databases and what the settings keep.
        let sentinel = sample.makeProfile()
        let reopenedSentinel = RedisConnectionDraft(saved: SavedConnection(redis: sentinel))
        var standalone = RedisConnectionDraft()
        standalone.host = "cache.example.com"
        check("redis connect: an empty port is 26379 for sentinels and 6379 for a server, and shows empty again",
              sentinel.hosts == [RedisHost(host: "sentinel-1.cache.example", port: 26379), RedisHost(host: "sentinel-2.cache.example", port: 26380)]
                  && reopenedSentinel.hosts.map(\.port) == ["", "26380"] && standalone.makeProfile().hosts == [RedisHost(host: "cache.example.com", port: 6379)],
              "\(sentinel.hosts)")
        var cluster = sampleRedisDraft(.cluster)
        cluster.database = "4"
        check("redis connect: a cluster keeps only database 0, and no sentinels' settings", cluster.makeProfile().database == 0 && cluster.makeProfile().sentinel == nil)
        var plain = RedisConnectionDraft()
        plain.password = "a"
        plain.sentinelPassword = "b"
        plain.clientCertificate = Data([1])
        plain.clientCertificatePassword = "c"
        plain.sshPassword = "d"
        plain.sshPrivateKey = Data([2])
        plain.sshPrivateKeyPassphrase = "e"
        plain.proxyPassword = "f"
        plain.profile.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "-----BEGIN CERTIFICATE-----")
        plain.profile.tlsServerName = "cache.internal"
        var full = plain
        full.profile.deployment = .sentinel
        full.profile.tls.isEnabled = true
        full.profile.transport = .ssh
        full.profile.ssh = SSHSettings(host: "bastion.example", username: "deploy", authMethod: .privateKey)
        full.profile.proxy = ProxySettings(host: "proxy.example")
        check("redis connect: only the secrets the settings use are kept",
              plain.secrets == ConnectionSecrets(password: "a")
                  && full.secrets == ConnectionSecrets(password: "a", clientCertificate: Data([1]), clientCertificatePassword: "c", sshPrivateKey: Data([2]),
                                                       sshPrivateKeyPassphrase: "e", proxyPassword: "f", sentinelPassword: "b"), "\(full.secrets)")
        check("redis connect: TLS's certificate authority and server name are dropped when TLS is off",
              plain.makeProfile().tls == TLSSettings(isEnabled: false) && plain.makeProfile().tlsServerName == nil
                  && full.makeProfile().tls.caCertificate != nil && full.makeProfile().tls.usesClientCertificate)
        var pasted = RedisConnectionDraft()
        pasted.profile.name = "Kept"
        pasted.typeFirstHost("rediss://pug:pw@paste.example:6390/7")
        var typed = RedisConnectionDraft()
        typed.typeFirstHost("typed.example")
        check("redis connect: a redis:// string pasted in the host field fills in the form, keeping the name",
              pasted.host == "paste.example" && pasted.port == "6390" && pasted.database == "7" && pasted.password == "pw" && pasted.profile.username == "pug"
                  && pasted.profile.usesTLS && pasted.profile.name == "Kept" && typed.host == "typed.example",
              "\(pasted.host):\(pasted.port)/\(pasted.database)")
        var ipv6 = RedisConnectionDraft()
        ipv6.host = "[::1]"
        ipv6.profile.keyDelimiters = ["", ":", ":"]
        check("redis connect: an IPv6 address in brackets loses them, and the key delimiters are each kept once",
              ipv6.makeProfile().hosts == [RedisHost(host: "::1", port: 6379)] && ipv6.makeProfile().keyDelimiters == [":"])
    }

    // MARK: What's wrong, in sentences

    private static func checkRedisEditorProblems(app: AppModel) {
        let editor = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true)
        let cases: [(String, (inout RedisConnectionDraft) -> Void, String)] = [
            ("no host", { $0.host = "" }, "Type the server’s host name on the Server tab."),
            ("no seed node", { $0.profile.deployment = .cluster; $0.host = " " }, "one of the cluster’s nodes"),
            ("no sentinel", { $0.profile.deployment = .sentinel; $0.host = "" }, "a sentinel’s host name"),
            ("a port too big", { $0.port = "70000" }, "Port 70000 isn’t a port number (1 to 65535)."),
            ("a port after the host", { $0.host = "cache.example.com:6380" }, "Type the port in the Port field"),
            ("a space in the host", { $0.host = "cache example" }, "host names can’t hold spaces"),
            ("a URI in a second host", { $0.hosts.append(HostRow(host: "pug@cache.example", port: "")) }, "use From URI"),
            ("no Sentinel group", { $0.profile.deployment = .sentinel; $0.profile.sentinel = RedisSentinelSettings() }, "the group to connect to"),
            ("a TLS server name with a space", { $0.profile.tls.isEnabled = true; $0.profile.tlsServerName = "cache internal" }, "The TLS server name is a host name"),
            ("a client name with a space", { $0.profile.clientName = "pug shop" }, "try “pug-shop”"),
            ("no SSH server", { $0.profile.transport = .ssh; $0.profile.ssh = SSHSettings() }, "Type the SSH server’s host name on the SSH tab."),
            ("no SSH user", { $0.profile.transport = .ssh; $0.profile.ssh = SSHSettings(host: "bastion.example") }, "your user name on the SSH server"),
            ("no SSH key", { $0.profile.transport = .ssh; $0.profile.ssh = SSHSettings(host: "bastion.example", username: "deploy", authMethod: .privateKey) },
             "Choose your SSH private key"),
            ("no proxy server", { $0.profile.proxy = ProxySettings(host: "") }, "Type the proxy server’s host name on the Proxy tab."),
        ]
        var wrong: [String] = []
        for (name, change, expected) in cases {
            var draft = RedisConnectionDraft()
            change(&draft)
            editor.draft = draft
            let problem = editor.validate() ?? ""
            if !problem.contains(expected) { wrong.append("\(name): \(problem)") }
        }
        editor.draft = sampleRedisDraft(.sentinel)
        let good = editor.validate()
        check("redis connect: the editor says what's missing or wrong in a sentence, and nothing for good settings", wrong.isEmpty && good == nil,
              (wrong + [good ?? ""]).joined(separator: " | "))
    }

    // MARK: Sentinels

    private static func checkRedisSentinelLookup(app: AppModel) async {
        let log = SelfTestSentinelConnector.Log()
        let scripted = SelfTestSentinelConnector(log: log)
        var draft = RedisConnectionDraft()
        draft.profile.name = "Self-Test Sentinel"
        draft.profile.deployment = .sentinel
        draft.profile.sentinel = RedisSentinelSettings(group: "", username: "watcher")
        draft.sentinelPassword = "watch-pw"
        draft.hosts = [HostRow(host: "sentinel.cache.example", port: "")]
        let editor = RedisConnectionEditorState(app: app, draft: draft, isNew: true, connector: scripted)
        editor.findSentinelGroups()
        _ = await waitFor { !editor.isFindingGroups }
        let asked = log.last
        check("redis connect: Find Groups lists the groups the sentinels watch, asking with the sentinels' own user and password",
              editor.sentinelGroups?.map(\.name) == ["pugs", "treats"] && asked?.profile.sentinel?.username == "watcher"
                  && asked?.secrets.sentinelPassword == "watch-pw" && asked?.profile.hosts == [RedisHost(host: "sentinel.cache.example", port: 26379)],
              "\(editor.sentinelGroups?.map(\.name) ?? []) \(editor.groupsProblem ?? "")")
        let down = editor.sentinelGroups?.first { $0.name == "treats" }
        check("redis connect: …saying which group's primary is down", down.map(RedisSentinelGroupList.isDown) == true
              && down.map(RedisSentinelGroupList.details) == "primary 10.0.0.9:6379 · 1 replica · 3 sentinels")
        editor.chooseGroup("treats")
        check("redis connect: choosing a group fills it in", editor.draft.makeProfile().sentinel?.group == "treats" && editor.validate() == nil, editor.validate() ?? "")
        let lone = RedisConnectionEditorState(app: app, draft: draft, isNew: true, connector: SelfTestSentinelConnector(log: log, groups: 1))
        lone.findSentinelGroups()
        _ = await waitFor { !lone.isFindingGroups }
        check("redis connect: a sentinel watching one group has it chosen", lone.draft.profile.sentinel?.group == "pugs")
        let sample = RedisConnectionEditorState(app: app, draft: draft, isNew: true)
        sample.findSentinelGroups()
        _ = await waitFor(20) { !sample.isFindingGroups }
        check("redis connect: Find Groups on a server that isn't a sentinel says so", sample.groupsProblem?.contains("isn’t a sentinel") == true,
              sample.groupsProblem ?? "\(sample.sentinelGroups ?? [])")

        // Test Connection on a sentinel, with the connection set to find out what the server is.
        for (port, kept) in [("", "6379"), ("26379", "")] {
            var found = RedisConnectionDraft()
            found.profile.name = "Self-Test Found Sentinel"
            found.hosts = [HostRow(host: "sentinel.cache.example", port: port)]
            found.profile.username = "watcher"
            found.password = "watch-pw"
            let tester = RedisConnectionEditorState(app: app, draft: found, isNew: true, connector: scripted)
            tester.test()
            _ = await waitFor { !tester.isTesting }
            let offered = tester.foundSentinelGroups.map(\.name)
            let summary = tester.testResult.map(RedisTestConnectionView.summary) ?? ""
            tester.switchToSentinel(group: "pugs")
            let switched = tester.draft
            check("redis connect: a test that finds a sentinel offers to switch to Sentinel, keeping the port tested (\(port.isEmpty ? "empty" : port)) and its sign-in",
                  offered == ["pugs", "treats"] && summary.contains("sentinel watching 2 groups") && switched.profile.deployment == .sentinel
                      && switched.hosts.map(\.port) == [kept] && switched.profile.sentinel?.group == "pugs" && switched.profile.sentinel?.username == "watcher"
                      && switched.sentinelPassword == "watch-pw" && tester.sentinelGroups?.count == 2 && !tester.showsTest && tester.foundSentinelGroups.isEmpty,
                  "\(offered) \(summary) \(switched.hosts.map(\.port))")
        }
    }

    // MARK: The editor against the sample

    private static func checkRedisEditorWithSample(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let window = mongoWindow.window else { return }
        var draft = RedisConnectionDraft()
        draft.profile.name = "Self-Test Redis Sample"
        draft.host = "127.0.0.1"
        draft.port = "6379"
        let editor = RedisConnectionEditorState(app: app, draft: draft, isNew: true)
        editor.test()
        _ = await waitFor(20) { !editor.isTesting }
        let summary = editor.testResult.map(RedisTestConnectionView.summary) ?? ""
        let steps = editor.testSteps.filter { $0.outcome == .succeeded }.map(\.kind)
        check("redis connect: Test Connection reaches the sample and says what it found",
              editor.testFailure == nil && summary.hasPrefix("Redis 8") && [.connecting, .authenticating, .serverVersion, .listingDatabases].allSatisfy(steps.contains),
              editor.testFailure ?? summary)
        editor.draft.profile.username = "nobody"
        editor.test()
        _ = await waitFor(20) { !editor.isTesting }
        check("redis connect: a user the server refuses fails the test, saying so",
              editor.testFailure?.contains("refused the user name or password for nobody") == true
                  && editor.testSteps.contains { $0.kind == .authenticating && $0.outcome == .failed }, editor.testFailure ?? "")
        editor.draft.profile.username = ""
        editor.draft.port = "1"
        editor.test()
        _ = await waitFor(20) { !editor.isTesting }
        check("redis connect: a server that can't be reached fails the test, saying so", editor.testFailure == SampleRedis.unreachableMessage, editor.testFailure ?? "")
        editor.showsTest = false

        // Save, edit, duplicate.
        let folder = app.library.folders.first
        var sentinel = sampleRedisDraft(.sentinel)
        sentinel.profile.name = "Self-Test Redis Saved Sentinel"
        sentinel.folderID = folder?.id
        let saver = RedisConnectionEditorState(app: app, draft: sentinel, isNew: true)
        guard let saved = await saver.save() else {
            check("redis connect: Save keeps the settings, the tags, the folder and the secrets the settings use", false, saver.problem ?? "")
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("redis connect: Save keeps the settings, the tags, the folder and the secrets the settings use",
              app.library[saved.id]?.redis == sentinel.makeProfile() && app.library[saved.id]?.tags == sentinel.tags && app.library[saved.id]?.folderID == folder?.id
                  && secrets == ConnectionSecrets(password: "s3cret:@/?", sentinelPassword: "sentinel-secret"), "\(String(describing: secrets))")
        let reopened = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(saved: saved), isNew: false)
        _ = await waitFor { reopened.draft.sentinelPassword == "sentinel-secret" }
        check("redis connect: editing it opens with its tags and passwords, unchanged",
              reopened.draft.tags == sentinel.tags && reopened.draft.password == "s3cret:@/?" && !reopened.hasChanges && reopened.draft.makeProfile() == saved.redis)
        let copy = try? await app.library.duplicate(saved.id)
        var copySecrets: ConnectionSecrets?
        if let copy { copySecrets = try? await app.library.secrets(for: copy.id) }
        check("redis connect: Duplicate keeps the tags and the passwords", copy?.tags == sentinel.tags && copySecrets == secrets && copy?.name == saved.name + " copy")
        await app.library.delete([saved.id] + (copy.map { [$0.id] } ?? []))

        // Save & Connect, through the Connection Manager.
        ConnectionManager.show(app: app, over: window)
        _ = await waitFor { window.attachedSheet != nil }
        guard let manager = ConnectionManager.shownState else {
            check("redis connect: Save & Connect opens the connection in a Redis window, connected", false, "no Connection Manager")
            return
        }
        var connecting = RedisConnectionDraft()
        connecting.profile.name = "Self-Test Redis Save & Connect"
        connecting.host = "127.0.0.1"
        connecting.database = "1"
        connecting.tags = [ConnectionTag(key: "env", value: "development")]
        let connectingEditor = RedisConnectionEditorState(app: app, draft: connecting, isNew: true)
        manager.page = .redisEditor(connectingEditor)
        if let saved = await connectingEditor.save() {
            manager.finishEditing(saved, connect: true)
            let redisWindow = app.redisWindows.first
            let open = redisWindow?.workspace.connection(saved.id)
            let connected = await waitFor(20) { open?.session != nil }
            check("redis connect: Save & Connect opens the connection in a Redis window, connected to the sample, in its database",
                  connected && open?.profile.database == 1 && app.library[saved.id]?.tags == connecting.tags, "\(String(describing: open?.state))")
            if let redisWindow, let nsWindow = redisWindow.window {
                check("redis connect: File ▸ Import and Export Redis Connections… are a Redis window's own commands, and can run there",
                      MenuBuilder.owners(of: #selector(RedisWindowController.importRedisConnections(_:))) == [.redis]
                          && MenuBuilder.owners(of: #selector(RedisWindowController.exportRedisConnections(_:))) == [.redis]
                          && isEnabled(#selector(RedisWindowController.importRedisConnections(_:)), in: nsWindow)
                          && isEnabled(#selector(RedisWindowController.exportRedisConnections(_:)), in: nsWindow)
                          && redisWindow.canPerformConnectCommand(#selector(RedisWindowController.newKey(_:))) == nil)
                nsWindow.close()
            }
            await app.library.delete([saved.id])
        } else {
            check("redis connect: Save & Connect opens the connection in a Redis window, connected to the sample, in its database", false,
                  connectingEditor.problem ?? "")
            ConnectionManager.closeIfOpen()
        }
        _ = await waitFor { window.attachedSheet == nil }
        mongoWindow.bringForward()
    }

    // MARK: Tags

    private static func checkConnectionTags(app: AppModel) async {
        func read(_ text: String, besides tags: [ConnectionTag] = []) -> String {
            switch ConnectionTagInput.tag(from: text, besides: tags) {
            case .success(let tag): tag.description
            case .failure(let problem): "! " + problem.message
            }
        }
        let long = String(repeating: "k", count: ConnectionTag.maxKeyLength + 1)
        let readings = [
            read(" Env: Production "), read("region:eu:west"), read("nocolon"), read(": value"), read("key:"), read("\(long): v"),
            read("env: prod!"), read("env: staging", besides: [ConnectionTag(key: "env", value: "production")]),
        ]
        check("redis connect: a typed tag is trimmed and lower-cased, with sentences for one that isn't a tag",
              readings[0] == "env: production" && readings[1] == "region: eu:west" && readings[2].contains("colon between them") && readings[3].contains("needs a key")
                  && readings[4].contains("needs a value") && readings[5].contains("at most 64 characters") && readings[6].contains("can’t hold “!”")
                  && readings[7].contains("tagged env: production already"), readings.joined(separator: " | "))

        // Every editor keeps tags.
        let tags = [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "team", value: "shop")]
        var keptBy: [String] = []
        if let mongo = app.library.connections.first(where: { $0.kind == .mongoDB }) {
            let editor = ConnectionEditorState(app: app, draft: ConnectionDraft(saved: mongo), isNew: false)
            editor.draft.tags = tags
            if await editor.save() != nil, app.library[mongo.id]?.tags == tags { keptBy.append("MongoDB") }
        }
        if let postgres = app.library.connections.first(where: { $0.kind == .postgreSQL }) {
            let editor = PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(saved: postgres), isNew: false)
            editor.draft.tags = [ConnectionTag(key: "env", value: "staging"), ConnectionTag(key: "team", value: "shop")]
            if await editor.save() != nil, app.library[postgres.id].map({ PostgresConnectionDraft(saved: $0).tags.count }) == 2 {
                keptBy.append("PostgreSQL")
            }
        }
        check("redis connect: the MongoDB and PostgreSQL editors keep tags too", keptBy == ["MongoDB", "PostgreSQL"], keptBy.joined(separator: ", "))
        check("redis connect: the tags editor offers the other connections' tags",
              ConnectionTagInput.suggestions(from: app.library.connections, excluding: ConnectionProfile.ID(UUID())).contains(ConnectionTag(key: "env", value: "staging")))

        // The Connection Manager's search and filter.
        var cache = SavedConnection(redis: RedisProfile(name: "Self-Test Tagged Cache", hosts: [RedisHost(host: "cache.example")]))
        cache.tags = [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "team", value: "cache")]
        var staging = SavedConnection(redis: RedisProfile(name: "Self-Test Tagged Staging", hosts: [RedisHost(host: "staging.example")]))
        staging.tags = [ConnectionTag(key: "env", value: "staging"), ConnectionTag(key: "team", value: "cache")]
        var web = SavedConnection(redis: RedisProfile(name: "Self-Test Tagged Web", hosts: [RedisHost(host: "web.example")]))
        web.tags = [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "team", value: "web")]
        for connection in [cache, staging, web] { try? await app.library.save(connection, secrets: nil) }
        let state = ConnectionManagerState(app: app)
        func shown() -> [String] { [cache, staging, web].filter(state.matches).map { String($0.name.dropFirst("Self-Test Tagged ".count)) } }
        var searches: [String: [String]] = [:]
        for text in ["env:production", "env : production", "PRODUCTION", "team:cache", "staging.example", "env:qa"] {
            state.filter = text
            searches[text] = shown()
        }
        check("redis connect: the Connection Manager's search finds connections by tag, as key:value or text",
              searches["env:production"] == ["Cache", "Web"] && searches["env : production"] == ["Cache", "Web"] && searches["PRODUCTION"] == ["Cache", "Web"]
                  && searches["team:cache"] == ["Cache", "Staging"] && searches["staging.example"] == ["Staging"] && searches["env:qa"] == [], "\(searches)")
        state.filter = ""
        state.tagFilter = [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "env", value: "staging")]
        let eitherEnvironment = shown()
        state.tagFilter.insert(ConnectionTag(key: "team", value: "cache"))
        let andTeam = shown()
        state.filter = "staging"
        let andSearch = shown()
        check("redis connect: the tag filter combines one key's values with OR, keys with AND, and the search with AND",
              eitherEnvironment == ["Cache", "Staging", "Web"] && andTeam == ["Cache", "Staging"] && andSearch == ["Staging"] && state.tagFilterTitle == "3 Tags",
              "\(eitherEnvironment) \(andTeam) \(andSearch)")
        let envValues = state.tagChoices.first { $0.key == "env" }?.values ?? []
        check("redis connect: the tag filter offers each key with its values", envValues == ["production", "staging"]
              && state.tagChoices.first { $0.key == "team" }?.values == ["cache", "shop", "web"], "\(state.tagChoices)")
        state.filter = ""
        state.tagFilter = [ConnectionTag(key: "env", value: "production")]
        let staged = app.library.folders.first.map { state.showsFolder($0.id) }
        state.tagFilter = []
        let unfiltered = app.library.folders.first.map { state.showsFolder($0.id) }
        check("redis connect: a folder with nothing that matches hides while the list is narrowed", staged == false && unfiltered == true)
        await app.library.delete([cache.id, staging.id, web.id])
        for kind in [DatabaseKind.mongoDB, .postgreSQL] {
            if var connection = app.library.connections.first(where: { $0.kind == kind }) {
                connection.tags = []
                try? await app.library.save(connection, secrets: nil)
            }
        }
    }

    // MARK: Importing and exporting

    private static func checkRedisConnectionFiles(app: AppModel, over window: NSWindow?) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Redis connect \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ text: String) -> URL {
            let url = folder.appendingPathComponent(name)
            try? Data(text.utf8).write(to: url)
            return url
        }
        let nested = file("nested.json", #"""
        [
          {"name": "Self-Test Nested", "host": "nested.example", "port": 6380, "db": 2, "username": "pug", "password": "nested-pw",
           "tls": true, "caCert": {"name": "ca", "certificate": "/etc/ssl/pug-ca.pem"}, "compressor": "GZIP", "environment": "production",
           "tags": [{"key": "Env", "value": "Production"}, {"key": "team", "value": "cache"}]},
          {"name": "Self-Test Nested Sentinel", "host": "sentinel.example", "port": 26379, "connectionType": "SENTINEL", "password": "sentinel-pw",
           "sentinelMaster": {"name": "pugs", "username": "primary", "password": "primary-pw"}},
          {"name": "Self-Test Nested Broken", "port": 6379}
        ]
        """#)
        let encoded = #"[{"connectionName": "Self-Test Base64", "host": "b64.example", "port": 6381, "auth": "b64-pw", "cluster": true, "separator": "/", "connectionReadOnly": true}]"#
        let base64 = file("base64.txt", Data(encoded.utf8).base64EncodedString())
        let flat = file("flat.json", #"""
        [{"name": "Self-Test Flat", "host": "flat.example", "port": 6379, "auth": "flat-pw", "ssl": true, "ssh_host": "bastion.example", "ssh_port": 22,
          "ssh_user": "deploy", "ssh_password": "ssh-pw", "namespace_separator": "::", "timeout_connect": 5000, "timeout_execute": 60000}]
        """#)
        var imported: [ConnectionProfile.ID] = []
        do {
            let report = try await RedisConnectionTransfer.importConnections(from: nested, into: app.library)
            imported += report.savedIDs
            let outcomes = report.items.map { item -> String in
                switch item.outcome {
                case .imported: "imported"
                case .partlyImported(let notes): "partly: " + notes.joined(separator: " ")
                case .failed(let reason): "failed: " + reason
                }
            }
            let first = report.savedIDs.first.flatMap { app.library[$0] }
            let sentinel = report.items.dropFirst().first?.savedID.flatMap { app.library[$0] }
            var sentinelSecrets: ConnectionSecrets?
            if let sentinel { sentinelSecrets = try? await app.library.secrets(for: sentinel.id) }
            check("redis connect: a JSON file's connections are imported with their tags and passwords, saying what was left out and why one failed",
                  report.format == .json && outcomes.count == 3 && outcomes[0].hasPrefix("partly") && outcomes[0].contains("doesn’t open files") && outcomes[1] == "imported"
                      && outcomes[2] == "failed: It has no host." && first?.tags == [ConnectionTag(key: "env", value: "production"), ConnectionTag(key: "team", value: "cache")]
                      && first?.redis?.environment == .production && first?.redis?.compression == .gzip && sentinel?.redis?.deployment == .sentinel
                      && sentinel?.redis?.sentinel?.group == "pugs" && sentinelSecrets?.sentinelPassword == "sentinel-pw" && sentinelSecrets?.password == "primary-pw"
                      && report.title == "Imported 2 of 3 Connections", outcomes.joined(separator: " | "))
            if let window {
                RedisImportResultsSheet.show(report, over: window)
                let shown = await waitFor { window.attachedSheet?.title == report.title }
                check("redis connect: the import's results show in a sheet", shown, window.attachedSheet?.title ?? "no sheet")
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
                _ = await waitFor { window.attachedSheet == nil }
            }
            let again = try await RedisConnectionTransfer.importConnections(from: nested, into: app.library)
            imported += again.savedIDs
            check("redis connect: importing the same file again gives the copies names of their own",
                  again.savedIDs.compactMap { app.library[$0]?.name } == ["Self-Test Nested 2", "Self-Test Nested Sentinel 2"])
        } catch {
            check("redis connect: a JSON file's connections are imported with their tags and passwords, saying what was left out and why one failed", false,
                  OpenConnection.message(error))
        }
        do {
            let report = try await RedisConnectionTransfer.importConnections(from: base64, into: app.library)
            imported += report.savedIDs
            let connection = report.savedIDs.first.flatMap { app.library[$0] }?.redis
            var secrets: ConnectionSecrets?
            if let id = report.savedIDs.first { secrets = try? await app.library.secrets(for: id) }
            check("redis connect: a base64 file's connections are imported", report.format == .base64JSON && connection?.deployment == .cluster
                  && connection?.keyDelimiters == ["/"] && connection?.isReadOnly == true && secrets?.password == "b64-pw", "\(report.items.map(\.outcome))")
        } catch {
            check("redis connect: a base64 file's connections are imported", false, OpenConnection.message(error))
        }
        var flatID: ConnectionProfile.ID?
        do {
            let report = try await RedisConnectionTransfer.importConnections(from: flat, into: app.library)
            imported += report.savedIDs
            flatID = report.savedIDs.first
            let connection = report.savedIDs.first.flatMap { app.library[$0] }?.redis
            var secrets: ConnectionSecrets?
            if let id = report.savedIDs.first { secrets = try? await app.library.secrets(for: id) }
            check("redis connect: a file of flat settings is imported, SSH tunnel and timeouts included",
                  report.format == .flatJSON && connection?.usesSSH == true && connection?.ssh?.host == "bastion.example" && connection?.usesTLS == true
                      && connection?.connectTimeoutSeconds == 5 && connection?.commandTimeoutSeconds == 60 && connection?.keyDelimiters == ["::"]
                      && secrets?.sshPassword == "ssh-pw" && secrets?.password == "flat-pw", "\(report.items.map(\.outcome))")
        } catch {
            check("redis connect: a file of flat settings is imported, SSH tunnel and timeouts included", false, OpenConnection.message(error))
        }

        // Exporting, and reading the export back.
        let exported = imported.filter { app.library[$0] != nil }
        do {
            let without = String(decoding: try await RedisConnectionTransfer.exportData(exported, includingSecrets: false, library: app.library), as: UTF8.self)
            let with = try await RedisConnectionTransfer.exportData(exported, includingSecrets: true, library: app.library)
            let withText = String(decoding: with, as: UTF8.self)
            check("redis connect: an export holds passwords only when asked",
                  !["nested-pw", "primary-pw", "sentinel-pw", "b64-pw", "flat-pw", "ssh-pw"].contains(where: without.contains)
                      && ["primary-pw", "sentinel-pw", "b64-pw", "flat-pw", "ssh-pw"].allSatisfy(withText.contains))
            let back = file("export.json", withText)
            let report = try await RedisConnectionTransfer.importConnections(from: back, into: app.library)
            var differences: [String] = []
            for (original, copy) in zip(exported, report.savedIDs) {
                guard let first = app.library[original], let second = app.library[copy], var profile = second.redis else {
                    differences.append("missing")
                    continue
                }
                profile.id = first.id
                profile.name = first.name
                let firstSecrets = try? await app.library.secrets(for: original)
                let secondSecrets = try? await app.library.secrets(for: copy)
                if profile != first.redis || second.tags != first.tags || firstSecrets != secondSecrets { differences.append(first.name) }
            }
            check("redis connect: an exported file reads back exactly, with its tags and passwords",
                  report.savedIDs.count == exported.count && report.items.allSatisfy { $0.outcome == .imported } && differences.isEmpty,
                  differences.joined(separator: ", "))
            await app.library.delete(report.savedIDs)
        } catch {
            check("redis connect: an exported file reads back exactly, with its tags and passwords", false, OpenConnection.message(error))
        }
        let chosen = RedisConnectionExportState(app: app, preselecting: flatID.map { [$0] } ?? [])
        let everyone = RedisConnectionExportState(app: app, preselecting: [])
        let target = folder.appendingPathComponent("chosen.json")
        await chosen.write(chosen.connections.map(\.id).filter(chosen.chosen.contains), to: target)
        let written = (try? Data(contentsOf: target)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [Any] }
        check("redis connect: Export checks the connections asked for (all of them when none is) and writes them",
              chosen.chosen == Set(flatID.map { [$0] } ?? []) && everyone.chosen == Set(app.library.connections.filter { $0.kind == .redis }.map(\.id))
                  && written?.count == 1 && chosen.problem == nil, chosen.problem ?? "")
        await app.library.delete(imported)
    }

    // MARK: Settings and shortcuts

    private static func checkRedisSettings() {
        let suite = "com.pugglesoft.PuggleDB.selftest-redis-settings"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let startedRight = settings.redisKeysToScan == 10_000 && settings.redisWorkbenchBatchSize == 5 && settings.redisCommandTimeoutSeconds == 30
            && settings.redisTimestampFormat == .system && settings.redisWorkbenchOptions.timeout == .seconds(30)
        settings.redisKeysToScan = 100
        settings.redisWorkbenchBatchSize = 0
        settings.redisCommandTimeoutSeconds = 0
        settings.redisTimestampFormat = .iso
        let reread = AppSettings(defaults: defaults)
        check("redis connect: Redis's settings start at their defaults, keep to their limits and are remembered",
              startedRight && settings.redisKeysToScan == RedisKeyScanner.minimumKeysToScan && settings.redisWorkbenchBatchSize == 1
                  && settings.redisWorkbenchOptions.batchSize == 1 && settings.redisWorkbenchOptions.timeout == nil && reread.redisKeysToScan == 500
                  && reread.redisCommandTimeoutSeconds == 0 && reread.redisTimestampFormat == .iso, "\(settings.redisKeysToScan) \(reread.redisKeysToScan)")
        let date = Date(timeIntervalSince1970: 1_700_000_000.125)
        settings.dateDisplay = .utc
        let written = RedisTimestampFormat.allCases.map { format -> String in
            settings.redisTimestampFormat = format
            return settings.redisTimestamp(date)
        }
        check("redis connect: Redis timestamps are written in the format and time zone chosen",
              written[1] == "2023-11-14 22:13:20.125" && written[2] == "22:13:20 14 Nov 2023" && written[3] == "14.11.2023 22:13:20" && written[0].contains("2023"),
              written.joined(separator: " | "))
    }

    private static func checkRedisShortcuts() {
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        // Shifted characters are written as the key and ⇧, as Keyboard Shortcuts writes them ("{" is ⇧[).
        let shifted: [String: String] = ["{": "[", "}": "]", "<": ",", ">": ".", "?": "/", ":": ";", "\"": "'", "|": "\\", "+": "=", "_": "-", "~": "`"]
        func shortcut(_ item: NSMenuItem) -> String {
            var modifiers = item.keyEquivalentModifierMask
            var key = item.keyEquivalent
            if key.lowercased() != key {
                modifiers.insert(.shift)
                key = key.lowercased()
            }
            if let unshifted = shifted[key] {
                modifiers.insert(.shift)
                key = unshifted
            }
            var text = ""
            if modifiers.contains(.control) { text += "⌃" }
            if modifiers.contains(.option) { text += "⌥" }
            if modifiers.contains(.shift) { text += "⇧" }
            if modifiers.contains(.command) { text += "⌘" }
            return text + (key == "\r" ? "↩" : key.uppercased())
        }
        let listed = KeyboardShortcutsSheet.groups.flatMap { $0.1 }.map { $0.1 }.joined(separator: " | ")
        let redisItems = (NSApp.mainMenu.map(items) ?? []).filter { item in
            guard let action = item.action, !item.keyEquivalent.isEmpty else { return false }
            return MenuBuilder.owners(of: action).contains(.redis)
        }
        let missing = redisItems.filter { !listed.contains(shortcut($0)) }.map { "\($0.title) \(shortcut($0))" }
        check("redis connect: Keyboard Shortcuts lists every shortcut a Redis window's menus have", !redisItems.isEmpty && missing.isEmpty,
              missing.joined(separator: ", "))
    }
}

/// A made-up sentinel for the self-test and screenshots: it watches two groups, "pugs" and "treats" (whose primary it
/// thinks is down), or only "pugs". Test Connection on a connection that isn't a Sentinel one finds the sentinel and its
/// groups; a Sentinel one reaches the group's primary. Nothing connects.
nonisolated struct SelfTestSentinelConnector: RedisConnector {
    /// The requests it was sent, the last one last.
    final class Log: @unchecked Sendable {
        // Unchecked: `requests` is only touched under `lock`.
        private let lock = NSLock()
        private var requests: [RedisConnectionRequest] = []

        var last: RedisConnectionRequest? { lock.withLock { requests.last } }

        func record(_ request: RedisConnectionRequest) {
            lock.withLock { requests.append(request) }
        }
    }

    let log: Log
    /// How many groups it watches: 1 or 2.
    var groups = 2

    static let allGroups = [
        RedisSentinelGroup(name: "pugs", primary: RedisNode(host: "10.0.0.5", port: 6379), replicaCount: 2, sentinelCount: 3, flags: ["master"]),
        RedisSentinelGroup(name: "treats", primary: RedisNode(host: "10.0.0.9", port: 6379), replicaCount: 1, sentinelCount: 3, flags: ["master", "s_down"]),
    ]

    func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        log.record(request)
        let node = RedisNode(host: request.profile.hosts.first?.host ?? "sentinel.cache.example", port: request.profile.hosts.first?.port ?? 26379)
        progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to \(node.address)."))
        progress(ConnectionTestStep(kind: .authenticating, outcome: .succeeded, detail: "Signed in."))
        let server = RedisServerInfo(version: RedisVersion(7, 2, 4), mode: .sentinel)
        if request.profile.deployment == .sentinel {
            let group = Self.allGroups.first { $0.name == request.profile.sentinel?.group } ?? Self.allGroups[0]
            return RedisTestResult(server: RedisServerInfo(version: RedisVersion(7, 2, 4)),
                                   topology: .sentinel(group: group.name, primary: group.primary, replicas: [], sentinels: [node]))
        }
        progress(ConnectionTestStep(kind: .discovering, outcome: .succeeded, detail: "A sentinel."))
        progress(ConnectionTestStep(kind: .listingDatabases, outcome: .skipped, detail: "Not needed: a sentinel holds no keys."))
        return RedisTestResult(server: server, topology: .standalone(node), sentinelGroups: Array(Self.allGroups.prefix(groups)))
    }

    func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession {
        throw DatabaseError.connection(message: "The self-test’s made-up sentinel can’t be connected to.")
    }

    func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] {
        log.record(request)
        return Array(Self.allGroups.prefix(groups))
    }
}
#endif
