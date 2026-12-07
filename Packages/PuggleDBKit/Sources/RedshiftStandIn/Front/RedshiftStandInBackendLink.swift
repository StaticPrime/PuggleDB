import CommonCrypto
import CryptoKit
import Foundation
import Network
import os

/// A signed-in connection to the PostgreSQL server behind the fronts: one per client session, as that user's own role,
/// and the stand-in's own (as the server's superuser) for setting up and looking things up.
final class RedshiftStandInBackendLink: Sendable {
    let stream: RedshiftStandInStream
    /// The server's process ID and cancel key for this connection.
    let processID: Int32
    let secretKey: [UInt8]
    /// What the server said in ParameterStatus while signing in, by name.
    let parameters: [String: String]
    /// The transaction status of the first ReadyForQuery.
    let readyStatus: UInt8
    let host: String
    let port: Int

    private init(stream: RedshiftStandInStream, processID: Int32, secretKey: [UInt8], parameters: [String: String], readyStatus: UInt8, host: String,
                 port: Int) {
        self.stream = stream
        self.processID = processID
        self.secretKey = secretKey
        self.parameters = parameters
        self.readyStatus = readyStatus
        self.host = host
        self.port = port
    }

    /// Connects and signs in as `user` (trust, a password in clear or MD5, or SCRAM-SHA-256, whatever the server asks)
    /// to `database`, sending `parameters` in the startup message. Throws `RedshiftStandInBackendRefusal` with the
    /// server's own error when it refuses (a database that doesn't exist, a wrong password, too many connections), and
    /// other errors when it can't be reached.
    static func open(host: String, port: Int, user: String, password: String, database: String, parameters: [(String, String)] = [],
                     timeout: Double = 10) async throws -> RedshiftStandInBackendLink {
        let connection = try await RedshiftStandInNetwork.connect(host: host, port: port, timeout: timeout, label: "RedshiftStandIn.backend")
        let stream = RedshiftStandInStream(connection)
        do {
            try await stream.send(RedshiftStandInWire.startup([("user", user), ("database", database)] + parameters))
            var scram: RedshiftStandInSCRAM?
            var processID: Int32 = 0
            var secretKey: [UInt8] = []
            var serverParameters: [String: String] = [:]
            while true {
                let message = try await stream.readMessage(timeout: timeout)
                switch message.kind {
                case "R":
                    var reader = RedshiftStandInWireReader(message.body)
                    let code = try reader.int32()
                    switch code {
                    case 0:
                        break
                    case 3:
                        try await stream.send(RedshiftStandInWire.password(password))
                    case 5:
                        let salt = try reader.take(4)
                        let inner = RedshiftStandInDigest.md5Hex(Array((password + user).utf8))
                        try await stream.send(RedshiftStandInWire.password("md5" + RedshiftStandInDigest.md5Hex(Array(inner.utf8) + salt)))
                    case 10:
                        var mechanisms: [String] = []
                        while !reader.isAtEnd {
                            let name = try reader.string()
                            if name.isEmpty { break }
                            mechanisms.append(name)
                        }
                        guard mechanisms.contains("SCRAM-SHA-256") else {
                            throw RedshiftStandInSetupError("The PostgreSQL server asks for a sign-in the stand-in can’t do (\(mechanisms.joined(separator: ", "))).")
                        }
                        let exchange = RedshiftStandInSCRAM(password: password)
                        scram = exchange
                        try await stream.send(RedshiftStandInWire.saslInitialResponse(mechanism: "SCRAM-SHA-256", data: exchange.clientFirst))
                    case 11:
                        guard let exchange = scram else { throw RedshiftStandInWireError("SCRAM continued before it started") }
                        try await stream.send(RedshiftStandInWireMessage("p", try exchange.clientFinal(serverFirst: reader.rest())))
                    case 12:
                        guard let exchange = scram, exchange.verify(serverFinal: reader.rest()) else {
                            throw RedshiftStandInSetupError("The PostgreSQL server’s SCRAM signature doesn’t prove the password.")
                        }
                    default:
                        throw RedshiftStandInSetupError("The PostgreSQL server asks for a sign-in the stand-in can’t do (code \(code)).")
                    }
                case "S":
                    var reader = RedshiftStandInWireReader(message.body)
                    serverParameters[try reader.string()] = try reader.string()
                case "K":
                    var reader = RedshiftStandInWireReader(message.body)
                    processID = try reader.int32()
                    secretKey = reader.rest()
                case "Z":
                    return RedshiftStandInBackendLink(stream: stream, processID: processID, secretKey: secretKey, parameters: serverParameters,
                                                     readyStatus: message.body.first ?? UInt8(ascii: "I"), host: host, port: port)
                case "E":
                    throw RedshiftStandInBackendRefusal(notice: try RedshiftStandInWireNotice(body: message.body))
                case "N", "v":
                    break
                default:
                    throw RedshiftStandInWireError("the PostgreSQL server sent “\(message.kind)” while signing in")
                }
            }
        } catch {
            stream.close()
            throw error
        }
    }

