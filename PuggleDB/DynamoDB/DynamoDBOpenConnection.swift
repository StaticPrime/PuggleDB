import Foundation
import Observation
import PuggleDBKit

/// An Amazon DynamoDB connection a window has (connecting, connected or failed), with what the explorer shows under it:
/// the tables `ListTables` lists (every page), and each table's description once `DescribeTable` has read it (its keys,
/// its indexes, its status and its approximate size).
///
/// Every tab on the connection shares its session (`session`): the item operations go through `session.dataPlane`
/// (DynamoDB's HTTP endpoint, or a DAX cluster), everything else through `session.client`. When a request fails because
/// the connection was lost or its AWS credentials expired, whoever sent it calls `noteFailure(_:)`: the connection is
/// marked failed, the explorer and the tabs on it say why and offer to connect again (`start()`), keeping the tabs. So
/// read `session` when it's needed rather than keeping it. Each time it connects it goes by the settings as saved then,
/// which Edit Connection may have changed (`saved` follows them).
@Observable
final class DynamoDBOpenConnection: Identifiable {
    enum State {
        case connecting
        case connected(DynamoDBSession)
        case failed(String)
    }

    /// Why the connection stopped working, when it did after connecting: the tabs' bar words its offer to connect again
    /// by it.
    enum Loss: Equatable {
        /// The network, the SSH tunnel or the proxy went away.
        case connection
        /// AWS refused the credentials as expired (or no longer recognized them): connecting again signs in again.
        case credentials
    }

    /// The settings it last tried to connect with.
    private(set) var saved: SavedConnection
    private(set) var state: State = .connecting
    /// The tables' names, as ListTables listed them (every page, in its order: by name); nil until listed.
    private(set) var tables: [String]?
    /// Why the tables couldn't be listed.
    private(set) var tablesError: String?
    private(set) var isListingTables = false
    /// Each table described so far, by name.
    private(set) var descriptions: [String: DynamoDBTableDescription] = [:]
    /// Why a table couldn't be described, by name.
    private(set) var describeErrors: [String: String] = [:]
    /// The tables being described now.
    private(set) var describing: Set<String> = []
    /// Per table, how many calls to `describe(_:)` there have been, and how many of them a finished read answers.
    @ObservationIgnored private var describesAsked: [String: Int] = [:]
    @ObservationIgnored private var describesAnswered: [String: Int] = [:]
    /// The calls to `describe(_:)` waiting for a table's running read to end.
    @ObservationIgnored private var describeWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Why it stopped working after it had connected; nil while it works, or when it never connected.
    private(set) var loss: Loss?
    private(set) weak var workspace: DynamoDBWorkspaceModel?
    /// The connector it connects with, when it isn't the app's (the self-test's made-up account).
    @ObservationIgnored private let connectorOverride: (any DynamoDBConnecting)?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Which of the library's saves of the connection it last tried (`LibraryModel.revisions`).
    @ObservationIgnored private var triedRevision = 0

    init(saved: SavedConnection, workspace: DynamoDBWorkspaceModel, connector: (any DynamoDBConnecting)? = nil) {
        self.saved = saved
        self.workspace = workspace
        connectorOverride = connector
    }

    var id: ConnectionProfile.ID { saved.id }
    var name: String { saved.displayName }
    /// The DynamoDB settings: a DynamoDB window only ever opens DynamoDB connections.
    var profile: DynamoDBProfile { saved.dynamoDB ?? DynamoDBProfile(id: saved.id, name: saved.name) }
    var color: ConnectionColor { saved.color }
    /// PuggleDB changes nothing through it: the areas disable what writes, and the client refuses it.
    var isReadOnly: Bool { saved.isReadOnly }
    /// Whether it was connected and then stopped working (rather than never connected): the tabs on it offer to connect
    /// again.
    var wasLost: Bool { loss != nil }

    var session: DynamoDBSession? {
        if case .connected(let session) = state { session } else { nil }
    }

    /// Where its requests go, in a few words, for the explorer, the tabs and the window's status line: the region ("us-west-2"),
    /// DynamoDB local's or a custom endpoint's address ("localhost:8000"), or a DAX cluster with its region.
    var place: String { DynamoDBConnectionPlace.short(profile) }

    // MARK: Connecting

