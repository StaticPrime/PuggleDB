import Foundation
internal import CSQLite

// MARK: Opening handles

/// How each of a session's handles opens its file: read-write or read-only (immutable through a `file:` URI), with the
/// profile's busy timeout and foreign keys, and the session's attached databases.
struct SQLiteOpener: Sendable {
    let access: SQLiteFileAccess
    let readOnly: Bool
    let immutable: Bool
    let busyTimeoutMilliseconds: Int
    let enforcesForeignKeys: Bool
    let attachments: SQLiteAttachmentRegistry

    var file: SQLiteFileFacts { SQLiteFileFacts(fileName: access.fileName, folderToAskFor: access.folderToAskFor) }

    func openHandle() async throws(SQLiteError) -> SQLiteHandle {
        let handle = SQLiteHandle(file: file, busyTimeoutMilliseconds: busyTimeoutMilliseconds, attachments: attachments, access: access)
        let filename = immutable ? SQLiteConnectionString.uri(path: access.url.path, query: "immutable=1") : access.url.path
        try await handle.open(filename: filename, flags: readOnly || immutable ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE,
                              enforcesForeignKeys: enforcesForeignKeys)
        return handle
    }
}

// MARK: The pool

/// The handles a session lends for short work (the explorer, catalog reads, a table's pages), each to one caller at a
/// time, as a connection to the database the caller named. At most `maxSize` are lent at once (but a caller that holds
/// them all, a use inside its own, gets one more); a few idle ones are kept. One given back in a transaction is closed,
/// which rolls it back.
actor SQLitePool {
    static let maxIdle = 3
    let maxSize: Int
    private let open: @Sendable () async throws -> SQLiteHandle
    private var idle: [SQLiteHandle] = []
    private var lent: [ObjectIdentifier: SQLiteClientConnection] = [:]
    private var opening = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isClosed = false

    init(maxSize: Int = 6, open: @escaping @Sendable () async throws -> SQLiteHandle) {
        self.maxSize = max(maxSize, 1)
        self.open = open
    }

    /// Keeps a handle opened outside the pool (the session's first) as an idle one.
    func adopt(_ handle: SQLiteHandle) async {
        if isClosed || idle.count >= Self.maxIdle { await handle.close() } else { idle.append(handle) }
    }

    func checkOut(database: String) async throws -> SQLiteClientConnection {
        while true {
            guard !isClosed else { throw SQLiteErrors.closed }
            try Task.checkCancellation()
            if let handle = idle.popLast() {
                guard await handle.isReusable else {
                    await handle.close()
                    continue
                }
                return lend(handle, to: database)
            }
            if lent.count + opening < maxSize || !anotherCallerHoldsOne {
                opening += 1
                let handle: SQLiteHandle
                do {
                    handle = try await open()
                } catch {
                    opening -= 1
                    wakeOne()
                    throw error
                }
                opening -= 1
                guard !isClosed else {
                    await handle.close()
                    throw SQLiteErrors.closed
                }
                return lend(handle, to: database)
            }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private func lend(_ handle: SQLiteHandle, to database: String) -> SQLiteClientConnection {
        let connection = SQLiteClientConnection(handle: handle, database: database, ownsHandle: false)
        lent[ObjectIdentifier(connection)] = connection
        return connection
    }

    /// Whether a connection is lent to a caller other than the running task: one that will come back without it.
    private var anotherCallerHoldsOne: Bool {
        lent.values.contains { !PooledConnections.isHeld($0) }
    }

    func checkIn(_ connection: SQLiteClientConnection) async {
        guard lent.removeValue(forKey: ObjectIdentifier(connection)) != nil else { return }
        await connection.setMessageHandler(nil)
        let handle = connection.handle
        let reusable = await handle.isReusable
        if reusable, !isClosed, idle.count < Self.maxIdle {
            idle.append(handle)
        } else {
            await handle.close()
        }
        wakeOne()
    }

    private func wakeOne() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }

    /// Closes every handle, lent ones too: what runs on them stops.
    func close() async {
        isClosed = true
        let handles = idle + lent.values.map(\.handle)
        idle = []
        lent = [:]
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
        for handle in handles {
            handle.interruptTarget.cancelActive()
            await handle.close()
        }
    }
}

// MARK: The session

/// An open SQLite database: the pool for short work, a handle of its own for each `openConnection`, the attached
/// databases every handle shares, and PuggleDB's access to the files, given up at `disconnect()`.
final class SQLiteClientSession: SQLiteSession, @unchecked Sendable {
    let kind = DatabaseKind.sqlite
    let dialect: any RelationalDialect
    let serverDescription: String
    let serverVersion = SQLiteLibrary.version
    let sqliteVersion = SQLiteLibrary.version
    let user = ""
    let isReadOnly: Bool
    let defaultDatabase = "main"
    let profile: SQLiteProfile
    let fileURL: URL

    private let opener: SQLiteOpener
    private let pool: SQLitePool
    private let registry: SQLiteAttachmentRegistry
    private let lock = NSLock()
    private var dedicated: [ObjectIdentifier: WeakSQLiteConnection] = [:]
    private var attached: [(attachment: SQLiteAttachment, access: SQLiteFileAccess)] = []
    private var isDisconnected = false

    private init(profile: SQLiteProfile, opener: SQLiteOpener, pool: SQLitePool, isReadOnly: Bool,
                 attached: [(attachment: SQLiteAttachment, access: SQLiteFileAccess)]) {
        self.profile = profile
        self.opener = opener
        self.pool = pool
        registry = opener.attachments
        fileURL = opener.access.url
        self.isReadOnly = isReadOnly
        self.attached = attached
        dialect = SQLiteDialect(sqliteVersion: SQLiteLibrary.version)
        serverDescription = "SQLite \(SQLiteLibrary.version)" + (isReadOnly ? ", read-only" : "")
    }

    /// Opens a profile's file: reaches it (and its attached databases' files), opens a first handle, which checks the
    /// file, and keeps it in the pool. An attached database whose file can't be reached is left out (`attachments`
    /// says which are attached).
    static func open(_ profile: SQLiteProfile) async throws(SQLiteError) -> SQLiteClientSession {
        let access = try await reach(fileBookmark: profile.fileBookmark, path: profile.path, folderBookmark: profile.folderBookmark,
                                     writable: !profile.opensReadOnly, relatedItems: !profile.isImmutable)
        var opened = profile
        if let renewed = access.renewedFileBookmark { opened.fileBookmark = renewed }
        if let renewed = access.renewedFolderBookmark { opened.folderBookmark = renewed }
        opened.path = access.url.path

        let registry = SQLiteAttachmentRegistry()
        var attached: [(attachment: SQLiteAttachment, access: SQLiteFileAccess)] = []
        for var attachment in profile.attachments {
            guard Self.problem(naming: attachment.schemaName, among: attached.map(\.attachment)) == nil,
                  let reached = try? await reach(fileBookmark: attachment.fileBookmark, path: attachment.path, folderBookmark: nil,
                                                 writable: !attachment.isReadOnly && !profile.opensReadOnly)
            else { continue }
            if let renewed = reached.renewedFileBookmark { attachment.fileBookmark = renewed }
            attachment.path = reached.url.path
            registry.add(entry(for: attachment, at: reached.url))
            attached.append((attachment, reached))
        }
        opened.attachments = profile.attachments.map { saved in
            attached.first { $0.attachment.schemaName == saved.schemaName }?.attachment ?? saved
        }

        let opener = SQLiteOpener(access: access, readOnly: profile.isReadOnly, immutable: profile.isImmutable,
                                  busyTimeoutMilliseconds: profile.busyTimeoutMilliseconds, enforcesForeignKeys: profile.enforcesForeignKeys,
                                  attachments: registry)
        let first: SQLiteHandle
        do {
            first = try await opener.openHandle()
        } catch {
            for item in attached { item.access.end() }
            access.end()
            throw error
        }
        let fileIsReadOnly = await first.isReadOnly("main")
        let isReadOnly = profile.opensReadOnly || fileIsReadOnly
        let pool = SQLitePool { try await opener.openHandle() }
        await pool.adopt(first)
        return SQLiteClientSession(profile: opened, opener: opener, pool: pool, isReadOnly: isReadOnly, attached: attached)
    }

    /// Reaches a file (off Swift's shared threads: resolving a bookmark may block), then, in the sandbox, its related
    /// items for SQLite's files beside it, for writing when `writable`. An immutable database (`relatedItems` false) is
    /// read without them.
    static func reach(fileBookmark: Data?, path: String, folderBookmark: Data?, writable: Bool, relatedItems: Bool = true) async throws(SQLiteError)
        -> SQLiteFileAccess {
        let result: Result<SQLiteFileAccess, SQLiteError> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(SQLiteError) {
                    continuation.resume(returning: .success(try SQLiteFileAccess.reach(fileBookmark: fileBookmark, path: path, folderBookmark: folderBookmark)))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        let access = try result.get()
        if relatedItems, !access.hasFolder, SQLiteRelatedItemPresenter.areNeeded {
            access.keep(await SQLiteRelatedItemPresenter.present(relatedItemsOf: access.url, writing: writable))
        }
        return access
    }

    // MARK: Databases

    func databases() async throws -> [RelationalDatabase] {
        try await withPooledHandle { handle in
            var databases = [RelationalDatabase(name: "main", sizeBytes: try await Self.size(of: "main", on: handle)),
                             RelationalDatabase(name: "temp", isSystem: true)]
            for row in try await handle.rows("PRAGMA database_list") {
                guard row.count >= 2, let name = row[1], name != "main", name != "temp" else { continue }
                databases.append(RelationalDatabase(name: name, sizeBytes: try await Self.size(of: name, on: handle)))
            }
            return databases
        }
    }

    private static func size(of schema: String, on handle: SQLiteHandle) async throws(SQLiteError) -> Int64? {
        let quoted = SQLiteAttachmentRegistry.quoted(schema)
        guard let pages = number(try await handle.rows("PRAGMA \(quoted).page_count")),
              let size = number(try await handle.rows("PRAGMA \(quoted).page_size")) else { return nil }
        return pages * size
    }

    /// The first value of rows of PuggleDB's own, as a whole number.
    private static func number(_ rows: [RelationalRow]) -> Int64? {
        guard let value = rows.first?.first, let text = value else { return nil }
        return Int64(text)
    }

    // MARK: Connections

    func withConnection<T: Sendable>(to database: String, _ body: @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        let connection = try await pool.checkOut(database: Self.databaseName(database))
        do {
            let value = try await PooledConnections.holding(connection) { try await body(connection) }
            await pool.checkIn(connection)
            return value
        } catch {
            await pool.checkIn(connection)
            throw error
        }
    }

    private func withPooledHandle<T: Sendable>(_ body: @Sendable (SQLiteHandle) async throws -> T) async throws -> T {
        try await withConnection(to: defaultDatabase) { connection in
            try await body((connection as! SQLiteClientConnection).handle)
        }
    }

    func openConnection(to database: String) async throws -> any RelationalConnection {
        try await openSQLiteConnection(to: database)
    }

    func openSQLiteConnection(to database: String) async throws -> any SQLiteConnection {
        guard !lock.withLock({ isDisconnected }) else { throw SQLiteErrors.closed }
        let handle = try await opener.openHandle()
        let key = ObjectIdentifier(handle)
        let connection = SQLiteClientConnection(handle: handle, database: Self.databaseName(database), ownsHandle: true) { [weak self] in
            self?.lock.withLock { _ = self?.dedicated.removeValue(forKey: key) }
        }
        let kept = lock.withLock {
            guard !isDisconnected else { return false }
            dedicated[key] = WeakSQLiteConnection(connection: connection)
            return true
        }
        guard kept else {
            await connection.close()
            throw SQLiteErrors.closed
        }
        return connection
    }

    private static func databaseName(_ database: String) -> String {
        let name = database.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "main" : name
    }

    func disconnect() async {
        let (connections, accesses) = lock.withLock { () -> ([SQLiteClientConnection], [SQLiteFileAccess]) in
            isDisconnected = true
            let connections = dedicated.values.compactMap(\.connection)
            let accesses = attached.map(\.access)
            dedicated = [:]
            attached = []
            return (connections, accesses)
        }
        await pool.close()
        for connection in connections { await connection.close() }
        for access in accesses { access.end() }
        opener.access.end()
    }

    // MARK: Attached databases

    var attachments: [SQLiteAttachment] {
        get async { lock.withLock { attached.map(\.attachment) } }
    }

    func attach(_ attachment: SQLiteAttachment) async throws {
        var attachment = attachment
        attachment.schemaName = attachment.schemaName.trimmingCharacters(in: .whitespaces)
        if let problem = lock.withLock({ Self.problem(naming: attachment.schemaName, among: attached.map(\.attachment)) }) {
            throw SQLiteError(.other, message: problem)
        }
        let access = try await Self.reach(fileBookmark: attachment.fileBookmark, path: attachment.path, folderBookmark: nil,
                                          writable: !attachment.isReadOnly && !isReadOnly)
        if let renewed = access.renewedFileBookmark { attachment.fileBookmark = renewed }
        attachment.path = access.url.path
        registry.add(Self.entry(for: attachment, at: access.url))
        do {
            try await withPooledHandle { handle in try await handle.applyAttachments() }
        } catch {
            registry.remove(attachment.schemaName)
            access.end()
            throw error
        }
        lock.withLock { attached.append((attachment, access)) }
    }

    func detach(_ schemaName: String) async throws {
        let removed = lock.withLock { () -> SQLiteFileAccess? in
            guard let index = attached.firstIndex(where: { $0.attachment.schemaName.caseInsensitiveCompare(schemaName) == .orderedSame }) else {
                return nil
            }
            return attached.remove(at: index).access
        }
        guard let removed else { throw SQLiteError(.other, message: "No database named “\(schemaName)” is attached.") }
        registry.remove(schemaName)
        defer { removed.end() }
        try await withPooledHandle { handle in try await handle.applyAttachments() }
    }

    /// What's wrong with a name for an attached database, if anything.
    static func problem(naming name: String, among attached: [SQLiteAttachment]) -> String? {
        if name.isEmpty { return "Give the attached database a name." }
        if ["main", "temp"].contains(name.lowercased()) || attached.contains(where: { $0.schemaName.caseInsensitiveCompare(name) == .orderedSame }) {
            return "“\(name)” is already a database’s name on this connection. Choose another."
        }
        return nil
    }

    /// What ATTACH opens for an attachment: its path, or a `file:` URI read-only.
    private static func entry(for attachment: SQLiteAttachment, at url: URL) -> SQLiteAttachmentRegistry.Entry {
        SQLiteAttachmentRegistry.Entry(schemaName: attachment.schemaName,
                                       filename: attachment.isReadOnly ? SQLiteConnectionString.uri(path: url.path, query: "mode=ro") : url.path)
    }
}

/// A dedicated connection the session closes at `disconnect()`, without keeping it alive.
struct WeakSQLiteConnection {
    weak var connection: SQLiteClientConnection?
}