    /// Sends `sql` as one simple Query and returns every reply up to and without ReadyForQuery, as the server sent them.
    /// COPY data the server asks for is refused.
    func exchange(_ sql: String, timeout: Double = 60) async throws -> [RedshiftStandInWireMessage] {
        try await stream.send(RedshiftStandInWire.query(sql))
        var replies: [RedshiftStandInWireMessage] = []
        while true {
            let message = try await stream.readMessage(timeout: timeout)
            switch message.kind {
            case "Z":
                return replies
            case "G":
                var writer = RedshiftStandInWireWriter()
                writer.string(RedshiftStandInRelay.copyRefusal)
                try await stream.send(writer.message("f"))
            default:
                replies.append(message)
            }
        }
    }

    /// Runs `sql` with the simple query protocol (several statements are fine) and returns each statement's rows as
    /// text. Throws `RedshiftStandInBackendRefusal` with the server's error once the server is ready again.
    @discardableResult
    func run(_ sql: String, timeout: Double = 60) async throws -> [RedshiftStandInRows] {
        try await stream.send(RedshiftStandInWire.query(sql))
        var results: [RedshiftStandInRows] = []
        var current = RedshiftStandInRows()
        var failure: RedshiftStandInWireNotice?
        while true {
            let message = try await stream.readMessage(timeout: timeout)
            switch message.kind {
            case "T":
                current.columns = try RedshiftStandInWire.rowDescription(body: message.body).map(\.name)
            case "D":
                current.rows.append(try RedshiftStandInWire.dataRow(body: message.body).map { $0.map { String(decoding: $0, as: UTF8.self) } })
            case "C":
                current.tag = RedshiftStandInWire.string(body: message.body)
                results.append(current)
                current = RedshiftStandInRows()
            case "I":
                current = RedshiftStandInRows()
            case "E":
                failure = try RedshiftStandInWireNotice(body: message.body)
            case "Z":
                if let failure { throw RedshiftStandInBackendRefusal(notice: failure) }
                return results
            case "G":
                // COPY FROM STDIN, which the stand-in's own SQL never runs: refuse the data so the server goes on.
                var writer = RedshiftStandInWireWriter()
                writer.string("The stand-in sends no COPY data.")
                try await stream.send(writer.message("f"))
            default:
                break
            }
        }
    }

    /// The first column of the first row of `sql`'s last result, or nil.
    func value(_ sql: String) async throws -> String? {
        try await run(sql).last?.rows.first?.first ?? nil
    }

    /// Asks the server to cancel what this connection runs, on a connection of its own.
    func cancel() async {
        await Self.cancel(host: host, port: port, processID: processID, key: secretKey)
    }

    static func cancel(host: String, port: Int, processID: Int32, key: [UInt8]) async {
        guard let connection = try? await RedshiftStandInNetwork.connect(host: host, port: port, timeout: 5, label: "RedshiftStandIn.cancel") else { return }
        let stream = RedshiftStandInStream(connection)
        try? await stream.send(RedshiftStandInWire.cancelRequest(processID: processID, key: key))
        // The server closes the connection once it has the request.
        _ = try? await stream.readMessage(timeout: 2)
        stream.close()
    }