    /// Connects (again, after a failure, a lost connection or expired credentials) with the settings and secrets as saved
    /// now, then lists the tables. Tables already described are described again as the explorer shows them.
    func start() {
        task?.cancel()
        if let now = workspace?.app?.library[id] { adopt(now) }
        triedRevision = workspace?.app?.library.revisions[id] ?? 0
        let previous = session
        state = .connecting
        treeChanged()
        if let previous { Task { await previous.close() } }
        guard let app = workspace?.app else { return }
        let saved = saved
        let connector = connectorOverride ?? app.dynamoDBConnector
        task = Task { [weak self] in
            do {
                // The settings are read with the secrets, so a key just saved goes only where it was saved for.
                let now = try await app.library.settingsAndSecrets(for: saved.id)
                try Task.checkCancellation()
                let settings = now.saved ?? saved
                self?.adopt(settings)
                self?.triedRevision = now.revision
                guard settings.dynamoDB != nil else {
                    throw DatabaseError.configuration(message: "This isn’t an Amazon DynamoDB connection.")
                }
                let session = try await connector.connect(settings, secrets: now.secrets)
                guard let self, !Task.isCancelled else {
                    await session.close()
                    return
                }
                state = .connected(session)
                loss = nil
                app.library.markConnected(saved.id)
                treeChanged()
                await listTables()
            } catch {
                // An attempt that was stopped, for another to take its place, says nothing.
                guard let self, !(error is CancellationError), !Task.isCancelled else { return }
                state = .failed(Self.message(error))
                treeChanged()
            }
        }
    }

    /// Connects with settings given (Save & Connect, or Connect in the Connection Manager) when it isn't connected: again
    /// after a failure, and in place of an attempt that's still trying what was saved before. A connection that's connected
    /// keeps its session, and the settings it connected with.
    func start(with settings: SavedConnection) {
        switch state {
        case .connected:
            return
        case .connecting:
            guard triedRevision != workspace?.app?.library.revisions[id] ?? 0 else { return }
        case .failed:
            break
        }
        adopt(settings)
        start()
    }

    /// Goes by settings from now on. When they changed, what was read (the tables and their descriptions) is let go of:
    /// they may lead to another account, region or endpoint.
    private func adopt(_ settings: SavedConnection) {
        var before = saved
        before.lastConnectedAt = settings.lastConnectedAt
        if settings.settings != before.settings {
            tables = nil
            tablesError = nil
            descriptions = [:]
            describeErrors = [:]
        }
        saved = settings
    }

    /// Closes the session. The tabs on it are closed by the workspace first.
    func disconnect() {
        task?.cancel()
        task = nil
        if let session {
            Task { await session.close() }
        }
        state = .failed("Disconnected.")
    }

    /// Says whether a request's error means the connection stopped working: the network, the SSH tunnel or the proxy went
    /// away (`DatabaseError.isConnectionFailure`), or AWS refused the credentials as expired after the client had already
    /// fetched new ones once (`isExpiredCredentials`). If so, the connection is marked failed, the explorer and the tabs
    /// say why and offer to connect again (which signs in again), and its session is closed. Call it with every error a
    /// request on the connection throws, after letting `CancellationError` through as "stopped":
    /// `if connection.noteFailure(error) { return }`.
    @discardableResult
    func noteFailure(_ error: any Error) -> Bool {
        guard let session else { return false }
        let kind: Loss
        if Self.isExpiredCredentials(error) {
            kind = .credentials
        } else if Self.isLostConnection(error) {
            kind = .connection
        } else {
            return false
        }
        state = .failed(Self.message(error))
        loss = kind
        Task { await session.close() }
        treeChanged()
        return true
    }

    /// Whether AWS refused a request's credentials after the session had signed in with them, even once the Kit fetched
    /// them again (a session token that ran out, keys rotated or deleted meanwhile): `DynamoDBError.isCredentialFailure`,
    /// and a request AWS calls expired (`RequestExpired`).
    static func isExpiredCredentials(_ error: any Error) -> Bool {
        guard let error = error as? DynamoDBError else { return false }
        return error.isCredentialFailure || error.code == "RequestExpired"
    }

    /// Whether a request found the endpoint out of reach, or lost it on the way (`DynamoDBError`'s own
    /// `PuggleDB.Unreachable` and `PuggleDB.ConnectionLost`, after the Kit's retries), or the tunnel or proxy under it went.
    static func isLostConnection(_ error: any Error) -> Bool {
        if let error = error as? DynamoDBError {
            return [DynamoDBError.ownPrefix + "Unreachable", DynamoDBError.ownPrefix + "ConnectionLost"].contains(error.code)
        }
        return (error as? DatabaseError)?.isConnectionFailure == true
    }

    /// An error in words for the explorer and the tabs: AWS's own sentence when it gave one.
    static func message(_ error: any Error) -> String {
        OpenConnection.message(error)
    }

    // MARK: Tables

