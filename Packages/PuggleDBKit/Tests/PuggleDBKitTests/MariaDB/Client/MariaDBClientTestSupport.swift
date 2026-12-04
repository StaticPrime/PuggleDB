import Foundation
import Network
@testable import PuggleDBKit

/// A stream that plays a MariaDB server’s side of a sign-in: it sends its replies in turn, each numbered after the
/// client’s last packet, and keeps every payload the client sent.
final class MariaDBScriptedStream: MySQLByteStream, @unchecked Sendable {
    let greeting: MySQLGreeting
    let capabilities: MySQLCapabilities
    let tlsVersion: String?
    let tlsCipher: String? = nil
    let nextSequenceID: UInt8
    let remote: NWEndpoint? = nil

    private let lock = NSLock()
    private var replies: [[UInt8]]
    private var sequence: UInt8 = 0
    private var sentPayloads: [[UInt8]] = []

    /// The capabilities a MariaDB 10.11 server and PuggleDB share without TLS (no session tracking, so an OK’s info is the
    /// rest of its packet).
    static let capabilities: MySQLCapabilities = [.protocol41, .secureConnection, .pluginAuth, .pluginAuthLengthEncodedData, .transactions,
                                                  .connectAttributes]

    init(plugin: String = "mysql_native_password", scramble: [UInt8] = Array(1...20), isSecure: Bool = false,
         capabilities: MySQLCapabilities = MariaDBScriptedStream.capabilities, replies: [[UInt8]]) {
        greeting = MySQLGreeting(serverVersion: "5.5.5-10.11.20-MariaDB", connectionID: 7, scramble: scramble, capabilities: capabilities,
                                 authPlugin: plugin)
        self.capabilities = capabilities
        tlsVersion = isSecure ? "TLS 1.3" : nil
        nextSequenceID = isSecure ? 2 : 1
        self.replies = replies
    }

    var sent: [[UInt8]] { lock.withLock { sentPayloads } }

    func send(_ bytes: [UInt8]) async throws {
        lock.withLock {
            var offset = 0
            while offset + 4 <= bytes.count {
                let length = Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16
                sequence = bytes[offset + 3] &+ 1
                sentPayloads.append(Array(bytes[(offset + 4)..<min(bytes.count, offset + 4 + length)]))
                offset += 4 + length
            }
        }
    }

    func receive() async throws -> [UInt8] {
        try lock.withLock {
            guard !replies.isEmpty else { throw MySQLProtocolError("the scripted server has nothing more to say") }
            let (bytes, next) = MySQLPackets.frame(replies.removeFirst(), sequenceID: sequence)
            sequence = next
            return bytes
        }
    }

    func close() {}

    /// An OK packet with `info` (the rest of the packet without session tracking).
    static func ok(info: String = "") -> [UInt8] {
        [0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00] + Array(info.utf8)
    }

    /// An auth switch to `plugin` with its data as it is.
    static func authSwitch(_ plugin: String, data: [UInt8]) -> [UInt8] {
        [0xFE] + Array(plugin.utf8) + [0] + data
    }

    /// Signs in on this stream as a MariaDB connection would.
    func signIn(user: String = "jane", password: String, isIAMToken: Bool = false, mariaDB: Bool = true, provesCertificate: Bool = false) async throws
        -> MySQLAuthenticator.Outcome {
        try await MySQLAuthenticator.signIn(MySQLDirectPackets(stream: self), credentials: MySQLCredentials(user: user, password: password, isIAMToken: isIAMToken),
                                            database: nil, attributes: [], mayFetchPublicKey: false, mariaDB: mariaDB, provesCertificate: provesCertificate)
    }
}

/// Bytes from hex.
func mariaDBBytes(_ hex: String) -> [UInt8] {
    var bytes: [UInt8] = []
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        bytes.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}
