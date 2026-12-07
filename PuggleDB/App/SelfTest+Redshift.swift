#if DEBUG
import AppKit
import PuggleDBKit

/// Amazon Redshift's checks, against the made-up account (`SampleRedshift`), with no real one: the kind, the made-up
/// account's answers, signing in to it (and failing to: a host that can't be reached, a wrong password, a database that
/// isn't there), a Redshift window signed in to it, and the menu bar; then each area's checks in that window
/// (`checkRedshift<Area>`, in `SelfTest+Redshift<Area>.swift`). Part of the main self-test (`-DBSelfTest YES`, or
/// `-DBSelfTestOnly redshift`); check names start "redshift". `-DBSelfTestRedshiftAreas session,catalog` runs only those
/// areas' checks in the window, as it does in the live self-test; the kind, the stand-in's line, the answers, the
/// sign-ins, the addresses and the menu bar are always checked.
extension SelfTest {
    static func checkRedshiftOffline(app: AppModel, from mongoWindow: MainWindowController) async {
        if let named = redshiftNamedAreas {
            print("SELFTEST AREAS \(redshiftAreaOrder.filter(named.contains).joined(separator: ","))")
            check("redshift areas: -DBSelfTestRedshiftAreas names only the self-test’s areas", redshiftUnknownAreas.isEmpty,
                  "\(redshiftUnknownAreas.joined(separator: ",")) not among \(redshiftAreaOrder.joined(separator: ","))")
        }
        checkRedshiftKind(app: app)
        checkRedshiftStandInLine()
        checkRedshiftAnswers()
        await checkRedshiftSignIns()
        await checkRedshiftWindow(app: app, from: mongoWindow)
        checkRedshiftMenus(from: mongoWindow)
    }

    // MARK: The areas

    /// Every area's offline checks, in the order they run in the made-up account's window. `-DBSelfTestRedshiftAreas`
    /// names them as it names the live self-test's (`redshiftLiveAreaOrder`, which has "window", and the others only once
    /// their live checks pass).
    static let redshiftAreaOrder = ["session", "console", "code", "catalog", "ddl", "query", "transfer", "ops", "health", "access", "sharing",
                                    "cluster", "signin"]

