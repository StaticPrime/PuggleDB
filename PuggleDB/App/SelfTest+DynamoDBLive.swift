#if DEBUG
import AppKit
import CryptoKit
import os
import PuggleDBKit

/// What every area's live checks are given: the app, a DynamoDB window signed in to the stand-in's account with its test
/// access key, the stand-in's line, and the run's own table of orders.
struct DynamoDBLiveRun {
    let app: AppModel
    let controller: DynamoDBWindowController
    let window: NSWindow
    let open: DynamoDBOpenConnection
    let session: DynamoDBSession
    let line: DebugLaunchOptions.DynamoDBStandInLine
    /// What this run's names end with, eight random characters, so a run never meets another's tables.
    let tag: String
    /// The run's orders: keyed by customerId and orderDate, with the global index status-index, and six orders made before
    /// the window opened (`SelfTest.dynamoDBLiveOrders`).
    let orders: String

    /// A name for a table an area makes: "puggledb-app-<label>-<tag>".
    func table(_ label: String) -> String { "puggledb-app-\(label)-\(tag)" }
}

/// The Amazon DynamoDB live self-test, against the local DynamoDB stand-in over DynamoDB local, started as the README's
/// Tests section says: `-DBSelfTestDynamoDB YES -DBDynamoDBStandIn <the stand-in's line>`
/// (DebugLaunchOptions+DynamoDBLive.swift). AWS's requests go to the stand-in's front, signed for AWS's own names,
/// exactly as they'd go to AWS: nothing reaches AWS. It makes the run's table of orders, opens a DynamoDB window signed
/// in with the stand-in's test access key, and runs each area's live checks there (`dynamoDBLiveAreaChecks`);
/// `-DBSelfTestDynamoDBAreas window,items` runs only those. Each area has three minutes
/// (`-DBSelfTestDynamoDBAreaSeconds` sets another limit): one still running then fails and is stopped, and the run goes
/// on to the next. What the run made is deleted at the end. The stand-in's control endpoint is only ever sent commands
/// scoped to the run's own tables or keys. It needs nothing in front, so it runs behind other apps. Check names start
/// "dynamodb live".
///
///     PuggleDB -DBSelfTestDynamoDB YES -DBDynamoDBStandIn "$PUGGLEDB_LIVE_DYNAMODB_STANDIN" -ApplePersistenceIgnoreState YES
extension SelfTest {
    /// Whether this run is the DynamoDB live self-test.
    static let runsDynamoDBLive = UserDefaults.standard.bool(forKey: "DBSelfTestDynamoDB")

    /// Every area's live checks, in the order the run checks them (the offline areas' order).
    private static let dynamoDBLiveAreaChecks: [(area: String, checks: @MainActor (DynamoDBLiveRun) async -> Void)] = [
        ("window", checkDynamoDBLiveWindow), ("connect", checkDynamoDBLiveConnect), ("items", checkDynamoDBLiveItems),
        ("console", checkDynamoDBLiveConsole), ("data", checkDynamoDBLiveData), ("tables", checkDynamoDBLiveTables),
        ("ops", checkDynamoDBLiveOps), ("dax", checkDynamoDBLiveDAX),
    ]

    /// How long, in seconds, one area's live checks may run: three minutes, or what `-DBSelfTestDynamoDBAreaSeconds` gives.
    static let dynamoDBLiveAreaLimit: Double = {
        let seconds = UserDefaults.standard.double(forKey: "DBSelfTestDynamoDBAreaSeconds")
        return seconds > 0 ? seconds : 180
    }()

