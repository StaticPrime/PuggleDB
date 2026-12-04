import CryptoKit
import Foundation
import Security

// MARK: The greeting

/// The server’s first packet (protocol 10’s handshake): its version, the connection’s ID, the scramble its sign-in
/// answers mix in, what it can do, and the authentication plug-in it starts with.
struct MySQLGreeting: Hashable, Sendable {
    var protocolVersion: UInt8
    /// The version text: "8.0.42", "8.4.7", "5.5.5-11.4.2-MariaDB".
    var serverVersion: String
    /// The connection’s thread ID.
    var connectionID: UInt32
    /// The nonce sign-ins mix in: 20 bytes from MySQL.
    var scramble: [UInt8]
    var capabilities: MySQLCapabilities
    /// The server’s default collation, by ID.
    var characterSet: UInt8
    var status: MySQLServerStatus
    /// The plug-in the server’s default accounts use: "caching_sha2_password", "mysql_native_password".
    var authPlugin: String

    /// Reads the greeting. A server that refuses the connection outright (too many connections, a host it doesn’t
    /// allow) sends an error instead, which this throws as `MySQLGreetingRefusal`.
    init(_ payload: [UInt8]) throws {
        guard let first = payload.first else { throw MySQLProtocolError("the server’s greeting is empty") }
        if first == 0xFF {
            throw MySQLGreetingRefusal(error: try MySQLErrorPacket(payload))
        }
        guard first == 10 else {
            throw MySQLProtocolError(first == 9 ? "the server speaks the protocol of MySQL 3.21, which is too old"
                : "the greeting’s protocol version is \(first), not 10")
        }
        var reader = MySQLReader(payload, offset: 1)
        protocolVersion = first
        serverVersion = reader.readNullTerminatedString()
        connectionID = try reader.readUInt32()
        var scramble = try reader.readBytes(8)
        try reader.skip(1)
        var capabilities = UInt64(try reader.readUInt16())
        characterSet = 0
        status = []
        authPlugin = ""
        if !reader.isAtEnd {
            characterSet = try reader.readUInt8()
            status = MySQLServerStatus(rawValue: try reader.readUInt16())
            capabilities |= UInt64(try reader.readUInt16()) << 16
            let authDataLength = Int(try reader.readUInt8())
            try reader.skip(6)
            let extended = try reader.readUInt32()
            // MariaDB keeps its own capabilities in the last four bytes of the filler, and says so by clearing CLIENT_MYSQL.
            if capabilities & MySQLCapabilities.longPassword.rawValue == 0, serverVersion.localizedCaseInsensitiveContains("mariadb") {
                capabilities |= UInt64(extended) << 32
            }
            if capabilities & MySQLCapabilities.secureConnection.rawValue != 0 {
                let length = max(13, authDataLength - 8)
                let part = try reader.readBytes(min(length, reader.remaining))
                scramble += part
            }
            if capabilities & MySQLCapabilities.pluginAuth.rawValue != 0 {
                authPlugin = reader.readNullTerminatedString()
            }
        }
        if scramble.last == 0 { scramble.removeLast() }
        self.scramble = scramble
        self.capabilities = MySQLCapabilities(rawValue: capabilities)
    }

    init(protocolVersion: UInt8 = 10, serverVersion: String, connectionID: UInt32, scramble: [UInt8], capabilities: MySQLCapabilities,
         characterSet: UInt8 = 255, status: MySQLServerStatus = .autocommit, authPlugin: String) {
        self.protocolVersion = protocolVersion
        self.serverVersion = serverVersion
        self.connectionID = connectionID
        self.scramble = scramble
        self.capabilities = capabilities
        self.characterSet = characterSet
        self.status = status
        self.authPlugin = authPlugin
    }

    /// The greeting’s packet, as a server sends it (the scripted server in tests writes these).
    var packet: [UInt8] {
        var writer = MySQLWriter()
        writer.write(protocolVersion)
        writer.writeNullTerminated(serverVersion)
        writer.writeUInt32(connectionID)
        writer.write(Array(scramble.prefix(8)))
        writer.write(0)
        writer.writeUInt16(UInt16(truncatingIfNeeded: capabilities.rawValue))
        writer.write(characterSet)
        writer.writeUInt16(status.rawValue)
        writer.writeUInt16(UInt16(truncatingIfNeeded: capabilities.rawValue >> 16))
        writer.write(UInt8(scramble.count + 1))
        writer.write([UInt8](repeating: 0, count: 6))
        writer.writeUInt32(isMariaDB && !capabilities.contains(.longPassword) ? UInt32(truncatingIfNeeded: capabilities.rawValue >> 32) : 0)
        writer.write(Array(scramble.dropFirst(8)))
        writer.write(0)
        writer.writeNullTerminated(authPlugin)
        return writer.bytes
    }