    /// The areas `-DBSelfTestRedshiftAreas` names (a comma-separated list such as "session" or "session,catalog"), or nil
    /// when it isn't given and every area runs. The offline self-test and the live one read it alike.
    static let redshiftNamedAreas: Set<String>? = UserDefaults.standard.string(forKey: "DBSelfTestRedshiftAreas").map { list in
        Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    /// The names `-DBSelfTestRedshiftAreas` gives that neither self-test has, so that a misspelt area fails instead of
    /// passing by checking nothing.
    static var redshiftUnknownAreas: [String] {
        (redshiftNamedAreas ?? []).subtracting(redshiftAreaOrder).subtracting(redshiftLiveAreaOrder).sorted()
    }

    /// Whether this run checks `area` in the made-up account's window: when `-DBSelfTestRedshiftAreas` names it, or
    /// isn't given.
    static func checksRedshiftArea(_ area: String) -> Bool {
        redshiftNamedAreas?.contains(area) ?? true
    }

    // MARK: Waiting for a window to go quiet

    /// How long, in seconds, `waitForRedshiftQuiet` lets a window go on reading by itself before it fails: well past a
    /// slow main actor's loading, short of a list that reads by itself over and over.
    static let redshiftQuietLimit = 10.0

    /// Waits until a Redshift window on the made-up account (`SampleRedshift`) has stopped reading by itself, so that a
    /// check of what's sent next, or that nothing is, sees only what it caused and never the tail of a sign-in or a
    /// refresh. Call it at the start of such a check, before it clears the recorder.
    ///
    /// The window is quiet once each of its signed-in connections' explorers has read its top rows and its Databases
    /// folder (which opens by itself, once a connection signs in beside the window too), no row is being read, no open
    /// row is waiting to be read, and the made-up account has then been sent nothing for half a second. It prints how
    /// long that took (`SELFTEST NOTE <area>: quiet <moment> after N s of the 10 s allowed`). It fails, as a check named
    /// for `area` and `moment`, when `redshiftQuietLimit` runs out first, listing the statements still being sent and
    /// what's still unread; when an explorer couldn't read its top rows or its Databases folder, in the server's words;
    /// and when one of the window's connections was lost or signed in again meanwhile (which reads its explorer again),
    /// naming it. True when the window fell quiet, read, with the same sessions it started with.
    @discardableResult
    static func waitForRedshiftQuiet(_ window: RedshiftWindowController, _ area: String, _ moment: String) async -> Bool {
        let recorder = SampleRedshift.recorder
        let sessions = redshiftWindowSessions(in: window)
        let began = ContinuousClock.now
        let deadline = began + .seconds(redshiftQuietLimit)
        let before = recorder.sentSQL.count
        var seen = before
        var lastSent = began
        var took: Duration?
        while took == nil && ContinuousClock.now < deadline {
            let count = recorder.sentSQL.count
            if count != seen {
                seen = count
                lastSent = .now
            }
            if ContinuousClock.now - lastSent >= .milliseconds(500) && redshiftUnread(in: window).isEmpty {
                took = ContinuousClock.now - began
            } else {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        let limit = Int(redshiftQuietLimit)
        let seconds = took.map { String(format: "%.1f", Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18) }
        print("SELFTEST NOTE \(area): quiet \(moment) after \(seconds ?? "more than \(limit)") s of the \(limit) s allowed")
        fflush(stdout)
        let again = redshiftSignedInAgain(since: sessions, in: window)
        let unreadable = redshiftUnreadable(in: window)
        guard took == nil || !again.isEmpty || !unreadable.isEmpty else { return true }
        var problems: [String] = []
        if took == nil {
            let sent = recorder.sentSQL
            let during = sent.count >= before ? Array(sent.dropFirst(before)) : sent
            problems.append("still sent, \(during.count) statements while waiting, the last: " + during.suffix(12).joined(separator: " | "))
            let unread = redshiftUnread(in: window)
            if !unread.isEmpty { problems.append("still unread: " + unread.joined(separator: ", ")) }
        }
        if !unreadable.isEmpty { problems.append("couldn’t read " + unreadable.joined(separator: "; ")) }
        if !again.isEmpty { problems.append("lost or signed in again while waiting, which reads the explorer again: " + again.joined(separator: ", ")) }
        check("\(area): the window falls quiet \(moment) within \(limit) s, its explorer read, with none of its connections lost or signed in again", false,
              problems.joined(separator: " / "))
        return false
    }

    /// Each of a window's connections' sessions now, by connection, to tell afterwards whether one was lost or signed in
    /// again (`redshiftSignedInAgain`).
    static func redshiftWindowSessions(in window: RedshiftWindowController) -> [ConnectionProfile.ID: ObjectIdentifier] {
        var sessions: [ConnectionProfile.ID: ObjectIdentifier] = [:]
        for connection in window.workspace.connections {
            if let session = connection.session { sessions[connection.id] = ObjectIdentifier(session) }
        }
        return sessions
    }

    /// The names of a window's connections that had a session in `before` (`redshiftWindowSessions`) and now have none,
    /// or another: lost, or signed in again, either of which has the explorer read everything again by itself.
    static func redshiftSignedInAgain(since before: [ConnectionProfile.ID: ObjectIdentifier], in window: RedshiftWindowController) -> [String] {
        let now = redshiftWindowSessions(in: window)
        return window.workspace.connections.filter { connection in before[connection.id].map { $0 != now[connection.id] } ?? false }.map(\.name)
    }

    /// What a window's explorer couldn't read of what it reads by itself, in the server's words: a signed-in connection's
    /// top rows (`explorerErrors[""]`) and its Databases folder (`explorerErrors["databases"]`); empty when it read them.
    private static func redshiftUnreadable(in window: RedshiftWindowController) -> [String] {
        var unreadable: [String] = []
        for connection in window.workspace.connections where connection.session != nil {
            if let error = connection.explorerErrors[""] { unreadable.append("\(connection.name)’s top rows: \(error)") }
            for root in connection.explorerRoots ?? [] where root.kind == RedshiftExplorerKind.databases.rawValue {
                if let error = connection.explorerErrors[root.id] { unreadable.append("\(connection.name)’s \(root.title) folder: \(error)") }
            }
        }
        return unreadable
    }

    /// What a window's explorer still has to read by itself: a signed-in connection's top rows and Databases folder when
    /// they aren't read, the rows being read, and open rows whose children aren't read; empty when there's nothing.
    private static func redshiftUnread(in window: RedshiftWindowController) -> [String] {
        let workspace = window.workspace, explorer = window.explorer
        var unread: [String] = []
        for connection in workspace.connections where connection.session != nil {
            if let roots = connection.explorerRoots {
                for root in roots where root.kind == RedshiftExplorerKind.databases.rawValue
                    && connection.explorerChildren[root.id] == nil && connection.explorerErrors[root.id] == nil {
                    unread.append("\(connection.name): its \(root.title) folder")
                }
            } else if connection.explorerErrors[""] == nil {
                unread.append("\(connection.name): its top rows")
            }
            if connection.isLoadingDatabases { unread.append("\(connection.name): its databases (reading)") }
            unread += connection.loadingNodes.sorted().map { "\(connection.name): \($0.isEmpty ? "its top rows" : $0) (reading)" }
        }
        func visit(_ items: [RelationalExplorerItem]) {
            for item in items where explorer.isExpanded(item) {
                if case .node(let id, let node) = item.kind, node.isExpandable, let connection = workspace.connection(id), connection.session != nil,
                   connection.explorerChildren[node.id] == nil, connection.explorerErrors[node.id] == nil {
                    unread.append("\(connection.name): \(node.id)")
                }
                visit(explorer.childItems(of: item))
            }
        }
        visit(explorer.childItems(of: nil))
        return unread
    }

    // MARK: The kind

    private static func checkRedshiftKind(app: AppModel) {
        let kind = DatabaseKind.redshift
        check("redshift: Amazon Redshift is offered in New Connection, and opens in Redshift windows through its connector",
              DatabaseKind.offered.contains(kind) && kind.isSupported && kind.windowKind == .redshift && app.relationalConnector(for: kind) != nil
                  && DatabaseWindowController.frameAutosaveName(for: kind) == "PuggleDBRedshiftWindow")
    }

    // MARK: The live self-test's launch options

    /// `-DBRedshiftStandIn`'s line, as the local Redshift stand-in prints it, gives the live self-test the stand-in's
    /// endpoints and ports, its user, its fake AWS endpoint and identity providers, its test keys and its CA; a line
    /// from an older stand-in, without them, still gives the endpoints.
    private static func checkRedshiftStandInLine() {
        let clusterHost = "puggledb-test.c0ffee123abc.us-east-1.redshift.amazonaws.com"
        let workgroupHost = "puggledb-wg.123456789012.us-east-1.redshift-serverless.amazonaws.com"
        let ca = "-----BEGIN CERTIFICATE-----\nMIIBstandin\n-----END CERTIFICATE-----\n"
        let pausedHost = "puggledb-paused.c0ffee123abc.us-east-1.redshift.amazonaws.com"
        // As the stand-in prints it: a paused cluster nothing may reach is left out of the host map, and a workgroup's
        // status is in capitals, as AWS writes it.
        let full: [String: Any] = [
            "endpoints": [["host": pausedHost, "port": 54_000, "target": "puggledb-paused", "deployment": "provisioned", "status": "paused"],
                          ["host": clusterHost, "port": 54_001, "target": "puggledb-test", "deployment": "provisioned", "status": "available"],
                          ["host": workgroupHost, "port": 54_002, "target": "puggledb-wg", "deployment": "serverless", "status": "AVAILABLE"]],
            "hostMap": [clusterHost: "127.0.0.1:54001", workgroupHost: "127.0.0.1:54002"],
            "users": [["name": "admin", "password": "first", "passwordForm": "md5", "isSuperuser": true],
                      ["name": "puggle", "password": "pug", "passwordForm": "sha256", "isSuperuser": false]],
            "identityProviders": [["name": "puggle_entra", "type": "azure", "namespace": "aad"]],
            "database": "dev", "region": "us-east-1", "account": "123456789012", "build": "1.0.0",
            "accessKeyID": "AKIASTANDINTEST00001", "secretAccessKey": "not-a-real-secret",
            "awsURL": "http://127.0.0.1:52010", "identityProviderURL": "http://127.0.0.1:52011", "caPEM": ca,
            "aws": ["samlLoginURL": "http://127.0.0.1:52011/saml/start", "region": "us-east-1", "secretName": "puggle-cluster"],
        ]
        let older: [String: Any] = ["endpoints": [["host": clusterHost, "port": 54_001]], "users": [["name": "puggle", "password": "pug"]], "database": "dev"]
        func line(_ object: [String: Any]) -> DebugLaunchOptions.RedshiftStandInLine? {
            let json = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return DebugLaunchOptions.redshiftStandInLine(json.base64EncodedString())
        }
        let given = line(full)
        let old = line(older)
        func connection(_ line: DebugLaunchOptions.RedshiftStandInLine?, _ deployment: RedshiftDeployment, database: String? = nil) -> RedshiftProfile? {
            DebugLaunchOptions.redshiftStandInConnection("Stand-In", database: database, deployment: deployment, url: nil, line: line)?.redshift
        }
        let cluster = connection(given, .provisioned)
        let workgroup = connection(given, .serverless, database: "analytics")
        let map = given?.hostMap ?? [:]
        check("redshift: -DBRedshiftStandIn’s line maps the stand-in’s endpoints to its ports, and gives its fake AWS endpoint, identity providers, keys and names",
              map.count == 2 && map[clusterHost]?.host == "127.0.0.1" && map[clusterHost]?.port == 54_001 && map[workgroupHost]?.port == 54_002
                  && map[pausedHost] == nil && given?.endpoints.map(\.target) == ["puggledb-paused", "puggledb-test", "puggledb-wg"]
                  && given?.awsURL?.absoluteString == "http://127.0.0.1:52010" && given?.identityProviderURL?.absoluteString == "http://127.0.0.1:52011"
                  && given?.accessKeyID == "AKIASTANDINTEST00001" && given?.secretAccessKey == "not-a-real-secret"
                  && given?.region == "us-east-1" && given?.account == "123456789012" && given?.identityProviders.first?.namespace == "aad"
                  && given?.users.first?.isSuperuser == true && given?.user?.passwordForm == "sha256"
                  && given?.aws?.samlLoginURL == "http://127.0.0.1:52011/saml/start" && given?.aws?.secretName == "puggle-cluster" && given?.aws?.oidcIssuer == "",
              "\(map.keys.sorted()) \(given?.awsURL?.absoluteString ?? "no AWS endpoint") \(given?.aws?.samlLoginURL ?? "no AWS names")")
        check("redshift: the live self-test signs in to the stand-in’s available cluster or its workgroup as puggle, at Redshift’s port, trusting the stand-in’s CA",
              cluster?.host == clusterHost && cluster?.port == RedshiftProfile.defaultPort && cluster?.deployment == .provisioned && cluster?.user == "puggle"
                  && cluster?.database == "dev" && cluster?.tls.caCertificate?.pem == ca && given?.user?.password == "pug"
                  && workgroup?.host == workgroupHost && workgroup?.deployment == .serverless && workgroup?.database == "analytics",
              "\(cluster?.host ?? "no cluster") \(cluster?.user ?? "") \(workgroup?.host ?? "no workgroup")")
        let authority = CACertificate(fileName: "Redshift Stand-In CA.pem", pem: ca)
        let connector = RedshiftWindowConnector(base: RedshiftConnector(), standInAuthority: authority)
        var own = SampleRedshift.connection()
        if var profile = own.redshift {
            profile.tls.caCertificate = CACertificate(fileName: "Company CA.pem", pem: "-----BEGIN CERTIFICATE-----\nMIIBcompany\n-----END CERTIFICATE-----\n")
            own.settings = .redshift(profile)
        }
        let alone = connector.trusted(SampleRedshift.connection(), whileMapped: true).redshift?.tls.caCertificate
        let beside = connector.trusted(own, whileMapped: true).redshift?.tls.caCertificate
        let unmapped = connector.trusted(SampleRedshift.connection(), whileMapped: false).redshift?.tls.caCertificate
        check("redshift: in the live self-test, connections trust the stand-in’s CA beside their own while its names are mapped, and only then",
              alone == authority && beside?.fileName == "Company CA.pem" && beside?.pem.hasPrefix("-----BEGIN CERTIFICATE-----\nMIIBcompany") == true
                  && beside?.pem.contains(ca) == true && connector.trusted(own, whileMapped: true) == connector.trusted(connector.trusted(own, whileMapped: true), whileMapped: true)
                  && unmapped == nil,
              "\(alone?.fileName ?? "none") \(beside?.fileName ?? "none") \(unmapped?.fileName ?? "none")")
        check("redshift: an older stand-in’s line, without a host map, AWS, identity providers or a CA, still gives its endpoint and user",
              old?.hostMap[clusterHost]?.port == 54_001 && old?.awsURL == nil && old?.aws == nil && old?.caPEM == "" && old?.endpoints.first?.isAvailable == true
                  && old?.identityProviders.isEmpty == true && connection(old, .provisioned)?.host == clusterHost && connection(old, .serverless) == nil,
              "\(old.map { "\($0.endpoints.count) endpoints" } ?? "no line")")
    }

    // MARK: The made-up account's answers

    /// The made-up account answers as Redshift does, so the areas' checks can count on it.
    private static func checkRedshiftAnswers() {
        var state = SampleRedshiftSessionState(database: "dev", user: SampleRedshift.user, deployment: .provisioned, processID: 1_073_911_001)
        func answer(_ sql: String) -> [RelationalEvent] { SampleRedshiftData.answer(to: sql, state: &state) }
        func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
            events.flatMap { event -> [RelationalRow] in
                if case .rows(let batch) = event { return batch.rows }
                return []
            }
        }
        func columns(_ events: [RelationalEvent]) -> [String] {
            events.flatMap { event -> [String] in
                if case .columns(let columns) = event { return columns.map(\.name) }
                return []
            }
        }
        func errorCode(_ events: [RelationalEvent]) -> String? {
            for event in events {
                if case .message(let message) = event, message.severity == .error { return message.code }
            }
            return nil
        }

        let version = rows(answer("SELECT version()")).first?.first ?? nil
        let facts = rows(answer("select current_database(), current_user, pg_backend_pid()")).first ?? []
        check("redshift sample: version() names Redshift's release on PostgreSQL 8.0.2, and the session knows its database, user and process",
              version?.hasPrefix("PostgreSQL 8.0.2 ") == true && version?.hasSuffix("Redshift " + SampleRedshiftData.version) == true
                  && facts == ["dev", "puggle", "1073911001"], "\(version ?? "nil") \(facts)")

        let schemaBefore = rows(answer("SELECT current_schema()")).first?.first ?? nil
        let set = answer("SET search_path TO sales, public")
        let path = rows(answer("SHOW search_path")).first?.first ?? nil
        let schemaAfter = rows(answer("SELECT current_schema()")).first?.first ?? nil
        let bare = rows(answer("SELECT * FROM regions ORDER BY code DESC"))
        _ = answer("RESET search_path")
        check("redshift sample: SET search_path changes SHOW search_path, current_schema() and where a bare name is looked for, and RESET puts it back",
              schemaBefore == "public" && errorCode(set) == nil && path == "sales, public" && schemaAfter == "sales" && bare.first?.first == "US"
                  && rows(answer("SHOW search_path")).first?.first == "$user, public", "\(path ?? "nil") \(schemaAfter ?? "nil") \(bare)")

        let page = answer(#"SELECT "id", "name" FROM "dev"."public"."customers" WHERE city = 'Portland' ORDER BY id DESC LIMIT 1 OFFSET 0"#)
        let count = rows(answer("SELECT count(*) FROM public.customers")).first?.first ?? nil
        check("redshift sample: a table's page has the columns it names, filtered, sorted and cut to its LIMIT, and count(*) counts its rows",
              columns(page) == ["id", "name"] && rows(page) == [["3", "Noodle"]] && count == "3", "\(columns(page)) \(rows(page)) \(count ?? "nil")")

        let leader = answer("SELECT current_schema(), id FROM customers")
        let infos = leader.filter { if case .message(let message) = $0 { message.severity == .info } else { false } }
        check("redshift sample: a leader-node-only function beside a table gets an INFO notice, then Redshift's 0A000",
              infos.count == 1 && errorCode(leader) == "0A000")

        check("redshift sample: an unknown table gets 42P01, a write to a shared database's table is refused, and a statement it doesn't know gets 42601",
              errorCode(answer("SELECT * FROM nowhere")) == "42P01" && errorCode(answer("DELETE FROM marketing_share.public.campaigns")) == "0A000"
                  && errorCode(answer("FROB the cluster")) == "42601")

        let begun = answer("BEGIN")
        let failed = answer("SELECT * FROM nowhere")
        let refused = answer("SELECT 1")
        let rolledBack = answer("ROLLBACK")
        check("redshift sample: an error fails the transaction it's in, which takes nothing more until ROLLBACK",
              begun.contains(.transactionStatus(.inTransaction)) && failed.contains(.transactionStatus(.failed)) && errorCode(refused) == "25P02"
                  && rolledBack.contains(.transactionStatus(.idle)) && state.transactionStatus == .idle)

        _ = answer("BEGIN")
        let vacuum = answer("VACUUM customers")
        _ = answer("ROLLBACK")
        _ = answer("BEGIN")
        let truncate = answer("TRUNCATE events")
        check("redshift sample: VACUUM can't run inside a transaction block, and TRUNCATE commits the transaction it runs in",
              errorCode(vacuum) == "25001" && truncate.contains(.transactionStatus(.idle)) && state.transactionStatus == .idle
                  && errorCode(answer("VACUUM customers")) == nil)

        _ = answer("BEGIN")
        let externalSchema = answer("CREATE EXTERNAL SCHEMA lake FROM DATA CATALOG DATABASE 'pugshop_lake' IAM_ROLE 'arn:aws:iam::123456789012:role/lake'")
        let partition = answer("ALTER TABLE spectrum.page_views ADD PARTITION (day = '2026-03-04') LOCATION 's3://pugshop-lake/page_views/day=2026-03-04/'")
        _ = answer("ROLLBACK")
        _ = answer("BEGIN")
        let library = answer("CREATE LIBRARY pugs LANGUAGE plpythonu FROM 's3://pugshop-lake/pugs.zip' IAM_ROLE 'arn:aws:iam::123456789012:role/lake'")
        _ = answer("ROLLBACK")
        check("redshift sample: a transaction takes CREATE EXTERNAL SCHEMA, but not a change to an external table or CREATE LIBRARY, as RedshiftDDLTransactions lists them",
              errorCode(externalSchema) == nil && errorCode(partition) == "25001" && errorCode(library) == "25001" && state.transactionStatus == .idle,
              "\(externalSchema) \(partition) \(library)")

        let update = answer("UPDATE customers SET city = 'Salem' WHERE city = 'Portland'")
        let insert = answer("INSERT INTO orders (id, customer_id, total) VALUES (104, 2, 1.50), (105, 3, '2,50')")
        check("redshift sample: UPDATE, DELETE and INSERT say how many rows they change",
              update == [.rowsAffected(2, summary: "UPDATE 2")] && insert == [.rowsAffected(2, summary: "INSERT 0 2")]
                  && answer("DELETE FROM customers WHERE id = 1") == [.rowsAffected(1, summary: "DELETE 1")], "\(update) \(insert)")
    }

    // MARK: Signing in

    private static func checkRedshiftSignIns() async {
        let connector = SampleRedshift.connector
        func refusal(_ saved: SavedConnection, password: String = "pw") async -> String {
            do {
                let session = try await connector.connect(saved, secrets: ConnectionSecrets(password: password))
                await session.disconnect()
                return ""
            } catch {
                return (error as? LocalizedError)?.errorDescription ?? "\(error)"
            }
        }
        let unreachable = await refusal(SampleRedshift.connection(host: SampleRedshift.unreachableHost))
        let wrongPassword = await refusal(SampleRedshift.connection(), password: SampleRedshift.wrongPassword)
        let missing = await refusal(SampleRedshift.connection(database: "nowhere"))
        check("redshift sample: the made-up cluster can't be reached at its unreachable host, refuses a wrong password and a database that isn't there, in Redshift's words",
              unreachable.contains(SampleRedshift.unreachableHost) && wrongPassword.contains("password authentication failed")
                  && missing.contains("database \"nowhere\" does not exist"), "\(unreachable) | \(wrongPassword) | \(missing)")

        SampleRedshift.recorder.clear()
        guard let session = try? await connector.connect(SampleRedshift.connection(deployment: .serverless), secrets: ConnectionSecrets(password: "pw"))
            as? any RedshiftSession else {
            check("redshift sample: the made-up workgroup signs in", false)
            return
        }
        let databases = (try? await session.databases().map(\.name)) ?? []
        let dev = try? await session.openRedshiftConnection(to: "")
        let analytics = try? await session.openRedshiftConnection(to: "analytics")
        check("redshift sample: the made-up workgroup signs in as Serverless with Redshift's dialect, lists its databases, and opens a connection to one database at a time",
              session.isServerless && session.dialect is RedshiftDialect && session.kind == .redshift && databases == ["analytics", "dev", "marketing_share"]
                  && SampleRedshift.recorder.openedDatabases == ["dev", "analytics"] && dev?.processID != analytics?.processID
                  && SampleRedshift.recorder.sentSQL.isEmpty,
              "\(databases) \(SampleRedshift.recorder.openedDatabases) \(SampleRedshift.recorder.sentSQL)")
        await dev?.close()
        await analytics?.close()
        await session.disconnect()
    }

    // MARK: A Redshift window

    private static func checkRedshiftWindow(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window else { return }
        let saved = SampleRedshift.connection("Self-Test Redshift")
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pw"))
        SampleRedshift.recorder.clear()
        let controller = app.connect(saved, from: mongoNSWindow, inNewWindow: false) as? RedshiftWindowController
        if let controller, let nsWindow = controller.window, let open = controller.workspace.connection(saved.id) {
            let connected = await waitFor(15) { open.redshiftSession != nil && open.databases != nil }
            check("redshift window: a Redshift connection chosen in a MongoDB window signs in in a Redshift window of its own, which lists its databases",
                  connected && controller.kind == .redshift && app.redshiftWindows.contains { $0 === controller }
                      && open.databases?.map(\.name) == ["analytics", "dev", "marketing_share"] && open.redshiftProfile?.database == "dev"
                      && nsWindow.frameAutosaveName == "PuggleDBRedshiftWindow",
                  "\(open.state) \(open.databases?.map(\.name) ?? []) \(open.databasesError ?? "")")
            checkRedshiftAddresses(in: controller.workspace)
            if connected {
                // Each area's checks, as far as `-DBSelfTestRedshiftAreas` allows.
                if checksRedshiftArea("session") { await checkRedshiftSession(controller, open: open) }
                if checksRedshiftArea("console") { await checkRedshiftConsole(controller, open: open) }
                if checksRedshiftArea("code") { await checkRedshiftCode(controller, open: open) }
                if checksRedshiftArea("catalog") { await checkRedshiftCatalog(controller, open: open) }
                if checksRedshiftArea("ddl") { await checkRedshiftDDL(controller, open: open) }
                if checksRedshiftArea("query") { await checkRedshiftQuery(controller, open: open) }
                if checksRedshiftArea("transfer") { await checkRedshiftTransfer(controller, open: open) }
                if checksRedshiftArea("ops") { await checkRedshiftOps(controller, open: open) }
                if checksRedshiftArea("health") { await checkRedshiftHealth(controller, open: open) }
                if checksRedshiftArea("access") { await checkRedshiftAccess(controller, open: open) }
                if checksRedshiftArea("sharing") { await checkRedshiftSharing(controller, open: open) }
                if checksRedshiftArea("cluster") { await checkRedshiftCluster(controller, open: open) }
                if checksRedshiftArea("signin") { await checkRedshiftSignIn(controller, open: open) }
            }
            controller.workspace.disconnect(saved.id)
            nsWindow.close()
        } else {
            check("redshift window: a Redshift connection opens in a Redshift window", false, "\(app.windows.map(\.kind))")
        }
        await app.library.delete([saved.id])
        MenuBuilder.follow(.mongoDB)
        mongoWindow.bringForward()
    }

    /// Where a Redshift connection's server is, as the explorer and its Details pane say: its endpoint, or for one that AWS
    /// finds by its cluster's identifier or its workgroup's name (it has no host), that in its Region.
    private static func checkRedshiftAddresses(in workspace: RelationalWorkspaceModel) {
        func open(_ saved: SavedConnection) -> RelationalOpenConnection { RelationalOpenConnection(saved: saved, workspace: workspace) }
        let cluster = open(SavedConnection(redshift: RedshiftProfile(name: "Found by AWS", clusterIdentifier: "examplecluster", region: "us-west-2",
                                                                     authentication: .iam(RedshiftIAMSettings()))))
        let workgroup = open(SavedConnection(redshift: RedshiftProfile(name: "Found by AWS", deployment: .serverless, workgroupName: "pugshop",
                                                                       region: "us-west-2", authentication: .iam(RedshiftIAMSettings()))))
        let endpoint = open(SampleRedshift.connection())
        check("redshift window: a connection AWS finds by its cluster or workgroup says which, in its Region, where the server shows; one with an endpoint says that",
              cluster.address == "examplecluster in us-west-2" && cluster.serverDescription == cluster.address && workgroup.address == "pugshop in us-west-2"
                  && endpoint.address == SampleRedshift.clusterHost && endpoint.serverDescription == SampleRedshift.clusterHost,
              "\(cluster.address) | \(workgroup.address) | \(endpoint.address)")
    }

    // MARK: The menu bar

    private static func checkRedshiftMenus(from mongoWindow: MainWindowController) {
        defer {
            MenuBuilder.follow(.mongoDB)
            mongoWindow.bringForward()
        }
        typealias Q = RelationalWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.redshift)
        let all = NSApp.mainMenu.map(items) ?? []
        func menuItem(_ action: Selector) -> NSMenuItem? { all.first { $0.action == action } }
        func shown(_ action: Selector) -> Bool { menuItem(action)?.isHidden == false }
        func menuTitle(holding action: Selector) -> String? {
            NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == action } == true }?.title
        }
        let names: [(Selector, String)] = [
            (#selector(Q.runQuery(_:)), "Run Statement"), (#selector(Q.runScript(_:)), "Run All"), (#selector(Q.insertDocument(_:)), "Add Row"),
            (#selector(Q.countDocuments(_:)), "Count Rows"), (#selector(Q.clearQuery(_:)), "Clear Filter"),
            (#selector(Q.openSelectedCollection(_:)), "Open Table in New Tab"), (#selector(Q.newConsole(_:)), "New Console"),
        ]
        let misnamed = names.filter { menuItem($0.0)?.title != $0.1 || !shown($0.0) }.map { menuItem($0.0)?.title ?? "\($0.0)" }
        check("redshift menus: a Redshift window’s menu bar has Table and Row menus, and names the shared commands as SQL windows do",
              menuTitle(holding: #selector(Q.showStructure(_:))) == "Table" && menuTitle(holding: #selector(Q.submitChanges(_:))) == "Row" && misnamed.isEmpty,
              misnamed.joined(separator: ", "))
        let unused = RedshiftWindowController.unusedSharedCommands
        let showing = unused.filter { menuItem($0)?.isHidden == false }.map { "\($0)" }
        check("redshift menus: …and hides the shared commands Redshift has no use for: batches, script commands, client statistics, Check Syntax and plans sent with a run, keeping Session Options… for the query group",
              showing.isEmpty && unused.contains(#selector(Q.runBatch(_:))) && unused.contains(#selector(Q.checkSyntax(_:)))
                  && !unused.contains(#selector(Q.showSessionOptions(_:))) && shown(#selector(Q.showSessionOptions(_:))),
              showing.joined(separator: ", "))
    }
}
#endif