    /// Lists the tables again (every page of ListTables), and describes again those already described. Areas that make or
    /// delete tables call it so the explorer follows.
    func listTables() async {
        guard let session else { return }
        isListingTables = true
        treeChanged()
        defer {
            isListingTables = false
            treeChanged()
        }
        do {
            let names = try await DynamoDBExplorerReads.tableNames(session)
            tables = names
            tablesError = nil
            let listed = Set(names)
            for name in descriptions.keys where !listed.contains(name) { descriptions[name] = nil }
            for name in describeErrors.keys where !listed.contains(name) { describeErrors[name] = nil }
            let described = descriptions.keys.sorted()
            for name in described { await describe(name) }
        } catch is CancellationError {
            // The session was closed meanwhile (disconnected, or lost and connected again).
            return
        } catch {
            if noteFailure(error) { return }
            tablesError = Self.message(error)
        }
    }

    /// Reads a table's description (DescribeTable): its keys, indexes, status, billing and approximate size. The explorer
    /// does as a table's row opens or is selected; an area that changed a table calls it so the explorer follows.
    ///
    /// It returns once a read that began after the call has ended, so the description is never older than the call. A
    /// read running when it's called may have begun before the change the caller made, so the call waits for it and then
    /// reads once more; the calls that arrive meanwhile share that one read.
    func describe(_ table: String) async {
        let ticket = (describesAsked[table] ?? 0) + 1
        describesAsked[table] = ticket
        while session != nil, (describesAnswered[table] ?? 0) < ticket {
            if describing.contains(table) {
                await withCheckedContinuation { describeWaiters[table, default: []].append($0) }
            } else {
                await readDescription(table, answering: describesAsked[table] ?? ticket)
            }
        }
    }

    /// One DescribeTable of `table`, which answers the calls to `describe(_:)` up to `asked`; then the calls waiting on it
    /// go on.
    private func readDescription(_ table: String, answering asked: Int) async {
        describing.insert(table)
        treeChanged()
        defer {
            describing.remove(table)
            describesAnswered[table] = max(describesAnswered[table] ?? 0, asked)
            for waiter in describeWaiters.removeValue(forKey: table) ?? [] { waiter.resume() }
            treeChanged()
        }
        guard let session else { return }
        do {
            descriptions[table] = try await DynamoDBExplorerReads.describe(table, session: session)
            describeErrors[table] = nil
        } catch is CancellationError {
            return
        } catch {
            if noteFailure(error) { return }
            describeErrors[table] = Self.message(error)
        }
    }

    /// A table's description, read now or kept from before; nil when it can't be read.
    func description(of table: String) async -> DynamoDBTableDescription? {
        if let known = descriptions[table] { return known }
        await describe(table)
        return descriptions[table]
    }

    /// Forgets a table (an area deleted it), and lists the tables again.
    func tableDeleted(_ table: String) {
        tables?.removeAll { $0 == table }
        descriptions[table] = nil
        describeErrors[table] = nil
        treeChanged()
        Task { await listTables() }
    }

    func treeChanged() { workspace?.treeChanged() }
}

extension DynamoDBOpenConnection: RelationalConnectionDisplay {
    var displayColor: ConnectionColor? { color }
}

/// Where a DynamoDB connection's requests go, in words.
enum DynamoDBConnectionPlace {
    /// A few words: "us-west-2", "us-west-2 (FIPS)", "localhost:8000", a custom endpoint's host, or a DAX cluster's
    /// name with its region.
    static func short(_ profile: DynamoDBProfile) -> String {
        switch profile.deployment {
        case .aws:
            let server = profile.serverDescription
            return server.isEmpty ? "No region" : server
        case .local, .customEndpoint:
            let server = profile.serverDescription
            return server.isEmpty ? "No endpoint" : server
        case .dax:
            let cluster = profile.dax?.effectiveClusterName ?? ""
            let name = cluster.isEmpty ? "DAX" : cluster
            let region = profile.effectiveRegion
            return region.isEmpty ? name : name + " · " + region
        }
    }

    /// Longer, for the window's status line and the explorer's tooltip: what kind of place it is, then where.
    static func long(_ profile: DynamoDBProfile) -> String {
        switch profile.deployment {
        case .aws:
            "Amazon DynamoDB in " + short(profile)
        case .local:
            "DynamoDB local at " + short(profile)
        case .customEndpoint:
            "Amazon DynamoDB at " + short(profile) + (profile.effectiveRegion.isEmpty ? "" : " (" + profile.effectiveRegion + ")")
        case .dax:
            "DAX cluster " + short(profile)
        }
    }
}