    /// MariaDB, which says so in its version.
    var isMariaDB: Bool { serverVersion.localizedCaseInsensitiveContains("mariadb") }

    /// The collation the handshake asks for: utf8mb4_0900_ai_ci (255) from MySQL 8.0, which every version since
    /// knows, and otherwise utf8mb4_general_ci (45), which older servers and MariaDB know.
    var handshakeCollation: UInt8 {
        guard !isMariaDB, let version = MySQLVersion(serverVersion), version.major >= 8 else { return UInt8(MySQLCharacterSet.utf8mb4GeneralID) }
        return UInt8(MySQLCharacterSet.utf8mb4DefaultID)
    }
}

/// A server refused the connection before the handshake (its greeting was an error).
struct MySQLGreetingRefusal: Error, Sendable {
    var error: MySQLErrorPacket
}

// MARK: The client’s answer

/// The packets the client sends in the handshake: the SSLRequest that starts TLS, and the handshake response that
/// signs in.
enum MySQLHandshakeResponse {
    /// The capabilities PuggleDB asks for, before they’re narrowed to what the server has: protocol 41, the secure
    /// scramble, plug-ins with long answers, connection attributes, the database in the handshake, OK packets instead
    /// of EOF, several results from CALL (prepared too), session tracking, status flags, matched rows from UPDATE and,
    /// when the profile allows it, local files.
    static func wanted(localFiles: Bool) -> MySQLCapabilities {
        var capabilities: MySQLCapabilities = [
            .longPassword, .foundRows, .longFlag, .connectWithDB, .protocol41, .transactions, .secureConnection, .multiResults, .psMultiResults,
            .pluginAuth, .connectAttributes, .pluginAuthLengthEncodedData, .sessionTrack, .deprecateEOF,
        ]
        if localFiles { capabilities.insert(.localFiles) }
        return capabilities
    }

    /// The SSLRequest: the first 32 bytes of a handshake response, with `CLIENT_SSL`; TLS starts right after it.
    static func sslRequest(capabilities: MySQLCapabilities, collation: UInt8) -> [UInt8] {
        var writer = MySQLWriter(capacity: 32)
        writer.writeUInt32(UInt32(truncatingIfNeeded: capabilities.union(.ssl).rawValue))
        writer.writeUInt32(MySQLPackets.clientMaxPacketSize)
        writer.write(collation)
        writeFiller(capabilities, to: &writer)
        return writer.bytes
    }

    /// The 23 bytes after the collation: zeros, but for MariaDB’s own capabilities (past the first 32 bits) in the last four
    /// when a MariaDB connection asks for any.
    private static func writeFiller(_ capabilities: MySQLCapabilities, to writer: inout MySQLWriter) {
        let extended = UInt32(truncatingIfNeeded: capabilities.rawValue >> 32)
        guard extended != 0 else { return writer.write([UInt8](repeating: 0, count: 23)) }
        writer.write([UInt8](repeating: 0, count: 19))
        writer.writeUInt32(extended)
    }

    /// The handshake response (HandshakeResponse41): the capabilities, the account, the plug-in’s answer, the database,
    /// the plug-in’s name and the connection attributes.
    static func packet(capabilities: MySQLCapabilities, collation: UInt8, user: String, authResponse: [UInt8], database: String?, plugin: String,
                       attributes: [(String, String)]) -> [UInt8] {
        var writer = MySQLWriter(capacity: 256)
        writer.writeUInt32(UInt32(truncatingIfNeeded: capabilities.rawValue))
        writer.writeUInt32(MySQLPackets.clientMaxPacketSize)
        writer.write(collation)
        writeFiller(capabilities, to: &writer)
        writer.writeNullTerminated(user)
        if capabilities.contains(.pluginAuthLengthEncodedData) {
            writer.writeLengthEncodedBytes(authResponse)
        } else if capabilities.contains(.secureConnection) {
            writer.write(UInt8(min(authResponse.count, 255)))
            writer.write(Array(authResponse.prefix(255)))
        } else {
            writer.write(authResponse)
            writer.write(0)
        }
        if capabilities.contains(.connectWithDB), let database {
            writer.writeNullTerminated(database)
        }
        if capabilities.contains(.pluginAuth) {
            writer.writeNullTerminated(plugin)
        }
        if capabilities.contains(.connectAttributes) {
            var block = MySQLWriter()
            for (key, value) in attributes {
                block.writeLengthEncodedString(key)
                block.writeLengthEncodedString(value)
            }
            writer.writeLengthEncodedBytes(block.bytes)
        }
        return writer.bytes
    }