    static func runDynamoDBLiveIfRequested(_ delegate: AppDelegate) {
        guard runsDynamoDBLive else { return }
        // AWS's names go to the stand-in before anything connects.
        DebugLaunchOptions.applyDynamoDBStandIn()
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB DynamoDB self-test")
        Task { @MainActor in
            await runDynamoDBLive(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runDynamoDBLive(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let line = DebugLaunchOptions.dynamoDBStandIn, let front = line.awsURL, !line.accessKeyID.isEmpty else {
            check("dynamodb live window: the self-test is given the stand-in’s line (-DBDynamoDBStandIn)", false)
            return
        }
        let order = dynamoDBLiveAreaChecks.map(\.area)
        print("SELFTEST AREAS \(order.filter(checksDynamoDBArea).joined(separator: ","))")
        if let named = dynamoDBNamedAreas {
            let unknown = named.subtracting(order).sorted()
            check("dynamodb live areas: -DBSelfTestDynamoDBAreas names only the self-test’s areas", unknown.isEmpty,
                  "\(unknown.joined(separator: ",")) not among \(order.joined(separator: ","))")
        }
        check("dynamodb live window: AWS’s requests go to the stand-in’s front on this Mac, and nowhere else",
              AWSServiceEndpoints.override == front && front.host == "127.0.0.1", "\(String(describing: AWSServiceEndpoints.override))")
        DynamoDBSignInPrompter.selfTestKept = []
        defer { DynamoDBSignInPrompter.selfTestKept = nil }
        let tag = String(UUID().uuidString.prefix(8)).lowercased()
        let (saved, secrets) = DebugLaunchOptions.dynamoDBStandInConnection("Pug Shop (DynamoDB stand-in)", line: line)
        let orders = "puggledb-app-orders-\(tag)"
        let made = await makeDynamoDBLiveOrders(orders, saved: saved, secrets: secrets)
        check("dynamodb live window: the run’s table of orders is made in the stand-in’s account, with its index and six orders", made == nil, made ?? "")
        guard made == nil else { return }
        try? await app.library.save(saved, secrets: secrets)
        await runDynamoDBLiveWindow(app: app, saved: saved, line: line, tag: tag, orders: orders)
        await app.library.delete([saved.id])
        let left = await deleteDynamoDBLiveTables(tag: tag, saved: saved, secrets: secrets)
        check("dynamodb live window: every table the run made is deleted at the end", left.isEmpty, left.joined(separator: ", "))
    }

    /// Signs in in a DynamoDB window, then runs each area's live checks there.
    private static func runDynamoDBLiveWindow(app: AppModel, saved: SavedConnection, line: DebugLaunchOptions.DynamoDBStandInLine, tag: String,
                                              orders: String) async {
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? DynamoDBWindowController, let window = controller.window,
              let open = controller.workspace.connection(saved.id) else {
            check("dynamodb live window: the connection opens in a DynamoDB window", false, "\(app.windows.map(\.kind))")
            return
        }
        let connected = await waitFor(30) {
            (open.session != nil && open.tables != nil && !open.isListingTables && controller.explorer.listedTables(open.id).contains(orders))
                || open.tablesError != nil || dynamoDBLiveFailed(open)
        }
        check("dynamodb live window: a connection signed with an access key opens in a DynamoDB window, whose explorer lists the account’s tables, the run’s among them",
              connected && open.session != nil && open.tables?.contains(orders) == true && controller.kind == .dynamoDB,
              "\(open.state) \(open.tablesError ?? "") \(open.tables ?? [])")
        if connected, let session = open.session {
            let run = DynamoDBLiveRun(app: app, controller: controller, window: window, open: open, session: session, line: line, tag: tag, orders: orders)
            for (area, checks) in dynamoDBLiveAreaChecks where checksDynamoDBArea(area) {
                let before = passed + failed
                await runDynamoDBLiveArea(area, checks, run: run)
                if passed + failed == before { check("dynamodb live \(area): the area checked something", false) }
            }
        }
        controller.workspace.closeTabs { _ in true }
        for other in controller.workspace.connections { controller.workspace.disconnect(other.id) }
        window.close()
    }

    /// Runs one area's checks for up to `dynamoDBLiveAreaLimit` seconds; one still running then is cancelled and fails.
    private static func runDynamoDBLiveArea(_ area: String, _ checks: @escaping @MainActor (DynamoDBLiveRun) async -> Void, run: DynamoDBLiveRun) async {
        let began = ContinuousClock.now
        let finished = OSAllocatedUnfairLock(initialState: false)
        let task = Task { @MainActor in
            await checks(run)
            finished.withLock { $0 = true }
        }
        let limit = dynamoDBLiveAreaLimit
        let inTime = await waitFor(limit) { finished.withLock { $0 } }
        let took = (ContinuousClock.now - began).components
        print("SELFTEST NOTE dynamodb live \(area): \(String(format: "%.0f", Double(took.seconds) + Double(took.attoseconds) / 1e18)) s of the \(Int(limit)) s allowed")
        fflush(stdout)
        guard !inTime else { return }
        task.cancel()
        check("dynamodb live \(area): the area’s checks finish within \(Int(limit)) s", false,
              "still running when its time ran out, so it was cancelled and the run went on to the next area")
        for sheet in run.window.sheets.reversed() { run.window.endSheet(sheet) }
        run.controller.workspace.closeTabs { _ in true }
        for other in run.controller.workspace.connections where other.id != run.open.id { run.controller.workspace.disconnect(other.id) }
        run.controller.workspace.treeSelection = .connection(run.open.id)
    }

    static func dynamoDBLiveFailed(_ open: DynamoDBOpenConnection) -> Bool {
        if case .failed = open.state { true } else { false }
    }

    static func dynamoDBLiveFailure(_ open: DynamoDBOpenConnection) -> String? {
        if case .failed(let message) = open.state { message } else { nil }
    }

    // MARK: The run's tables

    /// The run's six orders, as the offline account's: two customers with two each, numbers with every digit DynamoDB
    /// keeps, one gift.
    static let dynamoDBLiveOrders: [DynamoDBItem] = [
        order("c-100", "2026-05-02T10:15:00Z", "SHIPPED", "42.50"),
        order("c-100", "2026-05-20T08:01:00Z", "PENDING", "18", gift: true),
        order("c-101", "2026-04-11T16:40:00Z", "DELIVERED", "64.10"),
        order("c-102", "2026-05-29T12:00:00Z", "PENDING", "12.75"),
        order("c-103", "2026-03-30T09:30:00Z", "CANCELLED", "99"),
        order("c-103", "2026-05-31T19:45:00Z", "SHIPPED", "12345678901234567890.12345678901234567"),
    ]

    private static func order(_ customer: String, _ date: String, _ status: String, _ total: String, gift: Bool = false) -> DynamoDBItem {
        var item: DynamoDBItem = ["customerId": .string(customer), "orderDate": .string(date), "status": .string(status),
                                  "total": .number(DynamoDBNumber(total) ?? DynamoDBNumber(0))]
        if gift { item["gift"] = .bool(true) }
        return item
    }

    /// Makes the run's table of orders through PuggleDB's DynamoDB client, waits until it's ACTIVE and puts its six
    /// orders; why it couldn't, or nil.
    private static func makeDynamoDBLiveOrders(_ table: String, saved: SavedConnection, secrets: ConnectionSecrets) async -> String? {
        func key(_ name: String, _ type: String) -> [String: Any] { ["AttributeName": name, "KeyType": type] }
        let json: [String: Any] = [
            "TableName": table, "BillingMode": "PAY_PER_REQUEST",
            "AttributeDefinitions": [["AttributeName": "customerId", "AttributeType": "S"], ["AttributeName": "orderDate", "AttributeType": "S"],
                                     ["AttributeName": "status", "AttributeType": "S"]],
            "KeySchema": [key("customerId", "HASH"), key("orderDate", "RANGE")],
            "GlobalSecondaryIndexes": [["IndexName": "status-index", "KeySchema": [key("status", "HASH"), key("orderDate", "RANGE")],
                                        "Projection": ["ProjectionType": "ALL"]]],
        ]
        return await withDynamoDBLiveSession(saved, secrets: secrets) { session in
            try await makeDynamoDBLiveTable(json, on: session)
            for item in dynamoDBLiveOrders { _ = try await session.client.send(DynamoDBPutItemRequest(tableName: table, item: item)) }
        }
    }

    /// Sends CreateTable with `json` and waits up to 30 seconds until the table and its indexes are ACTIVE.
    static func makeDynamoDBLiveTable(_ json: [String: Any], on session: DynamoDBSession) async throws {
        let table = json["TableName"] as? String ?? ""
        _ = try await session.client.send(DynamoDBSelfTestCreateTableRequest(json: try JSONSerialization.data(withJSONObject: json)))
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            let described = try await session.client.send(DynamoDBDescribeTableRequest(tableName: table))
            if described.tableStatus == "ACTIVE" && described.globalSecondaryIndexes.allSatisfy({ $0.indexStatus == "ACTIVE" }) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DynamoDBLiveFailure(description: "\(table) wasn’t ACTIVE after 30 seconds.")
    }

    /// An on-demand table keyed by the string `name`, made and ACTIVE.
    static func makeDynamoDBLiveTable(_ table: String, key name: String, on session: DynamoDBSession) async throws {
        try await makeDynamoDBLiveTable([
            "TableName": table, "BillingMode": "PAY_PER_REQUEST", "AttributeDefinitions": [["AttributeName": name, "AttributeType": "S"]],
            "KeySchema": [["AttributeName": name, "KeyType": "HASH"]],
        ], on: session)
    }

    /// Every item of a small table, by one Scan.
    static func dynamoDBLiveItems(_ table: String, on session: DynamoDBSession) async -> [DynamoDBItem]? {
        try? await session.client.send(DynamoDBScanRequest(tableName: table)).items
    }

    /// An item by its key; nil when there's none or it couldn't be read.
    static func dynamoDBLiveItem(_ table: String, _ key: DynamoDBItem, on session: DynamoDBSession) async -> DynamoDBItem? {
        try? await session.client.send(DynamoDBGetItemRequest(tableName: table, key: key, consistentRead: true)).item
    }

    /// Deletes every table whose name has the run's tag; the ones still there after 30 seconds.
    private static func deleteDynamoDBLiveTables(tag: String, saved: SavedConnection, secrets: ConnectionSecrets) async -> [String] {
        var left: [String] = []
        let problem = await withDynamoDBLiveSession(saved, secrets: secrets) { session in
            let mine = try await session.client.send(DynamoDBListTablesRequest()).tableNames.filter { $0.contains(tag) }
            for table in mine { _ = try? await session.client.send(DynamoDBDeleteTableRequest(tableName: table)) }
            let deadline = Date().addingTimeInterval(30)
            repeat {
                left = try await session.client.send(DynamoDBListTablesRequest()).tableNames.filter { $0.contains(tag) }
                if left.isEmpty { return }
                try await Task.sleep(for: .milliseconds(200))
            } while Date() < deadline
        }
        return left + (problem.map { [$0] } ?? [])
    }

    /// Runs `body` with a session of PuggleDB's own DynamoDB client for `saved`, then closes it; why it failed, or nil.
    static func withDynamoDBLiveSession(_ saved: SavedConnection, secrets: ConnectionSecrets,
                                        _ body: (DynamoDBSession) async throws -> Void) async -> String? {
        do {
            let session = try await DynamoDBConnector().connect(saved, secrets: secrets)
            do {
                try await body(session)
            } catch {
                await session.close()
                return DynamoDBOpenConnection.message(error)
            }
            await session.close()
            return nil
        } catch {
            return DynamoDBOpenConnection.message(error)
        }
    }

    struct DynamoDBLiveFailure: Error, CustomStringConvertible {
        var description: String
    }

    // MARK: The stand-in

    /// One of the stand-in's events: its name and fields, as it wrote them.
    struct DynamoDBLiveEvent {
        let name: String
        let fields: [String: Any]

        func text(_ field: String) -> String? { fields[field] as? String }
        func number(_ field: String) -> Int? { (fields[field] as? NSNumber)?.intValue }
    }

    /// The stand-in's events recorded after the `after`th, oldest first, and the last one's number, read from its control
    /// endpoint (`GET events`: the app is sandboxed, so it can't read the events file); nothing when it can't be read.
    static func dynamoDBLiveEvents(_ line: DebugLaunchOptions.DynamoDBStandInLine, after: Int = 0) async -> (events: [DynamoDBLiveEvent], last: Int) {
        guard var components = URLComponents(string: line.controlURL + "/events"), components.host == "127.0.0.1" else { return ([], after) }
        components.queryItems = [URLQueryItem(name: "after", value: String(after))]
        guard let url = components.url else { return ([], after) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(line.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let (data, _) = try? await session.data(for: request), let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ([], after)
        }
        let events = (reply["events"] as? [[String: Any]] ?? []).compactMap { object in
            (object["event"] as? String).map { DynamoDBLiveEvent(name: $0, fields: object) }
        }
        return (events, (reply["last"] as? NSNumber)?.intValue ?? after)
    }

    /// The number of the stand-in's last event so far, to read what comes after it.
    static func dynamoDBLiveEventMark(_ line: DebugLaunchOptions.DynamoDBStandInLine) async -> Int {
        await dynamoDBLiveEvents(line, after: Int.max).last
    }

    /// The AWS requests the stand-in answered after event `mark`, for `service` ("dynamodb", "sts", "monitoring"…), once
    /// `done` holds for them (it records them as it answers), at most `seconds`.
    static func dynamoDBLiveRequests(_ line: DebugLaunchOptions.DynamoDBStandInLine, after mark: Int, service: String? = nil, seconds: Double = 3,
                                     until done: ([DynamoDBLiveEvent]) -> Bool = { !$0.isEmpty }) async -> [DynamoDBLiveEvent] {
        let deadline = Date().addingTimeInterval(seconds)
        var found: [DynamoDBLiveEvent] = []
        repeat {
            found = await dynamoDBLiveEvents(line, after: mark).events.filter { $0.name == "awsRequest" && (service == nil || $0.text("service") == service) }
            if done(found) { break }
            try? await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        return found
    }

    /// Sends a command to the stand-in's control endpoint ("POST settle", "POST expire"), scoped to `tables` or
    /// `accessKeys`: the HTTP status, or nil when it wasn't sent. A command naming nothing isn't sent, since it would act
    /// on the whole run.
    static func dynamoDBLiveControl(_ command: String, line: DebugLaunchOptions.DynamoDBStandInLine, tables: [String] = [],
                                    accessKeys: [String] = []) async -> Int? {
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, !tables.isEmpty || !accessKeys.isEmpty, !line.controlURL.isEmpty,
              var components = URLComponents(string: line.controlURL + "/" + parts[1]), components.host == "127.0.0.1" else { return nil }
        components.queryItems = tables.map { URLQueryItem(name: "table", value: $0) } + accessKeys.map { URLQueryItem(name: "accessKeyId", value: $0) }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = parts[0]
        request.setValue(line.controlToken, forHTTPHeaderField: "X-PuggleDB-Control")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guard let (_, response) = try? await session.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }

    /// The code an MFA device with `secret` (base32) shows at `date`: RFC 6238's TOTP with SHA-1, 30-second steps and six
    /// digits, as AWS's virtual MFA devices.
    static func dynamoDBLiveMFACode(secret: String, at date: Date = Date()) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits: UInt64 = 0
        var count = 0
        var bytes: [UInt8] = []
        for character in secret.uppercased() where character != "=" {
            guard let index = alphabet.firstIndex(of: character) else { continue }
            bits = (bits << 5) | UInt64(index)
            count += 5
            if count >= 8 {
                bytes.append(UInt8((bits >> UInt64(count - 8)) & 0xFF))
                count -= 8
            }
        }
        let counter = UInt64(max(0, date.timeIntervalSince1970) / 30)
        let digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: withUnsafeBytes(of: counter.bigEndian) { Data($0) }, using: SymmetricKey(data: bytes)))
        let offset = Int(digest[digest.count - 1] & 0x0F)
        let value = (UInt32(digest[offset] & 0x7F) << 24) | (UInt32(digest[offset + 1]) << 16) | (UInt32(digest[offset + 2]) << 8) | UInt32(digest[offset + 3])
        let text = String(value % 1_000_000)
        return String(repeating: "0", count: 6 - text.count) + text
    }

    // MARK: Connecting in the window

    /// Saves `saved` with `secrets`, connects it in the run's window (with `connector`, else the app's), and waits until
    /// it lists its tables or fails.
    static func connectDynamoDBLive(_ run: DynamoDBLiveRun, _ saved: SavedConnection, secrets: ConnectionSecrets,
                                    using connector: (any DynamoDBConnecting)? = nil, seconds: Double = 30) async -> DynamoDBOpenConnection {
        try? await run.app.library.save(saved, secrets: secrets)
        let open = run.controller.workspace.connect(saved, using: connector)
        _ = await waitFor(seconds) { (open.session != nil && open.tables != nil && !open.isListingTables) || open.tablesError != nil || dynamoDBLiveFailed(open) }
        return open
    }

    /// Disconnects a connection the checks made, and forgets it.
    static func disconnectDynamoDBLive(_ run: DynamoDBLiveRun, _ open: DynamoDBOpenConnection) async {
        DynamoDBSignIn.forgetSignIns(of: open.id)
        run.controller.workspace.disconnect(open.id)
        await run.app.library.delete([open.id])
        run.controller.workspace.treeSelection = .connection(run.open.id)
    }

    /// The keys a connection's requests are signed with now; nil when they can't be had.
    static func dynamoDBLiveKeys(_ open: DynamoDBOpenConnection) async -> AWSCredentials? {
        try? await open.session?.client.credentials.credentials()
    }

    // MARK: The window

    /// The window on the stand-in: where its requests go and how they're signed, the explorer describing the run's table
    /// and its index, the filter, and Refresh finding a table made meanwhile.
    private static func checkDynamoDBLiveWindow(_ run: DynamoDBLiveRun) async {
        let explorer = run.controller.explorer
        let workspace = run.controller.workspace
        let open = run.open
        let id = open.id
        func names(_ items: [DynamoDBTreeItem]) -> [String] {
            items.compactMap { item in
                switch item.kind {
                case .table(_, let name), .index(_, _, let name): name
                default: nil
                }
            }
        }
        func messages(_ items: [DynamoDBTreeItem]) -> [String] {
            items.compactMap { item in if case .message(let text, _, _) = item.kind { text } else { nil } }
        }

        let listing = await dynamoDBLiveRequests(run.line, after: 0, service: "dynamodb") { $0.contains { $0.text("action") == "ListTables" } }
            .filter { $0.text("action") == "ListTables" && $0.number("status") == 200 }
        let place = DynamoDBConnectionPlace.long(open.profile)
        check("dynamodb live window: the status line says the stand-in’s region, and ListTables reached it signed for DynamoDB’s own name there, in the account the key is",
              place == "Amazon DynamoDB in \(run.line.region)"
                  && listing.contains { $0.text("host") == "dynamodb.\(run.line.region).amazonaws.com" && $0.text("account") == run.line.account },
              "\(place) \(listing.map { "\($0.text("host") ?? "") \($0.text("account") ?? "")" })")

        // The run's table, selected: described, opened to its index.
        workspace.treeSelection = .table(id, table: run.orders)
        explorer.reveal(.table(id, table: run.orders))
        let described = await waitFor(10) { open.descriptions[run.orders] != nil && !open.describing.contains(run.orders) }
        _ = await waitFor(3) { names(explorer.children(of: .table(id, table: run.orders))) == ["status-index"] }
        let facts = open.facts(of: run.orders)
        let index = facts?.index("status-index")
        check("dynamodb live window: the run’s table selected is described by DynamoDB local through the stand-in, and opens to its global index",
              described && names(explorer.children(of: .table(id, table: run.orders))) == ["status-index"], "\(open.describeErrors)")
        check("dynamodb live window: the summary sums it up: its keys, its six items, on-demand capacity, its index’s keys and projection",
              facts?.keyWords == "customerId (String) + orderDate (String)" && facts?.itemCount == 6 && facts?.billingWords == "On-demand"
                  && facts?.indexes.map(\.shortKind) == ["GSI"] && index?.keyWords == "status (String) + orderDate (String)"
                  && index.map(DynamoDBTableFacts.projectionWords) == "All attributes",
              "\(String(describing: facts))")

        // The filter.
        explorer.setFilter(run.tag.uppercased())
        let filtered = explorer.listedTables(id)
        explorer.setFilter("no-such-table-\(run.tag)")
        let none = messages(explorer.children(ofConnection: id))
        explorer.setFilter("")
        check("dynamodb live window: the filter narrows the account’s tables by name, ignoring case, and says when none match",
              filtered.contains(run.orders) && filtered.allSatisfy { $0.contains(run.tag) } && none.first?.hasPrefix("No tables match") == true,
              "\(filtered) \(none)")

        // Refresh finds a table made meanwhile.
        let later = run.table("later")
        var made: String?
        do {
            try await makeDynamoDBLiveTable(later, key: "pk", on: run.session)
        } catch {
            made = DynamoDBOpenConnection.message(error)
        }
        explorer.select([.connection(id)])
        run.controller.refreshTree(nil)
        let refreshed = await waitFor(10) { !open.isListingTables && explorer.listedTables(id).contains(later) }
        check("dynamodb live window: Refresh lists the account’s tables again, with one made meanwhile",
              made == nil && refreshed, "\(made ?? "") \(explorer.listedTables(id))")
        await run.controller.deleteTables([later], on: open, confirmed: true)
        let gone = await waitFor(20) { DynamoDBDeleteTablesState.shown == nil && open.tables?.contains(later) == false }
        let left = (try? await run.session.client.send(DynamoDBListTablesRequest()))?.tableNames.contains(later)
        check("dynamodb live window: Delete Table deletes it in DynamoDB local, and the explorer drops it",
              gone && left == false, "\(open.tables ?? [])")
        workspace.treeSelection = .connection(id)
    }

    // MARK: Connecting

    /// Each way of connecting, in the window: AWS STS's roles (with an external ID, with an MFA device), an AWS profile
    /// from an AWS folder, IAM Identity Center in the browser, a custom endpoint over TLS with the run's CA trusted, and a
    /// role's keys that expire fetched again.
    private static func checkDynamoDBLiveConnect(_ run: DynamoDBLiveRun) async {
        await checkDynamoDBLiveRoles(run)
        await checkDynamoDBLiveProfile(run)
        await checkDynamoDBLiveIdentityCenter(run)
        await checkDynamoDBLiveCustomEndpoint(run)
    }

    /// A connection that takes on a role with the access key.
    private static func dynamoDBLiveRoleConnection(_ name: String, _ run: DynamoDBLiveRun, role: AWSAssumeRoleSettings) -> (SavedConnection, ConnectionSecrets) {
        var (saved, secrets) = DebugLaunchOptions.dynamoDBStandInConnection(name, line: run.line, color: .purple)
        saved.dynamoDB?.aws.assumeRole = role
        secrets.awsSecretAccessKey = run.line.secretAccessKey
        return (saved, secrets)
    }

    private static func checkDynamoDBLiveRoles(_ run: DynamoDBLiveRun) async {
        let line = run.line
        guard !line.externalRoleARN.isEmpty, !line.externalID.isEmpty, !line.mfaRoleARN.isEmpty else {
            check("dynamodb live connect: the stand-in runs AWS STS with its roles", false)
            return
        }
        // A role that asks for an external ID: refused without it, in AWS STS's words; taken on with it.
        let (refusedSaved, refusedSecrets) = dynamoDBLiveRoleConnection("Self-Test Role (no external ID)", run,
                                                                        role: AWSAssumeRoleSettings(roleARN: line.externalRoleARN))
        let refused = await connectDynamoDBLive(run, refusedSaved, secrets: refusedSecrets)
        let refusal = dynamoDBLiveFailure(refused) ?? refused.tablesError ?? ""
        check("dynamodb live connect: a role whose trust policy asks for an external ID refuses the connection without it, saying why in AWS STS’s words",
              refused.session == nil && refusal.contains("AssumeRole"), "\(refused.state) \(refusal)")
        await disconnectDynamoDBLive(run, refused)

        let mark = await dynamoDBLiveEventMark(line)
        let (saved, secrets) = dynamoDBLiveRoleConnection("Self-Test Role", run, role: AWSAssumeRoleSettings(roleARN: line.externalRoleARN, externalID: line.externalID))
        let role = await connectDynamoDBLive(run, saved, secrets: secrets)
        let keys = await dynamoDBLiveKeys(role)
        let sts = await dynamoDBLiveRequests(line, after: mark, service: "sts") { $0.contains { $0.text("action") == "AssumeRole" } }
        check("dynamodb live connect: …and with it, the connection takes on the role with AWS STS’s AssumeRole and lists the account’s tables with the role’s session",
              role.tables?.contains(run.orders) == true && keys?.sessionToken != nil && keys?.accessKeyID != line.accessKeyID
                  && sts.contains { $0.text("action") == "AssumeRole" && $0.number("status") == 200 },
              "\(role.state) \(role.tablesError ?? "") \(sts.map { "\($0.text("action") ?? "") \($0.number("status") ?? 0)" })")

        // The role's keys expire (the stand-in told to expire them, and only them): the next request fetches new keys and
        // goes through.
        if let old = keys?.accessKeyID {
            let status = await dynamoDBLiveControl("POST expire", line: line, accessKeys: [old])
            let before = await dynamoDBLiveEventMark(line)
            await role.listTables()
            let renewed = await dynamoDBLiveKeys(role)
            let again = await dynamoDBLiveRequests(line, after: before, service: "sts") { $0.contains { $0.text("action") == "AssumeRole" } }
            check("dynamodb live connect: when the role’s keys expire, the connection takes on the role again and the request goes through",
                  status == 200 && role.tablesError == nil && role.tables?.contains(run.orders) == true && renewed?.accessKeyID != old
                      && again.contains { $0.text("action") == "AssumeRole" && $0.number("status") == 200 },
                  "\(String(describing: status)) \(role.tablesError ?? "") \(old) → \(renewed?.accessKeyID ?? "") \(again.count)")
        }
        await disconnectDynamoDBLive(run, role)

        // A role that asks for MFA: the code is asked for and sent with the device.
        DynamoDBSignInPrompter.selfTestMFARequests = []
        DynamoDBSignInPrompter.selfTestMFACode = { _ in dynamoDBLiveMFACode(secret: line.mfaSecret) }
        defer {
            DynamoDBSignInPrompter.selfTestMFACode = nil
            DynamoDBSignInPrompter.selfTestMFARequests = []
        }
        let (mfaSaved, mfaSecrets) = dynamoDBLiveRoleConnection("Self-Test MFA Role", run,
                                                                role: AWSAssumeRoleSettings(roleARN: line.mfaRoleARN, mfaSerial: line.mfaSerial))
        let mfa = await connectDynamoDBLive(run, mfaSaved, secrets: mfaSecrets)
        let asked = DynamoDBSignInPrompter.selfTestMFARequests
        let mfaKeys = await dynamoDBLiveKeys(mfa)
        check("dynamodb live connect: a role that asks for MFA asks for the device’s code, which AWS STS takes, and the connection lists the account’s tables",
              mfa.tables?.contains(run.orders) == true && asked.count == 1 && asked.first?.serial == line.mfaSerial && asked.first?.roleARN == line.mfaRoleARN
                  && mfaKeys?.sessionToken != nil,
              "\(mfa.state) \(mfa.tablesError ?? "") \(asked.map(\.serial))")
        await disconnectDynamoDBLive(run, mfa)
    }

    /// An AWS profile from an AWS folder: its role, taken on with its source profile's keys.
    private static func checkDynamoDBLiveProfile(_ run: DynamoDBLiveRun) async {
        let line = run.line
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB self-test AWS \(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = "[profile live]\nrole_arn = \(line.roleARN)\nsource_profile = base\nregion = \(line.region)\n"
        let credentials = "[base]\naws_access_key_id = \(line.accessKeyID)\naws_secret_access_key = \(line.secretAccessKey)\n"
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(config.utf8).write(to: folder.appendingPathComponent("config"))
            try Data(credentials.utf8).write(to: folder.appendingPathComponent("credentials"))
        } catch {
            check("dynamodb live connect: the self-test writes an AWS folder", false, "\(error)")
            return
        }
        let connector = DynamoDBAppConnector(connector: DynamoDBConnector(sshHostKeys: KnownHosts.shared, awsProfileFiles: AWSProfileFolder(url: folder)))
        let saved = SavedConnection(dynamoDB: DynamoDBProfile(name: "Self-Test AWS Profile", color: .green, deployment: .aws, region: line.region,
                                                              aws: AWSConnectionSettings(keys: .profile(name: "live"))))
        let mark = await dynamoDBLiveEventMark(line)
        let open = await connectDynamoDBLive(run, saved, secrets: ConnectionSecrets(), using: connector)
        let keys = await dynamoDBLiveKeys(open)
        let sts = await dynamoDBLiveRequests(line, after: mark, service: "sts") { $0.contains { $0.text("action") == "AssumeRole" } }
        check("dynamodb live connect: an AWS profile in the AWS folder takes on its role with its source profile’s keys, and lists the account’s tables",
              open.tables?.contains(run.orders) == true && keys?.sessionToken != nil && sts.contains { $0.text("action") == "AssumeRole" && $0.number("status") == 200 },
              "\(open.state) \(open.tablesError ?? "")")
        await disconnectDynamoDBLive(run, open)
    }

    /// IAM Identity Center in the browser: the self-test plays the browser, visiting the address PuggleDB opens (on the
    /// stand-in, which sends it straight back to PuggleDB's listener on this Mac).
    private static func checkDynamoDBLiveIdentityCenter(_ run: DynamoDBLiveRun) async {
        let line = run.line
        guard !line.identityCenterIssuerURL.isEmpty, let port = RedshiftSelfTestIdentityProvider.freePort() else {
            check("dynamodb live connect: the stand-in runs IAM Identity Center", false)
            return
        }
        let account = line.identityCenterAccount.isEmpty ? line.account : line.identityCenterAccount
        DynamoDBSignInPrompter.selfTestOpened = []
        DynamoDBSignInPrompter.selfTestWaits = []
        DynamoDBSignInPrompter.selfTestOfferedAccountRoles = []
        DynamoDBSignInPrompter.selfTestKept = []
        DynamoDBSignInPrompter.selfTestAccountRole = { offered in offered.first { $0.accountID == account && $0.roleName == line.identityCenterRole } }
        defer {
            DynamoDBSignInPrompter.selfTestOpened = nil
            DynamoDBSignInPrompter.selfTestWaits = []
            DynamoDBSignInPrompter.selfTestOfferedAccountRoles = []
            DynamoDBSignInPrompter.selfTestAccountRole = nil
        }
        var center = AWSIdentityCenterSettings(startURL: line.identityCenterIssuerURL, region: line.identityCenterRegion.isEmpty ? line.region : line.identityCenterRegion)
        center.listenPort = Int(port)
        let saved = SavedConnection(dynamoDB: DynamoDBProfile(name: "Self-Test Identity Center", color: .blue, deployment: .aws, region: line.region,
                                                              aws: AWSConnectionSettings(keys: .identityCenter(center))))
        try? await run.app.library.save(saved, secrets: ConnectionSecrets())
        let open = run.controller.workspace.connect(saved)
        let opened = await waitFor(15) { !(DynamoDBSignInPrompter.selfTestOpened ?? []).isEmpty || dynamoDBLiveFailed(open) }
        let address = DynamoDBSignInPrompter.selfTestOpened?.first
        // The browser: only ever the stand-in on this Mac.
        var visited = false
        if opened, let address, address.host == "127.0.0.1" {
            let browser = URLSession(configuration: .ephemeral)
            visited = ((try? await browser.data(from: address))?.1 as? HTTPURLResponse)?.statusCode == 200
            browser.invalidateAndCancel()
        }
        _ = await waitFor(20) { (open.session != nil && open.tables != nil && !open.isListingTables) || open.tablesError != nil || dynamoDBLiveFailed(open) }
        let query = address.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        let offered = DynamoDBSignInPrompter.selfTestOfferedAccountRoles.first ?? []
        let keys = await dynamoDBLiveKeys(open)
        check("dynamodb live connect: IAM Identity Center opens its sign-in in the browser, comes back to this Mac, offers the accounts’ roles and lists the chosen account’s tables",
              visited && query.contains { $0.name == "redirect_uri" && $0.value == "http://127.0.0.1:\(port)" }
                  && offered.contains { $0.accountID == account && $0.roleName == line.identityCenterRole }
                  && open.tables?.contains(run.orders) == true && keys?.sessionToken != nil,
              "\(address?.absoluteString ?? "nothing opened") \(open.state) \(open.tablesError ?? "") \(offered.map { "\($0.accountID)/\($0.roleName)" })")
        let kept = DynamoDBSignInPrompter.selfTestKept ?? []
        check("dynamodb live connect: …and keeps the refresh token IAM Identity Center gives for the connection",
              kept.contains { $0.hasPrefix("oauthRefreshToken=") && $0 != "oauthRefreshToken=nil" }, kept.map { String($0.prefix(24)) }.joined(separator: " | "))
        await disconnectDynamoDBLive(run, open)
    }

    /// A custom endpoint: the stand-in's TLS listener by its address, with the run's CA the only one trusted, and without
    /// it, refused.
    private static func checkDynamoDBLiveCustomEndpoint(_ run: DynamoDBLiveRun) async {
        let line = run.line
        guard let ca = line.ca, let tlsPort = line.tlsAddress.split(separator: ":").last.flatMap({ Int($0) }) else {
            check("dynamodb live connect: the stand-in runs its TLS listener", false, line.tlsAddress)
            return
        }
        var profile = DynamoDBProfile(name: "Self-Test Custom Endpoint", color: .teal, deployment: .customEndpoint, region: line.region,
                                      endpointURL: "https://127.0.0.1:\(tlsPort)", aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: line.accessKeyID)))
        profile.tls = TLSSettings(caCertificate: ca)
        let mark = await dynamoDBLiveEventMark(line)
        let open = await connectDynamoDBLive(run, SavedConnection(dynamoDB: profile), secrets: ConnectionSecrets(awsSecretAccessKey: line.secretAccessKey))
        let listing = await dynamoDBLiveRequests(line, after: mark, service: "dynamodb") { $0.contains { $0.text("action") == "ListTables" } }
        check("dynamodb live connect: a custom endpoint over TLS, trusting the run’s CA, lists the account’s tables",
              open.tables?.contains(run.orders) == true && listing.contains { $0.text("action") == "ListTables" && $0.text("host") == "127.0.0.1:\(tlsPort)" && $0.number("status") == 200 }
                  && DynamoDBConnectionPlace.long(open.profile) == "Amazon DynamoDB at 127.0.0.1:\(tlsPort) (\(line.region))",
              "\(open.state) \(open.tablesError ?? "") \(listing.map { "\($0.text("host") ?? "")/\($0.text("hostKind") ?? "")" }) \(DynamoDBConnectionPlace.long(open.profile))")
        await disconnectDynamoDBLive(run, open)

        // Without the CA, the stand-in's certificate isn't trusted, and the connection says so.
        profile.id = DynamoDBProfile.ID(UUID())
        profile.tls = TLSSettings()
        let untrusted = await connectDynamoDBLive(run, SavedConnection(dynamoDB: profile), secrets: ConnectionSecrets(awsSecretAccessKey: line.secretAccessKey))
        check("dynamodb live connect: …and without the run’s CA it refuses the stand-in’s certificate, listing nothing",
              untrusted.tables == nil && (dynamoDBLiveFailure(untrusted) ?? untrusted.tablesError) != nil,
              "\(untrusted.state) \(untrusted.tablesError ?? "")")
        await disconnectDynamoDBLive(run, untrusted)
    }