    /// Says goodbye and closes the connection.
    func close() async {
        try? await stream.send(RedshiftStandInWire.terminate)
        stream.close()
    }
}

/// One statement's result, as text.
struct RedshiftStandInRows: Sendable, Hashable {
    var columns: [String] = []
    var rows: [[String?]] = []
    var tag = ""
}

/// The PostgreSQL server refused something, in its own words.
struct RedshiftStandInBackendRefusal: Error, CustomStringConvertible, Sendable {
    var notice: RedshiftStandInWireNotice

    var description: String { "\(notice.severity) \(notice.sqlState): \(notice.message)" }
}

/// The client's side of SCRAM-SHA-256 (RFC 7677) without channel binding, as PostgreSQL does it: the user name goes in
/// the startup message, not in SCRAM's messages.
final class RedshiftStandInSCRAM: Sendable {
    private let password: String
    private let clientNonce: String
    private let state = RedshiftStandInLocked<(authMessage: String, serverKey: [UInt8])?>(nil)

    init(password: String) {
        self.password = password
        clientNonce = Data(RedshiftStandInDigest.randomBytes(18)).base64EncodedString()
    }

    private var clientFirstBare: String { "n=,r=\(clientNonce)" }

    var clientFirst: [UInt8] { Array(("n,," + clientFirstBare).utf8) }

    func clientFinal(serverFirst bytes: [UInt8]) throws -> [UInt8] {
        let serverFirst = String(decoding: bytes, as: UTF8.self)
        var attributes: [Character: String] = [:]
        for part in serverFirst.split(separator: ",") where part.count >= 2 {
            attributes[part.first ?? " "] = String(part.dropFirst(2))
        }
        guard let nonce = attributes["r"], nonce.hasPrefix(clientNonce), let saltText = attributes["s"],
              let salt = Data(base64Encoded: saltText), let iterations = attributes["i"].flatMap(Int.init), iterations > 0 else {
            throw RedshiftStandInSetupError("The PostgreSQL server’s SCRAM message makes no sense.")
        }
        let salted = Self.pbkdf2(password: Array(password.utf8), salt: Array(salt), iterations: iterations)
        let clientKey = RedshiftStandInDigest.hmacSHA256(key: salted, Array("Client Key".utf8))
        let storedKey = RedshiftStandInDigest.sha256(clientKey)
        let withoutProof = "c=biws,r=\(nonce)"
        let authMessage = clientFirstBare + "," + serverFirst + "," + withoutProof
        let signature = RedshiftStandInDigest.hmacSHA256(key: storedKey, Array(authMessage.utf8))
        let proof = zip(clientKey, signature).map { $0 ^ $1 }
        state.value = (authMessage, RedshiftStandInDigest.hmacSHA256(key: salted, Array("Server Key".utf8)))
        return Array((withoutProof + ",p=" + Data(proof).base64EncodedString()).utf8)
    }

    func verify(serverFinal bytes: [UInt8]) -> Bool {
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.hasPrefix("v="), let signature = Data(base64Encoded: String(text.dropFirst(2))), let (authMessage, serverKey) = state.value else {
            return false
        }
        return Array(signature) == RedshiftStandInDigest.hmacSHA256(key: serverKey, Array(authMessage.utf8))
    }

    static func pbkdf2(password: [UInt8], salt: [UInt8], iterations: Int) -> [UInt8] {
        var derived = [UInt8](repeating: 0, count: 32)
        let status = password.withUnsafeBufferPointer { passwordBuffer in
            passwordBuffer.withMemoryRebound(to: CChar.self) { passwordChars in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordChars.baseAddress, password.count, salt, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(clamping: iterations), &derived, derived.count)
            }
        }
        return status == kCCSuccess ? derived : []
    }
}

/// A value behind a lock, for classes that must be Sendable.
final class RedshiftStandInLocked<Value: Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<Value>

    init(_ value: Value) {
        lock = OSAllocatedUnfairLock(initialState: value)
    }

    var value: Value {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }

    /// Reads or changes the value under the lock, returning what `body` returns.
    func withLock<Result: Sendable>(_ body: @Sendable (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock(body)
    }
}