    /// What a handshake response holds, read back (the scripted server in tests reads these).
    struct Parsed: Hashable, Sendable {
        var capabilities: MySQLCapabilities
        var collation: UInt8
        var user: String
        var authResponse: [UInt8]
        var database: String?
        var plugin: String
        var attributes: [String: String]
        /// Only the first 32 bytes: an SSLRequest.
        var isSSLRequest: Bool
    }

    /// Reads a handshake response or an SSLRequest.
    static func parse(_ payload: [UInt8]) throws(MySQLProtocolError) -> Parsed {
        var reader = MySQLReader(payload)
        var capabilities = MySQLCapabilities(rawValue: UInt64(try reader.readUInt32()))
        _ = try reader.readUInt32()
        let collation = try reader.readUInt8()
        try reader.skip(19)
        // A MariaDB client’s own capabilities, in the filler’s last four bytes (zeros from everyone else).
        capabilities.formUnion(MySQLCapabilities(rawValue: UInt64(try reader.readUInt32()) << 32))
        if reader.isAtEnd {
            return Parsed(capabilities: capabilities, collation: collation, user: "", authResponse: [], database: nil, plugin: "", attributes: [:],
                          isSSLRequest: true)
        }
        let user = reader.readNullTerminatedString()
        let authResponse: [UInt8]
        if capabilities.contains(.pluginAuthLengthEncodedData) {
            authResponse = try reader.readLengthEncodedBytes() ?? []
        } else if capabilities.contains(.secureConnection) {
            authResponse = try reader.readBytes(Int(try reader.readUInt8()))
        } else {
            authResponse = reader.readNullTerminatedBytes()
        }
        var database: String?
        if capabilities.contains(.connectWithDB), !reader.isAtEnd {
            database = reader.readNullTerminatedString()
        }
        var plugin = ""
        if capabilities.contains(.pluginAuth), !reader.isAtEnd {
            plugin = reader.readNullTerminatedString()
        }
        var attributes: [String: String] = [:]
        if capabilities.contains(.connectAttributes), !reader.isAtEnd {
            var block = MySQLReader(try reader.readLengthEncodedBytes() ?? [])
            while !block.isAtEnd {
                let key = try block.readLengthEncodedString()
                attributes[key] = try block.readLengthEncodedString()
            }
        }
        return Parsed(capabilities: capabilities, collation: collation, user: user, authResponse: authResponse, database: database, plugin: plugin,
                      attributes: attributes, isSSLRequest: false)
    }
}

// MARK: Authentication plug-ins

/// The sign-in plug-ins PuggleDB answers, and what each sends.
enum MySQLAuthPlugin: String, Hashable, Sendable {
    /// SHA-1 of the password mixed with the scramble.
    case nativePassword = "mysql_native_password"
    /// SHA-256 mixed with the scramble; the server answers from its cache (fast auth) or asks for the password itself
    /// (full auth): in clear over TLS, or encrypted with its RSA key.
    case cachingSHA2Password = "caching_sha2_password"
    /// The password in clear over TLS, or encrypted with the server’s RSA key.
    case sha256Password = "sha256_password"
    /// The password in clear, which PuggleDB sends only over TLS: how IAM tokens are sent.
    case clearPassword = "mysql_clear_password"

    /// caching_sha2_password’s and sha256_password’s byte asking for the server’s RSA public key.
    static let requestPublicKey: UInt8 = 0x02
    /// sha256_password asks for the key with 1.
    static let sha256RequestPublicKey: UInt8 = 0x01
    /// caching_sha2_password’s answers in an AuthMoreData packet: the password matched the server’s cache; or the
    /// server needs the password itself.
    static let fastAuthSuccess: UInt8 = 0x03
    static let performFullAuthentication: UInt8 = 0x04

