import Foundation
import Network
import os

/// The fronts of every endpoint, one listener each on 127.0.0.1, and the sessions they hold: what a CancelRequest, a
/// pause or a reboot reaches.
final class RedshiftStandInFronts: Sendable {
    let state: RedshiftStandInState
    let backend: RedshiftStandInBackend
    let identityProviders: RedshiftStandInIdentityProviders
    let context: RedshiftStandInTLSContext
    private let registry = OSAllocatedUnfairLock(initialState: Registry())
    private let listeners = RedshiftStandInLocked<[String: RedshiftStandInListener]>([:])
    /// What a CANCEL with a message left for each session (by process ID), and when.
    private let cancelMessages = RedshiftStandInLocked<[Int32: (message: String, at: ContinuousClock.Instant)]>([:])
    /// What the stand-in's SQL does with a client's text (`RedshiftStandInSQL.rewrite`; a test's own in tests).
    let rewrite: @Sendable (_ text: String, _ session: RedshiftStandInSQLSession) -> RedshiftStandInRewrite
    /// The query log's revision each database's copy has.
    private let logCopies = RedshiftStandInLocked<[String: Int64]>([:])
    /// The last copy of the query log asked for: each waits for the one before.
    private let lastLogCopy = RedshiftStandInLocked<Task<String?, Never>?>(nil)

    /// How long a CANCEL's message waits for the statement it cancels to fail.
    static let cancelMessageSeconds: Int64 = 30

    private struct Registry: Sendable {
        var sessions: [Int: RedshiftStandInSession] = [:]
        /// Connections a closed cluster takes and never answers (`--paused-connect silent`).
        var held: [NWConnection] = []
        var nextID = 1
        var isStopping = false
    }

    init(state: RedshiftStandInState, backend: RedshiftStandInBackend, identityProviders: RedshiftStandInIdentityProviders, tls: NWProtocolTLS.Options?,
         rewrite: @escaping @Sendable (_ text: String, _ session: RedshiftStandInSQLSession) -> RedshiftStandInRewrite = { RedshiftStandInSQL().rewrite($0, session: $1) }) {
        self.state = state
        self.backend = backend
        self.identityProviders = identityProviders
        self.rewrite = rewrite
        context = RedshiftStandInTLSContext(tls: tls)
    }

    // MARK: What sessions share

    /// The namespace GUID of an endpoint's cluster or workgroup, which its sessions report; nil when the control plane
    /// doesn't know it.
    func namespaceID(of endpoint: RedshiftStandInEndpoint) async -> String? {
        let plane = await state.controlPlane
        switch endpoint.deployment {
        case .provisioned:
            return plane.cluster(endpoint.target).flatMap { $0.namespaceARN.split(separator: ":").last.map(String.init) }
        case .serverless:
            return plane.workgroup(endpoint.target).flatMap { plane.namespace($0.namespaceName)?.id }
        }
    }

    /// Brings `database`'s copy of the query log up to date (the first copy into a database replaces what an earlier run
    /// left), after the copies asked for before. Returns why it failed.
    func pushQueryLog(into database: String) async -> String? {
        let copy = lastLogCopy.withLock { last -> Task<String?, Never> in
            let previous = last
            let next = Task { () -> String? in
                _ = await previous?.value
                return await self.copyQueryLog(into: database)
            }
            last = next
            return next
        }
        return await copy.value
    }

    private func copyQueryLog(into database: String) async -> String? {
        let known = logCopies.withLock { $0[database] }
        let (records, revision) = await state.queryLog(changedAfter: known ?? 0)
        guard known == nil || !records.isEmpty else { return nil }
        let sql = RedshiftStandInSetupSQL.queryLogSQL(records, replace: known == nil)
        do {
            try await backend.withLink(to: database) { link in
                _ = try await link.run(sql)
            }
            logCopies.withLock { $0[database] = revision }
            return nil
        } catch {
            return "\(error)"
        }
    }

    var configuration: RedshiftStandInConfiguration { state.configuration }

