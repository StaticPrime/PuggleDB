import Foundation
import Testing
@testable import PuggleDBKit

/// What MariaDB’s greeting, handshake and column definitions carry beyond MySQL’s.
@Suite("MariaDB wire")
struct MariaDBWireTests {
    static let version = "5.5.5-10.11.20-MariaDB"
    static let shared: MySQLCapabilities = [.protocol41, .secureConnection, .pluginAuth, .pluginAuthLengthEncodedData, .transactions, .connectAttributes,
                                            .deprecateEOF, .sessionTrack]

    /// The greeting’s bytes with its version text replaced by another of the same length, and CLIENT_MYSQL set or not.
    static func greeting(version: String = version, clientMySQL: Bool = false) throws -> MySQLGreeting {
        let greeting = MySQLGreeting(serverVersion: Self.version, connectionID: 9, scramble: Array(1...20),
                                     capabilities: shared.union([.mariaDBExtendedMetadata, .mariaDBProgress]), authPlugin: "mysql_native_password")
        var packet = greeting.packet
        packet.replaceSubrange(1..<(1 + version.utf8.count), with: Array(version.utf8))
        if clientMySQL { packet[1 + version.utf8.count + 1 + 4 + 8 + 1] |= 1 }
        return try MySQLGreeting(packet)
    }

    @Test("A MariaDB greeting’s own capabilities are read from its filler only when it clears CLIENT_MYSQL and says MariaDB: catches filler bytes taken for capabilities")
    func greetingCapabilities() throws {
        let mariaDB = try Self.greeting()
        #expect(mariaDB.capabilities.contains(.mariaDBExtendedMetadata) && mariaDB.capabilities.contains(.mariaDBProgress))
        #expect(mariaDB.scramble == Array(1...20) && mariaDB.authPlugin == "mysql_native_password")
        #expect(!(try Self.greeting(clientMySQL: true)).capabilities.contains(.mariaDBExtendedMetadata))
        #expect(!(try Self.greeting(version: "5.5.5-10.11.20-OtherDB")).capabilities.contains(.mariaDBExtendedMetadata))
    }

    @Test("The SSLRequest and handshake response carry MariaDB’s own capabilities in the filler’s last four bytes, and zeros without them: catches a flag MariaDB would misread")
    func handshakeCapabilities() throws {
        let asked = Self.shared.union(.mariaDBExtendedMetadata)
        let ssl = MySQLHandshakeResponse.sslRequest(capabilities: asked, collation: 45)
        #expect(ssl.count == 32 && Array(ssl[9..<28]) == [UInt8](repeating: 0, count: 19) && Array(ssl[28..<32]) == [8, 0, 0, 0])
        let response = MySQLHandshakeResponse.packet(capabilities: asked, collation: 45, user: "jane", authResponse: [1, 2], database: nil,
                                                     plugin: "mysql_native_password", attributes: [])
        let parsed = try MySQLHandshakeResponse.parse(response)
        #expect(parsed.capabilities == asked && parsed.user == "jane" && parsed.plugin == "mysql_native_password")
        let plain = MySQLHandshakeResponse.packet(capabilities: Self.shared, collation: 45, user: "jane", authResponse: [1, 2], database: nil,
                                                  plugin: "mysql_native_password", attributes: [])
        #expect(Array(plain[9..<32]) == [UInt8](repeating: 0, count: 23))
        #expect(!MySQLHandshakeResponse.wanted(localFiles: false).contains(.mariaDBProgress))
    }

    @Test("Column definitions with MariaDB’s extended metadata read the type’s name and format, and those without read as before: catches every column after the first misread")
    func extendedMetadata() throws {
        var uuid = MySQLColumnDefinition(schema: "pugshop", table: "t", orgTable: "t", name: "id", orgName: "id", characterSetID: 45, columnLength: 144,
                                         type: .string)
        uuid.mariaDBTypeName = "uuid"
        #expect(try MySQLColumnDefinition(packet: uuid.mariaDBPacket, extendedMetadata: true) == uuid)
        var document = MySQLColumnDefinition(name: "doc", characterSetID: 45, columnLength: 4_294_967_295, type: .blob)
        document.mariaDBFormat = "json"
        let read = try MySQLColumnDefinition(packet: document.mariaDBPacket, extendedMetadata: true)
        #expect(read.mariaDBFormat == "json" && read.mariaDBTypeName == nil && read.type == .blob && read.name == "doc")
        let plain = MySQLColumnDefinition(name: "n", characterSetID: 63, columnLength: 11, type: .long)
        let bare = try MySQLColumnDefinition(packet: plain.mariaDBPacket, extendedMetadata: true)
        #expect(bare == plain && bare.mariaDBTypeName == nil && bare.mariaDBFormat == nil)
        #expect(try MySQLColumnDefinition(packet: plain.packet) == plain)
        let unknownKind = try MySQLColumnDefinition.mariaDBExtendedMetadata([0, 5] + Array("inet6".utf8) + [7, 1, 0x41])
        #expect(unknownKind.typeName == "inet6" && unknownKind.format == nil)
    }
}