    // MARK: DAX

    /// A DAX connection to the stand-in's cluster: its nodes found through the cluster endpoint, the run's table read
    /// through it in a table tab, and a change submitted there written through it.
    private static func checkDynamoDBLiveDAX(_ run: DynamoDBLiveRun) async {
        let line = run.line
        guard !line.daxEndpoint.isEmpty else {
            check("dynamodb live dax: the stand-in runs its DAX cluster", false)
            return
        }
        let saved = SavedConnection(dynamoDB: DynamoDBProfile(name: "Self-Test DAX", color: .purple, deployment: .dax, region: line.region,
                                                              dax: DynamoDBDAXSettings(clusterEndpoint: line.daxEndpoint, usesTLS: line.daxEndpoint.hasPrefix("daxs://"),
                                                                                       clusterName: "puggledb-dax"),
                                                              aws: AWSConnectionSettings(keys: .accessKey(accessKeyID: line.accessKeyID))))
        let dax = await connectDynamoDBLive(run, saved, secrets: ConnectionSecrets(awsSecretAccessKey: line.secretAccessKey))
        let plane = dax.session?.dataPlane as? DAXDataPlane
        let status = await plane?.status()
        check("dynamodb live dax: a DAX connection finds the cluster’s three nodes through its endpoint, the primary first, and lists the account’s tables",
              dax.session?.usesDAX == true && status?.nodes.count == 3 && status?.nodes.first?.role == .leader && dax.tables?.contains(run.orders) == true
                  && DynamoDBConnectionPlace.long(dax.profile) == "DAX cluster puggledb-dax · \(line.region)",
              "\(dax.state) \(dax.tablesError ?? "") \(status?.nodes.map(\.address) ?? [])")
        guard dax.session != nil else {
            await disconnectDynamoDBLive(run, dax)
            return
        }
        let expected = await dynamoDBLiveItems(run.orders, on: run.session)?.count ?? -1
        let tab = run.controller.openItems(of: run.orders, on: dax)
        let scanned = await waitFor(15) { tab.description != nil && !tab.isRunning && (tab.page != nil || tab.runError != nil) }
        check("dynamodb live dax: a table tab on the DAX connection scans the run’s table through the cluster",
              scanned && tab.runError == nil && tab.rows.count == expected, "\(tab.rows.count) of \(expected) \(tab.runError ?? "")")
        tab.setOperation(.query)
        tab.changeBuilder { $0.partitionValues["customerId"] = "c-100" }
        tab.run()
        let queried = await waitFor(15) { !tab.isRunning && (tab.page != nil || tab.runError != nil) }
        check("dynamodb live dax: …and queries it by the partition key",
              queried && tab.runError == nil && tab.rows.count == 2 && tab.rows.allSatisfy { $0.item["customerId"] == .string("c-100") },
              "\(tab.rows.map(\.item)) \(tab.runError ?? "")")
        if let row = tab.rows.first(where: { $0.item["orderDate"] == .string("2026-05-02T10:15:00Z") }) {
            tab.setValue(.string("DAX"), at: DynamoDBAttributePath("via"), in: row)
            tab.submitMode = .batch
            await tab.submit { _, _ in true }
            _ = await waitFor(10) { !tab.isRunning && tab.changes.isEmpty }
        }
        let written = await dynamoDBLiveItem(run.orders, ["customerId": .string("c-100"), "orderDate": .string("2026-05-02T10:15:00Z")], on: run.session)
        check("dynamodb live dax: a change submitted in the tab is written through the cluster to DynamoDB",
              tab.changes.isEmpty && written?["via"] == .string("DAX"), "\(tab.notice?.text ?? "") \(String(describing: written))")
        run.controller.workspace.closeTabs { $0.model === tab }
        await disconnectDynamoDBLive(run, dax)
    }
}
#endif
