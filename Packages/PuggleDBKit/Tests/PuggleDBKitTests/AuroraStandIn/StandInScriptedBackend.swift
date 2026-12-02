import Foundation
import Network
import os
@testable import AuroraStandIn

/// A MySQL server in the test’s process for the stand-in to stand in front of: a greeting, TLS with the stand-in’s test
/// identity, sign-in for its accounts (`mysql_native_password`, or `caching_sha2_password` with the full sign-in over
/// TLS), and statements. A SELECT returns one row holding the statement as it arrived, so a test sees what the stand-in
/// sent; writes fail with 1792 once `transaction_read_only` is on, as MySQL’s do; anything else is OK. Everything
/// received is recorded.
final class StandInScriptedBackend: Sendable {
    struct Account: Sendable {
        var password: String
        var plugin: String
    }

    struct Settings: Sendable {
        var serverVersion = "8.0.42"
        var defaultPlugin = StandInAuthPlugin.nativePassword
        var accounts: [String: Account] = [
            "admin": Account(password: "admin-pw", plugin: StandInAuthPlugin.nativePassword),
            "puggledb_iam": Account(password: "iam-pw", plugin: StandInAuthPlugin.nativePassword),
        ]
    }

    /// A sign-in the server took.
    struct SignIn: Hashable, Sendable {
        var user: String
        var database: String?
        var usedTLS: Bool
    }

    let settings: Settings
    private let listener: StandInListener
    private let log: Log

    /// What the server received.
    final class Log: Sendable {
        let statements = StandInRecorder<String>()
        let signIns = StandInRecorder<SignIn>()
        let connections = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
        let nextID = OSAllocatedUnfairLock<UInt32>(initialState: 1000)
    }

    var port: Int { Int(listener.port) }
    /// Every statement (COM_QUERY and COM_STMT_PREPARE) received, in order.
    var statements: [String] { log.statements.values }
    var signIns: [SignIn] { log.signIns.values }

    private init(settings: Settings, listener: StandInListener, log: Log) {
        self.settings = settings
        self.listener = listener
        self.log = log
    }

    static func start(_ configure: (inout Settings) -> Void = { _ in }) async throws -> StandInScriptedBackend {
        var settings = Settings()
        configure(&settings)
        let identity = try StandInIdentity(pkcs12: AuroraStandInTestIdentity.pkcs12, password: AuroraStandInTestIdentity.password)
        let context = StandInServerTLSContext(tls: StandInFraming.serverTLS(identity: identity.identity))
        let log = Log()
        let frozen = settings
        let listener = try await StandInListener.start(parameters: StandInFraming.serverParameters(context: context), label: "StandInScriptedBackend") { connection in
            log.connections.withLock { $0.append(connection) }
            Task { await serve(connection, settings: frozen, context: context, log: log) }
        }
        return StandInScriptedBackend(settings: settings, listener: listener, log: log)
    }

    /// The backend as the stand-in’s configuration names it.
    var backend: AuroraStandInConfiguration.Backend {
        AuroraStandInConfiguration.Backend(port: port, adminPassword: "admin-pw", iamPassword: "iam-pw")
    }

    func stop() {
        listener.stop()
        for connection in log.connections.withLock({ $0 }) { connection.forceCancel() }
    }

    // MARK: Serving

    private static func serve(_ connection: NWConnection, settings: Settings, context: StandInServerTLSContext, log: Log) async {
        defer { connection.forceCancel() }
        let scramble = StandInScramble.random()
        let id = log.nextID.withLock { value -> UInt32 in
            defer { value += 1 }
            return value
        }
        let capabilities = StandInCapabilities.clientDefault.union([.ssl, .connectWithDatabase, .deprecateEOF, .localFiles, .foundRows, .queryAttributes])
        let greeting = StandInGreeting(serverVersion: settings.serverVersion, connectionID: id, scramble: scramble, capabilities: capabilities,
                                       authPlugin: settings.defaultPlugin)
        context.register(StandInPacket(sequence: 0, payload: greeting.payload).bytes, for: connection.endpoint)
        do {
            try await StandInNetwork.start(connection, queue: DispatchQueue(label: "StandInScriptedBackend.session"), timeout: 10)
            let channel = StandInPacketChannel(connection)
            let answer = try await channel.read(timeout: 10)
            let usesTLS = answer.sequence == 2
            // As MySQL does: after TLS, the client’s capabilities are the ones its SSLRequest named.
            let sslRequest = context.takeSSLRequest(for: connection.endpoint)
            let response = try usesTLS && sslRequest != nil ? StandInHandshakeResponse(payload: answer.payload, sslRequest: sslRequest ?? [])
                : StandInHandshakeResponse(payload: answer.payload)
            var sequence = answer.sequence
            func send(_ payload: [UInt8]) async throws {
                sequence &+= 1
                try await channel.write(StandInPacket(sequence: sequence, payload: payload))
            }
            func receive() async throws -> [UInt8] {
                let packet = try await channel.read(timeout: 10)
                sequence = packet.sequence
                return packet.payload
            }
            guard let account = settings.accounts[response.user] else {
                try await send(StandInServerError.accessDenied(user: response.user, host: "172.17.0.1", usedPassword: true).payload)
                return
            }
            var proof = response.authResponse
            if response.authPlugin != account.plugin {
                try await send(StandInAuthSwitch(plugin: account.plugin, data: scramble).payload)
                proof = try await receive()
            }
            var accepted: Bool
            if account.plugin == StandInAuthPlugin.nativePassword {
                accepted = StandInScramble.matches(proof, StandInScramble.nativePassword(account.password, scramble: scramble))
            } else {
                try await send([0x01, 0x04])
                var clear = try await receive()
                if clear.last == 0 { clear.removeLast() }
                accepted = usesTLS && clear == Array(account.password.utf8)
            }
            guard accepted else {
                try await send(StandInServerError.accessDenied(user: response.user, host: "172.17.0.1", usedPassword: true).payload)
                return
            }
            log.signIns.append(SignIn(user: response.user, database: response.database, usedTLS: usesTLS))
            try await send(StandInOK().payload())
            try await commands(channel, capabilities: response.capabilities, log: log)
        } catch {
            return
        }
    }