    /// mysql_native_password’s answer: SHA1(password) XOR SHA1(scramble + SHA1(SHA1(password))); nothing for an empty
    /// password.
    static func nativeScramble(password: String, scramble: [UInt8]) -> [UInt8] {
        guard !password.isEmpty else { return [] }
        let stage1 = Array(Insecure.SHA1.hash(data: Array(password.utf8)))
        let stage2 = Array(Insecure.SHA1.hash(data: stage1))
        var hasher = Insecure.SHA1()
        hasher.update(data: Array(scramble.prefix(20)))
        hasher.update(data: stage2)
        let mix = Array(hasher.finalize())
        return zip(stage1, mix).map { $0 ^ $1 }
    }

    /// caching_sha2_password’s answer: SHA256(password) XOR SHA256(SHA256(SHA256(password)) + scramble); nothing for
    /// an empty password.
    static func cachingSHA2Scramble(password: String, scramble: [UInt8]) -> [UInt8] {
        guard !password.isEmpty else { return [] }
        let stage1 = Array(SHA256.hash(data: Array(password.utf8)))
        let stage2 = Array(SHA256.hash(data: stage1))
        var hasher = SHA256()
        hasher.update(data: stage2)
        hasher.update(data: Array(scramble.prefix(20)))
        let mix = Array(hasher.finalize())
        return zip(stage1, mix).map { $0 ^ $1 }
    }

    /// The password with its closing NUL, as clear-text answers send it.
    static func clearText(_ password: String) -> [UInt8] {
        Array(password.utf8) + [0]
    }

    /// The password with its closing NUL, XORed with the scramble (repeated) and encrypted with the server’s RSA public
    /// key (PEM) using OAEP with SHA-1, as caching_sha2_password and sha256_password take it without TLS.
    static func rsaEncrypted(password: String, scramble: [UInt8], publicKeyPEM: [UInt8]) throws -> [UInt8] {
        let key = try rsaPublicKey(pem: publicKeyPEM)
        let nonce = Array(scramble.prefix(20))
        var plain = clearText(password)
        if !nonce.isEmpty {
            for index in plain.indices { plain[index] ^= nonce[index % nonce.count] }
        }
        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, Data(plain) as CFData, &error) else {
            let reason = (error?.takeRetainedValue()).map { CFErrorCopyDescription($0) as String } ?? "the key refused it"
            throw MySQLAuthError("PuggleDB couldn’t encrypt the password with the server’s RSA key (\(reason)).")
        }
        return [UInt8](encrypted as Data)
    }

    /// The RSA public key in a PEM block (`BEGIN PUBLIC KEY`, which wraps the key in X.509’s SubjectPublicKeyInfo, or
    /// `BEGIN RSA PUBLIC KEY`, PKCS #1), as the Security framework takes it.
    static func rsaPublicKey(pem: [UInt8]) throws -> SecKey {
        let text = String(decoding: pem, as: UTF8.self)
        let base64 = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: base64), !der.isEmpty else {
            throw MySQLAuthError("The server sent an RSA public key PuggleDB couldn’t read.")
        }
        var pkcs1 = [UInt8](der)
        if text.contains("BEGIN PUBLIC KEY") {
            do {
                let info = try DERReader.single(pkcs1)
                let parts = try info.children()
                guard parts.count == 2, parts[1].tag == DERElement.bitString, let unused = parts[1].contents.first, unused == 0 else {
                    throw MySQLAuthError("The server sent an RSA public key PuggleDB couldn’t read.")
                }
                pkcs1 = Array(parts[1].contents.dropFirst())
            } catch let error as MySQLAuthError {
                throw error
            } catch {
                throw MySQLAuthError("The server sent an RSA public key PuggleDB couldn’t read.")
            }
        }
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, &error) else {
            _ = error?.takeRetainedValue()
            throw MySQLAuthError("The server sent an RSA public key PuggleDB couldn’t use.")
        }
        return key
    }
}

/// A sign-in the client itself refused or couldn’t answer, with a sentence.
struct MySQLAuthError: Error, Hashable, Sendable {
    var message: String

    init(_ message: String) {
        self.message = message
    }
}