    /// Opens a listener for each endpoint the configuration names, and lets the state end their sessions.
    func start() async throws {
        for endpoint in configuration.endpoints {
            let listener = try await RedshiftStandInListener.start(parameters: RedshiftStandInStartFramer.listenerParameters(context: context),
                                                                   label: "RedshiftStandIn.\(endpoint.target)") { [weak self] connection in
                guard let self else {
                    connection.forceCancel()
                    return
                }
                Task { await self.serve(connection, endpoint: endpoint) }
            }
            listeners.withLock { $0[endpoint.host] = listener }
        }
        await state.setSessionEnder { [weak self] target, reason in
            await self?.endSessions(on: target, reason: reason)
        }
    }

    /// The local port of the endpoint named `host`.
    func port(of host: String) -> Int? {
        listeners.withLock { $0[host].map { Int($0.port) } }
    }

    private func serve(_ connection: NWConnection, endpoint: RedshiftStandInEndpoint) async {
        await state.record(.connected(endpoint: endpoint.host))
        if case .closed(let status) = await state.admission(to: endpoint) {
            let kind = endpoint.deployment == .provisioned ? "cluster" : "workgroup"
            await state.record(.refused(endpoint: endpoint.host, reason: "the \(kind) is \(status)"))
            if configuration.pausedConnect == .silent, hold(connection) { return }
            connection.forceCancel()
            return
        }
        let session = registry.withLock { registry -> RedshiftStandInSession? in
            guard !registry.isStopping else { return nil }
            let session = RedshiftStandInSession(id: registry.nextID, endpoint: endpoint, fronts: self, connection: connection)
            registry.nextID += 1
            registry.sessions[session.id] = session
            return session
        }
        guard let session else {
            connection.forceCancel()
            return
        }
        await session.run()
        _ = registry.withLock { $0.sessions.removeValue(forKey: session.id) }
    }

    /// Keeps a connection without ever answering it; false when the stand-in is stopping.
    private func hold(_ connection: NWConnection) -> Bool {
        registry.withLock { registry in
            guard !registry.isStopping else { return false }
            registry.held.append(connection)
            return true
        }
    }

    /// How many connections the endpoint holds, signed in or not.
    func sessionCount(on endpoint: RedshiftStandInEndpoint) -> Int {
        registry.withLock { registry in registry.sessions.values.reduce(0) { $0 + ($1.endpoint.host == endpoint.host ? 1 : 0) } }
    }

    /// Passes a CancelRequest on to the session it names, if one does.
    func cancel(processID: Int32, key: [UInt8]) async {
        let session = registry.withLock { registry in registry.sessions.values.first { $0.matches(processID: processID, key: key) } }
        await session?.cancelRunning()
    }

    /// Leaves `message` for the statement the session with `processID` is about to lose to a CANCEL: its client is told
    /// that instead of Redshift's "Query (…) cancelled on user's request".
    func setCancelMessage(_ message: String, for processID: Int32) {
        cancelMessages.withLock { $0[processID] = (message, ContinuousClock.now) }
    }

    /// The message a CANCEL left for the session with `processID` in the last half minute, taken.
    func takeCancelMessage(for processID: Int32) -> String? {
        cancelMessages.withLock { messages in
            guard let left = messages.removeValue(forKey: processID), ContinuousClock.now - left.at < .seconds(Self.cancelMessageSeconds) else { return nil }
            return left.message
        }
    }

    /// Ends every session on the cluster or workgroup `target` (every session when nil), telling each client `reason`.
    func endSessions(on target: String?, reason: String) async {
        let sessions = registry.withLock { Array($0.sessions.values) }.filter { target == nil || $0.endpoint.target == target }
        await withTaskGroup(of: Void.self) { group in
            for session in sessions {
                group.addTask { await session.end(reason: reason) }
            }
        }
    }

    /// Stops listening, ends every session and closes the stand-in's own connections.
    func stop() async {
        let held = registry.withLock { registry -> [NWConnection] in
            registry.isStopping = true
            defer { registry.held = [] }
            return registry.held
        }
        held.forEach { $0.forceCancel() }
        let open = listeners.withLock { listeners -> [RedshiftStandInListener] in
            defer { listeners = [:] }
            return Array(listeners.values)
        }
        open.forEach { $0.stop() }
        await endSessions(on: nil, reason: "terminating connection due to administrator command")
        for _ in 0..<40 where registry.withLock({ !$0.sessions.isEmpty }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        await backend.close()
    }
}