    private static func commands(_ channel: StandInPacketChannel, capabilities: StandInCapabilities, log: Log) async throws {
        var readOnly = false
        let deprecatesEOF = capabilities.contains(.deprecateEOF)
        while true {
            let packet = try await channel.read()
            guard let command = packet.payload.first else { continue }
            switch command {
            case StandInCommand.quit:
                return
            case StandInCommand.query:
                var start = 1
                if capabilities.contains(.queryAttributes) { start = (try? StandInFrontSession.queryTextOffset(packet.payload)) ?? 1 }
                let sql = String(decoding: packet.payload[start...], as: UTF8.self)
                log.statements.append(sql)
                let upper = sql.uppercased()
                if upper.hasPrefix("SET SESSION TRANSACTION_READ_ONLY = ON") {
                    readOnly = true
                    try await channel.write(StandInPacket(sequence: 1, payload: StandInOK().payload()))
                } else if readOnly, ["INSERT", "UPDATE", "DELETE", "CREATE TABLE"].contains(where: { upper.hasPrefix($0) }) {
                    try await channel.write(StandInPacket(sequence: 1, payload: StandInServerError(
                        code: 1792, sqlState: "25006", message: "Cannot execute statement in a READ ONLY transaction.").payload))
                } else if upper.hasPrefix("SELECT") || upper.hasPrefix("SHOW") {
                    let rows: [[String]] = upper.contains("INFORMATION_SCHEMA.SCHEMATA") ? [] : [[sql]]
                    try await channel.write(resultSet(columns: ["statement"], rows: rows, deprecatesEOF: deprecatesEOF))
                } else {
                    try await channel.write(StandInPacket(sequence: 1, payload: StandInOK().payload()))
                }
            case StandInCommand.statementPrepare:
                let sql = String(decoding: packet.payload.dropFirst(), as: UTF8.self)
                log.statements.append(sql)
                var writer = StandInWriter()
                writer.byte(0)
                writer.uint32(7)
                writer.uint16(1)
                writer.uint16(0)
                writer.byte(0)
                writer.uint16(0)
                var packets = [StandInPacket(sequence: 1, payload: writer.bytes), StandInPacket(sequence: 2, payload: columnDefinition(sql))]
                if !deprecatesEOF { packets.append(StandInPacket(sequence: 3, payload: [0xFE, 0, 0, 2, 0])) }
                try await channel.write(packets)
            case StandInCommand.resetConnection:
                readOnly = false
                try await channel.write(StandInPacket(sequence: 1, payload: StandInOK().payload()))
            case StandInCommand.statementClose:
                continue
            default:
                try await channel.write(StandInPacket(sequence: 1, payload: StandInOK().payload()))
            }
        }
    }

    /// A text result set with string columns.
    static func resultSet(columns: [String], rows: [[String]], deprecatesEOF: Bool) -> [StandInPacket] {
        var packets: [StandInPacket] = []
        var sequence: UInt8 = 1
        func add(_ payload: [UInt8]) {
            packets.append(StandInPacket(sequence: sequence, payload: payload))
            sequence &+= 1
        }
        var count = StandInWriter()
        count.lengthEncodedInteger(UInt64(columns.count))
        add(count.bytes)
        for column in columns { add(columnDefinition(column)) }
        if !deprecatesEOF { add([0xFE, 0, 0, 2, 0]) }
        for row in rows {
            var writer = StandInWriter()
            for value in row { writer.lengthEncodedString(value) }
            add(writer.bytes)
        }
        add(deprecatesEOF ? StandInOK().payload(header: 0xFE) : [0xFE, 0, 0, 2, 0])
        return packets
    }

    static func columnDefinition(_ name: String) -> [UInt8] {
        var writer = StandInWriter()
        writer.lengthEncodedString("def")
        writer.lengthEncodedString("")
        writer.lengthEncodedString("")
        writer.lengthEncodedString("")
        writer.lengthEncodedString(String(name.prefix(250)))
        writer.lengthEncodedString("")
        writer.lengthEncodedInteger(0x0C)
        writer.uint16(255)
        writer.uint32(1024)
        writer.byte(253)
        writer.uint16(0)
        writer.byte(0)
        writer.uint16(0)
        return writer.bytes
    }
}
