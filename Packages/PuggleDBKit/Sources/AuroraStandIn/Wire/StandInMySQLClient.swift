import Foundation
import Network
import os
import PuggleDBKit

/// A small MySQL client: what the stand-in needs to sign in to the MySQL servers behind it and to set them up, and what
/// its tests need to play a client of the stand-in. It signs in with `mysql_native_password`, `caching_sha2_password`
/// (the full sign-in only over TLS) and `mysql_clear_password` (only over TLS), follows plug-in switches, and runs
/// statements with the text protocol and prepared statements without parameters.
final class StandInMySQLClient: Sendable {
    let channel: StandInPacketChannel
    /// The server’s first packet: its greeting.
    let greetingPacket: StandInPacket
    let greeting: StandInGreeting
    private let mailbox: StandInClientTLSMailbox
    private let ready: StandInLatch<Void>
    private let negotiated = OSAllocatedUnfairLock<StandInCapabilities?>(initialState: nil)
    private let trace = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [])

    private init(channel: StandInPacketChannel, greetingPacket: StandInPacket, greeting: StandInGreeting, mailbox: StandInClientTLSMailbox,
                 ready: StandInLatch<Void>) {
        self.channel = channel
        self.greetingPacket = greetingPacket
        self.greeting = greeting
        self.mailbox = mailbox
        self.ready = ready
    }

    /// Connects to `host:port` and reads the greeting; the connection then waits for the sign-in, which starts TLS
    /// (when `tls` is given and the server offers it) with an SSLRequest naming the sign-in’s own capabilities. Throws
    /// the server’s error when it sends one instead of a greeting.
    static func open(host: String, port: Int, tls: StandInFraming.Verification?, timeout: Double = 15) async throws -> StandInMySQLClient {
        let queue = DispatchQueue(label: "AuroraStandIn.client")
        let mailbox = StandInClientTLSMailbox(tls: tls.map { StandInFraming.clientTLS($0, queue: queue) })
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw StandInWireError("\(port) isn’t a port.") }
        // From a free local port of its own (`LoopbackConnection`), not one the system remembers for this port.
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort,
                                      using: LoopbackConnection.ownLocalPort(StandInFraming.clientParameters(mailbox: mailbox), to: NWEndpoint.Host(host)))
        let ready = StandInLatch<Void>()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.resolve(.success(()))
            case .failed(let error):
                mailbox.greeting.resolve(.failure(error))
                ready.resolve(.failure(error))
            case .waiting(let error):
                mailbox.greeting.resolve(.failure(error))
                ready.resolve(.failure(error))
                connection.cancel()
            case .cancelled:
                mailbox.greeting.resolve(.failure(StandInConnectionClosed()))
                ready.resolve(.failure(StandInConnectionClosed()))
            default:
                break
            }
        }
        connection.start(queue: queue)
        let packet: StandInPacket
        do {
            packet = try await StandInNetwork.withTimeout(timeout, cancelling: connection) { try await mailbox.greeting.value() }
            let greeting = try StandInGreeting(payload: packet.payload)
            return StandInMySQLClient(channel: StandInPacketChannel(connection), greetingPacket: packet, greeting: greeting, mailbox: mailbox, ready: ready)
        } catch {
            connection.cancel()
            throw error
        }
    }

    /// Whether TLS was started after the greeting (known once the sign-in has begun).
    var usesTLS: Bool { mailbox.startedTLS }

    /// Whether the sign-in will start TLS: the client has it and the server offers it.
    private var willUseTLS: Bool { mailbox.tls != nil && greeting.capabilities.contains(.ssl) }

    /// The sequence number of the client’s answer to the greeting: one past the SSLRequest with TLS, one past the
    /// greeting without.
    var answerSequence: UInt8 { greetingPacket.sequence &+ (usesTLS ? 2 : 1) }

    /// Lets the held connection go on for `request`: sends the SSLRequest naming exactly the capabilities, character
    /// set and largest packet the answer will (MySQL reads them there, not from the answer sent over TLS), starts TLS,
    /// and waits until the connection is ready. Returns the capabilities; the second call returns the first’s.
    @discardableResult
    func prepare(for request: SignIn) async throws -> StandInCapabilities {
        if let flags = negotiated.withLock({ $0 }) { return flags }
        let flags = handshakeCapabilities(for: request)
        negotiated.withLock { $0 = flags }
        _ = mailbox.proceed(capabilities: flags, characterSet: request.characterSet, maxPacketSize: request.maxPacketSize)
        try await StandInNetwork.withTimeout(15, cancelling: channel.connection) { try await self.ready.value() }
        return flags
    }

    /// The capabilities both sides agreed on when signing in.
    var capabilities: StandInCapabilities { negotiated.withLock { $0 } ?? [] }

    /// The sign-in packets the server sent after the answer (plug-in switches, more data), as they came: what tests read
    /// to tell caching_sha2_password’s full sign-in from its fast one.
    var signInTrace: [[UInt8]] { trace.withLock { $0 } }


    // MARK: Signing in

    /// What to sign in with.
    struct SignIn: Sendable {
        var user: String
        var password: String
        var database: String?
        /// What the client says it can do; only what the server offers is kept.
        var capabilities: StandInCapabilities = .clientDefault
        var characterSet: UInt8 = 255
        var maxPacketSize: UInt32 = 16 * 1024 * 1024
        var attributes: [StandInAttribute] = []
        /// The plug-in to answer the greeting with; the server’s default when nil.
        var plugin: String?
        /// Whether the password may go in clear text without TLS.
        var allowsClearTextWithoutTLS = false

        init(user: String, password: String, database: String? = nil, capabilities: StandInCapabilities = .clientDefault, characterSet: UInt8 = 255,
             attributes: [StandInAttribute] = [], plugin: String? = nil) {
            self.user = user
            self.password = password
            self.database = database
            self.capabilities = capabilities
            self.characterSet = characterSet
            self.attributes = attributes
            self.plugin = plugin
        }
    }

    /// How signing in ended: the server’s final OK or error packet, as it came.
    enum SignInOutcome: Sendable {
        case signedIn(StandInPacket)
        case refused(StandInPacket)

        /// The server’s error, when it refused.
        var error: StandInServerError? {
            if case .refused(let packet) = self { return StandInServerError(payload: packet.payload) }
            return nil
        }
    }

    /// The capabilities a sign-in sends: what it asks for that the server offers, with `ssl` exactly when TLS is on,
    /// and the database flag when there’s a database.
    func handshakeCapabilities(for request: SignIn) -> StandInCapabilities {
        var flags = request.capabilities.intersection(greeting.capabilities)
        flags.insert([.protocol41, .secureConnection])
        if greeting.capabilities.contains(.pluginAuth) { flags.insert(.pluginAuth) }
        if willUseTLS { flags.insert(.ssl) } else { flags.remove(.ssl) }
        if request.database != nil, greeting.capabilities.contains(.connectWithDatabase) { flags.insert(.connectWithDatabase) } else { flags.remove(.connectWithDatabase) }
        flags.remove([.compress, .zstdCompression, .verifyServerCertificate])
        return flags
    }

    /// Signs in and returns the server’s final packet. Throws for an exchange the client can’t finish (a plug-in it
    /// doesn’t know, a clear-text password without TLS, a broken packet).
    func signIn(_ request: SignIn) async throws -> SignInOutcome {
        let flags = try await prepare(for: request)
        let plugin = request.plugin ?? greeting.authPlugin
        let response = StandInHandshakeResponse(capabilities: flags, maxPacketSize: request.maxPacketSize, characterSet: request.characterSet,
                                                user: request.user, authResponse: try proof(plugin: plugin, request: request, data: greeting.scramble),
                                                database: request.database, authPlugin: plugin, attributes: request.attributes)
        var sequence = answerSequence
        try await channel.write(StandInPacket(sequence: sequence, payload: response.payload))
        var currentPlugin = plugin
        while true {
            let packet = try await channel.read(timeout: 30)
            sequence = packet.sequence &+ 1
            if packet.payload.first == 0xFE || packet.payload.first == 0x01 { trace.withLock { $0.append(packet.payload) } }
            switch packet.payload.first {
            case 0x00:
                return .signedIn(packet)
            case 0xFF:
                return .refused(packet)
            case 0xFE:
                guard let change = StandInAuthSwitch(payload: packet.payload) else { throw StandInWireError("The server asked for the old pre-4.1 sign-in.") }
                currentPlugin = change.plugin
                try await channel.write(StandInPacket(sequence: sequence, payload: try proof(plugin: change.plugin, request: request, data: change.data)))
            case 0x01:
                let data = Array(packet.payload.dropFirst())
                guard currentPlugin == StandInAuthPlugin.cachingSHA2 else { throw StandInWireError("The server sent more sign-in data for \(currentPlugin).") }
                if data == [0x03] { continue }
                guard data == [0x04] else { throw StandInWireError("The server sent sign-in data the client doesn’t understand.") }
                guard usesTLS || request.allowsClearTextWithoutTLS else {
                    throw StandInWireError("caching_sha2_password’s full sign-in needs TLS here (the client has no RSA key exchange).")
                }
                try await channel.write(StandInPacket(sequence: sequence, payload: Array(request.password.utf8) + [0]))
            default:
                throw StandInWireError("The server sent a packet the client doesn’t expect while signing in.")
            }
        }
    }

    /// What a plug-in sends for the password and `data`.
    private func proof(plugin: String, request: SignIn, data: [UInt8]) throws -> [UInt8] {
        switch plugin {
        case StandInAuthPlugin.nativePassword:
            return StandInScramble.nativePassword(request.password, scramble: data)
        case StandInAuthPlugin.cachingSHA2:
            return StandInScramble.cachingSHA2(request.password, scramble: data)
        case StandInAuthPlugin.clearPassword:
            guard usesTLS || request.allowsClearTextWithoutTLS else { throw StandInWireError("mysql_clear_password needs TLS.") }
            return Array(request.password.utf8) + [0]
        default:
            throw StandInWireError("The client doesn’t know the sign-in plug-in \(plugin).")
        }
    }

    /// Signs in and throws the server’s error when it refuses.
    func signInOrThrow(_ request: SignIn) async throws {
        if let error = try await signIn(request).error { throw error }
    }

    // MARK: Statements

    /// One result of a statement: columns and rows for a result set, none for a statement without one, and the OK or
    /// EOF that ended it.
    struct Result: Sendable {
        var columns: [String] = []
        /// MySQL’s type of each column.
        var columnTypes: [MySQLFieldType] = []
        var rows: [[String?]] = []
        var ok = StandInOK()

        /// The first row’s first value.
        var scalar: String? { rows.first?.first ?? nil }
    }

    /// Runs `sql` with the text protocol and returns every result it gave. Throws the server’s error. A request for a
    /// local file is refused.
    func query(_ sql: String, timeout: Double = 60) async throws -> [Result] {
        try await channel.write(StandInPacket(sequence: 0, payload: [StandInCommand.query] + Array(sql.utf8)))
        return try await readResults(binary: false, timeout: timeout)
    }

    /// Runs `sql` and throws unless it succeeds; its results are dropped.
    func run(_ sql: String) async throws {
        _ = try await query(sql)
    }

    /// Reads results until the server says there are no more.
    private func readResults(binary: Bool, timeout: Double) async throws -> [Result] {
        var results: [Result] = []
        while true {
            let first = try await channel.read(timeout: timeout)
            if let error = StandInServerError(payload: first.payload) { throw error }
            var result = Result()
            if first.payload.first == 0x00 {
                result.ok = StandInOK(payload: first.payload) ?? StandInOK()
            } else if first.payload.first == 0xFB {
                try await channel.write(StandInPacket(sequence: first.sequence &+ 1, payload: []))
                continue
            } else {
                var reader = StandInReader(first.payload)
                let count = Int(try reader.lengthEncodedInteger() ?? 0)
                for _ in 0..<count {
                    let (name, type) = try Self.columnDefinition(try await channel.read(timeout: timeout).payload)
                    result.columns.append(name)
                    result.columnTypes.append(type)
                }
                let deprecatesEOF = capabilities.contains(.deprecateEOF)
                if !deprecatesEOF { _ = try await channel.read(timeout: timeout) }
                while true {
                    let row = try await channel.read(timeout: timeout)
                    if let error = StandInServerError(payload: row.payload) { throw error }
                    if row.payload.first == 0xFE, row.payload.count < StandInPacket.maxPayload, deprecatesEOF || row.payload.count < 9 {
                        if deprecatesEOF {
                            result.ok = StandInOK(payload: row.payload) ?? StandInOK()
                        } else {
                            var eof = StandInReader(Array(row.payload.dropFirst()))
                            result.ok.warnings = (try? eof.uint16()) ?? 0
                            result.ok.status = (try? eof.uint16()) ?? 0
                        }
                        break
                    }
                    result.rows.append(binary ? try Self.binaryRow(row.payload, types: result.columnTypes) : try Self.textRow(row.payload, count: count))
                }
            }
            results.append(result)
            if result.ok.status & 0x0008 == 0 { return results }
        }
    }

    /// A column definition’s name and type.
    private static func columnDefinition(_ payload: [UInt8]) throws -> (String, MySQLFieldType) {
        var reader = StandInReader(payload)
        for _ in 0..<4 { _ = try reader.lengthEncodedBytes() }
        let name = String(decoding: try reader.lengthEncodedBytes() ?? [], as: UTF8.self)
        _ = try reader.lengthEncodedBytes()
        _ = try reader.lengthEncodedInteger()
        try reader.skip(2 + 4)
        let type = MySQLFieldType(rawValue: try reader.byte()) ?? .varString
        return (name, type)
    }

    private static func textRow(_ payload: [UInt8], count: Int) throws -> [String?] {
        var reader = StandInReader(payload)
        return try (0..<count).map { _ in try reader.lengthEncodedBytes().map { String(decoding: $0, as: UTF8.self) } }
    }

    /// A binary row’s values: numbers and strings as text, dates and times as their bytes in hex.
    private static func binaryRow(_ payload: [UInt8], types: [MySQLFieldType]) throws -> [String?] {
        var reader = StandInReader(payload)
        try reader.skip(1)
        let bitmap = try reader.bytes((types.count + 7 + 2) / 8)
        var values: [String?] = []
        for (index, type) in types.enumerated() {
            let bit = index + 2
            if bitmap[bit / 8] & (1 << (bit % 8)) != 0 {
                values.append(nil)
                continue
            }
            switch type.binaryLayout {
            case .fixed(let size):
                let value = try reader.integer(size)
                switch (type, size) {
                case (.double, _): values.append(String(Double(bitPattern: value)))
                case (.float, _): values.append(String(Float(bitPattern: UInt32(truncatingIfNeeded: value))))
                case (_, 0): values.append(nil)
                default:
                    // Sign-extended: the stand-in’s statements never read unsigned values this large.
                    let shift = UInt64(64 - 8 * size)
                    values.append(String(Int64(bitPattern: value << shift) >> Int64(shift)))
                }
            case .lengthByte:
                values.append(try reader.bytes(Int(try reader.byte())).map { String(format: "%02x", $0) }.joined())
            case .lengthEncoded:
                values.append(String(decoding: try reader.lengthEncodedBytes() ?? [], as: UTF8.self))
            }
        }
        return values
    }

    /// A prepared statement: its ID and its columns’ names.
    struct Prepared: Sendable {
        var id: UInt32
        var columns: [String]
        var parameterCount: Int
    }

    /// Prepares `sql` (COM_STMT_PREPARE). Throws the server’s error.
    func prepare(_ sql: String) async throws -> Prepared {
        try await channel.write(StandInPacket(sequence: 0, payload: [StandInCommand.statementPrepare] + Array(sql.utf8)))
        let first = try await channel.read(timeout: 30)
        if let error = StandInServerError(payload: first.payload) { throw error }
        var reader = StandInReader(first.payload)
        try reader.skip(1)
        let id = try reader.uint32()
        let columnCount = Int(try reader.uint16())
        let parameterCount = Int(try reader.uint16())
        let deprecatesEOF = capabilities.contains(.deprecateEOF)
        if parameterCount > 0 {
            for _ in 0..<parameterCount { _ = try await channel.read(timeout: 30) }
            if !deprecatesEOF { _ = try await channel.read(timeout: 30) }
        }
        var columns: [String] = []
        if columnCount > 0 {
            for _ in 0..<columnCount { columns.append(try Self.columnDefinition(try await channel.read(timeout: 30).payload).0) }
            if !deprecatesEOF { _ = try await channel.read(timeout: 30) }
        }
        return Prepared(id: id, columns: columns, parameterCount: parameterCount)
    }

    /// Runs a prepared statement without parameters (COM_STMT_EXECUTE) and returns its results.
    func execute(_ statement: Prepared) async throws -> [Result] {
        var writer = StandInWriter()
        writer.byte(StandInCommand.statementExecute)
        writer.uint32(statement.id)
        writer.byte(0)
        writer.uint32(1)
        try await channel.write(StandInPacket(sequence: 0, payload: writer.bytes))
        return try await readResults(binary: true, timeout: 60)
    }

    /// Sends a command that’s answered by one OK or error packet (COM_PING, COM_RESET_CONNECTION, COM_INIT_DB…), and
    /// returns the OK. Throws the server’s error.
    @discardableResult
    func simpleCommand(_ command: UInt8, _ argument: [UInt8] = []) async throws -> StandInOK {
        try await channel.write(StandInPacket(sequence: 0, payload: [command] + argument))
        let reply = try await channel.read(timeout: 30)
        if let error = StandInServerError(payload: reply.payload) { throw error }
        return StandInOK(payload: reply.payload) ?? StandInOK()
    }

    func ping() async throws {
        try await simpleCommand(StandInCommand.ping)
    }

    func resetConnection() async throws {
        try await simpleCommand(StandInCommand.resetConnection)
    }

    /// Says goodbye (COM_QUIT) and closes the connection.
    func quit() async {
        try? await channel.write(StandInPacket(sequence: 0, payload: [StandInCommand.quit]))
        channel.close()
    }

    /// Closes the connection without a word.
    func close() {
        channel.close()
    }
}
