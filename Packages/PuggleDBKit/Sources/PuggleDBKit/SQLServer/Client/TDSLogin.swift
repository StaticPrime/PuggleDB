import Foundation

/// LOGIN7, the sign-in message, and what the server answers to it.
enum TDSLogin {
    /// TDS 7.4 as LOGIN7 writes it (SQL Server 2012 through 2025).
    static let tds74: UInt32 = 0x7400_0004
    /// TDS 8.0, for strict encryption.
    static let tds80: UInt32 = 0x0800_0000

    /// Feature extension IDs PuggleDB sends.
    enum Feature: UInt8 {
        case fedAuth = 0x02
        case azureSQLSupport = 0x08
        case utf8Support = 0x0A
        case jsonSupport = 0x0D
        case vectorSupport = 0x0E
        case terminator = 0xFF
    }

    /// Everything a LOGIN7 message carries.
    struct Request: Sendable {
        var tdsVersion: UInt32 = TDSLogin.tds74
        var packetSize: Int = 8_000
        var clientProgramVersion: UInt32 = 0x0100_0000
        var processID: UInt32 = UInt32(truncatingIfNeeded: getpid())
        var hostName = ""
        var userName = ""
        var password = ""
        var applicationName = "PuggleDB"
        /// The server as the person wrote it (the host, and `\instance` when there is one).
        var serverName = ""
        /// The client library’s name, which `sys.dm_exec_connections` shows.
        var interfaceName = "PuggleDB"
        var language = ""
        /// The database to open; empty for the login’s default.
        var database = ""
        /// Asks to be routed to a readable secondary (ApplicationIntent=ReadOnly).
        var readOnlyIntent = false
        /// Signs in with SSPI tokens (Windows or Kerberos) instead of a user name and password.
        var integratedSecurity = false
        var sspi: [UInt8] = []
        /// A new password to set while signing in.
        var newPassword: String?
        /// The feature extensions, in order: each ID and its data.
        var features: [(id: UInt8, data: [UInt8])] = []
    }

    /// The features PuggleDB asks for: UTF-8 `varchar`, the json and vector types (which the values decode), and with a
    /// read-only intent Azure’s read-only routing support.
    static func standardFeatures(readOnlyIntent: Bool) -> [(id: UInt8, data: [UInt8])] {
        var features: [(id: UInt8, data: [UInt8])] = [
            (Feature.utf8Support.rawValue, [0x01]),
            (Feature.jsonSupport.rawValue, [0x01]),
            (Feature.vectorSupport.rawValue, [0x02]),
        ]
        if readOnlyIntent { features.append((Feature.azureSQLSupport.rawValue, [0x01])) }
        return features
    }

    /// The LOGIN7 payload (without packet headers).
    static func message(_ request: Request) -> [UInt8] {
        let fixedLength = 0x5E
        var data = TDSWriter(capacity: 256)
        var fields: [(offset: Int, length: Int)] = []
        func text(_ value: String, obfuscated: Bool = false) {
            let units = Array(value.utf16.prefix(128))
            fields.append((fixedLength + data.count, units.count))
            var bytes: [UInt8] = []
            for unit in units { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
            data.raw(obfuscated ? obfuscate(bytes) : bytes)
        }
        text(request.hostName)
        text(request.integratedSecurity ? "" : request.userName)
        text(request.integratedSecurity ? "" : request.password, obfuscated: true)
        text(request.applicationName)
        text(request.serverName)
        let extensionOffset = fixedLength + data.count
        data.uint32(0)
        text(request.interfaceName)
        text(request.language)
        text(request.database)
        let sspiOffset = fixedLength + data.count
        data.raw(request.sspi)
        let attachOffset = fixedLength + data.count
        let changeOffset = fixedLength + data.count
        let newPassword = Array((request.newPassword ?? "").utf16.prefix(128))
        var newPasswordBytes: [UInt8] = []
        for unit in newPassword { newPasswordBytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        data.raw(obfuscate(newPasswordBytes))
        let featureOffset = fixedLength + data.count
        for feature in request.features {
            data.uint8(feature.id)
            data.uint32(UInt32(feature.data.count))
            data.raw(feature.data)
        }
        data.uint8(Feature.terminator.rawValue)
        data.setUInt32(UInt32(featureOffset), at: extensionOffset - fixedLength)

        var writer = TDSWriter(capacity: fixedLength + data.count)
        writer.uint32(UInt32(fixedLength + data.count))
        writer.uint32(request.tdsVersion)
        writer.uint32(UInt32(request.packetSize))
        writer.uint32(request.clientProgramVersion)
        writer.uint32(request.processID)
        writer.uint32(0)
        // fUseDB, fDatabase (fail when the database can't be opened), fSetLang.
        writer.uint8(0xE0)
        // fLanguage (fail when the language can't be set), fODBC (ODBC's session defaults), fIntSecurity.
        writer.uint8(0x03 | (request.integratedSecurity ? 0x80 : 0))
        writer.uint8(request.readOnlyIntent ? 0x20 : 0x00)
        // fExtension, and fChangePassword.
        writer.uint8(0x10 | (request.newPassword != nil ? 0x01 : 0))
        writer.uint32(0)
        writer.uint32(0)
        for field in fields.prefix(5) {
            writer.uint16(UInt16(field.offset))
            writer.uint16(UInt16(field.length))
        }
        writer.uint16(UInt16(extensionOffset))
        writer.uint16(4)
        for field in fields.suffix(3) {
            writer.uint16(UInt16(field.offset))
            writer.uint16(UInt16(field.length))
        }
        writer.raw([0, 0, 0, 0, 0, 0])
        writer.uint16(UInt16(sspiOffset))
        writer.uint16(UInt16(min(request.sspi.count, 0xFFFF)))
        writer.uint16(UInt16(attachOffset))
        writer.uint16(0)
        writer.uint16(UInt16(changeOffset))
        writer.uint16(UInt16(newPassword.count))
        writer.uint32(request.sspi.count >= 0xFFFF ? UInt32(request.sspi.count) : 0)
        writer.raw(data.bytes)
        return writer.bytes
    }

    /// TDS’s password scrambling (not encryption): each byte’s halves swapped, then XORed with 0xA5.
    static func obfuscate(_ bytes: [UInt8]) -> [UInt8] {
        bytes.map { (($0 << 4) | ($0 >> 4)) ^ 0xA5 }
    }

    /// The Mac’s host name for `HOST_NAME()`, without `.local`.
    static var hostName: String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "Mac" }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        var name = String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if name.hasSuffix(".local") { name.removeLast(6) }
        return name.isEmpty ? "Mac" : String(name.prefix(128))
    }

    // MARK: The response

    /// What a login response said.
    struct Response: Sendable {
        var loginAck: TDSLoginAck?
        var database: String?
        var language: String?
        var packetSize: Int?
        var collation: SQLServerCollation?
        var mirroringPartner: String?
        var routing: (host: String, port: Int, database: String?)?
        /// FEATUREEXTACK: each acknowledged feature’s data.
        var features: [UInt8: [UInt8]] = [:]
        var errors: [TDSServerMessage] = []
        var messages: [TDSServerMessage] = []
        /// SSPI tokens the server sent for another leg (Windows sign-in).
        var sspi: [UInt8]?
        var fedAuthInfo: [UInt8]?

        /// The server took the UTF-8 feature, so `varchar` values in `_UTF8` collations arrive as UTF-8.
        var supportsUTF8: Bool { features[Feature.utf8Support.rawValue].map { $0.first.map { $0 & 1 == 1 } ?? true } ?? false }
        var supportsJSON: Bool { features[Feature.jsonSupport.rawValue] != nil }
        var supportsVector: Bool { features[Feature.vectorSupport.rawValue] != nil }

        mutating func add(_ token: TDSToken) {
            switch token {
            case .loginAck(let ack): loginAck = ack
            case .environment(let change):
                switch change {
                case .database(let name): database = name
                case .language(let name): language = name
                case .packetSize(let size): packetSize = size
                case .collation(let value): collation = value
                case .mirroringPartner(let partner): mirroringPartner = partner
                case .routing(let host, let port, let database): routing = (host, port, database)
                default: break
                }
            case .featureAck(let acks): features.merge(acks) { _, new in new }
            case .message(let message):
                if message.isError && message.level > 10 { errors.append(message) } else { messages.append(message) }
            case .sspi(let token): sspi = token
            case .fedAuthInfo(let info): fedAuthInfo = info
            default: break
            }
        }
    }
}

/// Sentences for a server’s refusal to sign in, by error number and sign-in, with the state’s detail when the server
/// gives one (it usually hides it as state 1).
enum TDSLoginErrors {
    /// The error for a login response without LOGINACK: a `DatabaseError` with a sentence, or for a SQL login whose
    /// password has expired or must change, `SQLServerPasswordChangeRequired`. `unboundTLS` says an NTLM sign-in went
    /// over TLS without channel bindings, which a server requiring Extended Protection refuses.
    static func describe(_ errors: [TDSServerMessage], method: TDSSignInMethod, database: String, place: String, unboundTLS: Bool) -> any Error {
        // A database that can't be opened comes before the generic 18456; it's the useful one.
        let error = errors.first(where: { $0.number == 4060 }) ?? errors.first(where: { $0.number != 18456 && $0.number != 0 }) ?? errors.first
        guard let error else {
            return DatabaseError.connection(message: "\(place) refused the sign-in without saying why.")
        }
        let who = method.account.isEmpty ? "the login" : method.account
        let databaseName = database.isEmpty ? "the login’s default database" : "“\(database)”"
        let protection = unboundTLS && { if case .ntlm = method { true } else { false } }()
            ? " If the server’s Extended Protection is set to Required, it refuses NTLM from PuggleDB, which can’t bind the sign-in to this TLS connection: ask an administrator to set it to Allowed or Off, or sign in with Kerberos."
            : ""
        switch error.number {
        case 18456:
            var sentence: String
            switch method {
            case .sqlLogin:
                sentence = "\(place) refused to sign in \(who): the user name or password is wrong, or the login isn’t allowed in. Check them, and that the server allows SQL Server logins."
            case .ntlm:
                sentence = "\(place) refused the Windows sign-in for \(who): the password is wrong, the account has no login on the server, or the server takes no NTLM sign-ins from this Mac." + protection
            case .kerberos:
                sentence = "\(place) refused the Kerberos sign-in for \(who): the account has no login on the server, or the server’s service principal name belongs to another account."
            case .entra(let entra):
                sentence = entra.flow == .accessToken
                    ? "\(place) refused the Microsoft Entra ID access token: it may have expired or be for another resource, or its account has no user in the database. Paste a new token."
                    : "\(place) refused the Microsoft Entra ID sign-in for \(who): the account has no user in the database (CREATE USER … FROM EXTERNAL PROVIDER), or no access to it."
            }
            if let detail = stateDetail(error.state, database: databaseName) { sentence += " " + detail }
            return DatabaseError.configuration(message: sentence)
        case 4060:
            return DatabaseError.configuration(message: "\(who) can’t open \(databaseName) on \(place): the database doesn’t exist, is offline, or the login has no access to it. Check the database name.")
        case 4062, 4063, 4064:
            return DatabaseError.configuration(message: "\(place) couldn’t open the login’s default database for \(who). Choose a database in the connection’s settings.")
        case 18452:
            return DatabaseError.configuration(message: "\(place) refused the Windows sign-in: the domain isn’t trusted, the password is wrong, or NTLM is turned off." + protection)
        case 18461:
            return DatabaseError.connection(message: "\(place) is in single-user mode, and someone else has its one connection.")
        case 18470:
            return DatabaseError.configuration(message: "The login \(who) is disabled on \(place).")
        case 18486:
            return DatabaseError.configuration(message: "The login \(who) is locked out on \(place) after too many failed sign-ins. An administrator must unlock it.")
        case 18487, 18488:
            if case .sqlLogin(let user, _) = method { return SQLServerPasswordChangeRequired(user: user, server: place, hasExpired: error.number == 18487) }
            return DatabaseError.configuration(message: "The password for \(who) has expired or must be changed. Change it, then connect again.")
        case 18462:
            return DatabaseError.configuration(message: "\(place) didn’t change the password for \(who): it was changed too recently to change again yet.")
        case 18463:
            return DatabaseError.configuration(message: "\(place) didn’t change the password for \(who): the new password can’t be used, perhaps because it was used before.")
        case 18464:
            return DatabaseError.configuration(message: "\(place) didn’t change the password for \(who): the new password is too short for the server’s password policy.")
        case 18465:
            return DatabaseError.configuration(message: "\(place) didn’t change the password for \(who): the new password is too long for the server’s password policy.")
        case 18466:
            return DatabaseError.configuration(message: "\(place) didn’t change the password for \(who): the new password isn’t complex enough for the server’s password policy. Mix upper and lower case letters, digits and symbols.")
        case 18467:
            return DatabaseError.configuration(message: "\(place) didn’t change the password for \(who): the server’s password filter refused the new password.")
        case 18468:
            return DatabaseError.configuration(message: "\(place) couldn’t change the password for \(who): \(error.text)")
        case 18471:
            return DatabaseError.configuration(message: "\(who) isn’t allowed to change its own password on \(place). Ask an administrator to change it.")
        case 18401:
            return DatabaseError.connection(message: "\(place) is starting or upgrading and only takes administrators right now. Try again in a minute.")
        case 40532:
            return DatabaseError.configuration(message: "Azure couldn’t tell which server \(place) is: connect with the server’s own name (….database.windows.net), or add @server to the user name.")
        case 40615:
            return DatabaseError.configuration(message: "Azure’s firewall refused this Mac’s address. Add it to the server’s firewall rules. \(error.text)")
        case 42108:
            return DatabaseError.configuration(message: "\(place) can’t take connections while its SQL pool is paused. Resume the pool, then connect again.")
        case 40613, 40197, 40501, 10928, 10929, 49918, 49919, 49920, 4221, 42109:
            return DatabaseError.connection(message: "\(place) is busy, failing over or resuming (error \(error.number)). Try again in a minute. \(error.text)")
        default:
            return DatabaseError.connection(message: "\(place) refused the sign-in: \(error.text) (error \(error.number))")
        }
    }

    /// What 18456’s state says, when the server sends it (servers usually send state 1, which hides the reason).
    private static func stateDetail(_ state: Int, database: String) -> String? {
        switch state {
        case 2, 5: "There’s no such login on the server."
        case 6: "It’s a Windows login, which signs in with Windows or Kerberos instead of a password."
        case 7: "The login is disabled."
        case 8: "The password is wrong."
        case 11, 12: "The login has no permission to connect to the server."
        case 18: "The password must be changed."
        case 38, 46: "\(database) doesn’t exist or can’t be opened."
        case 58: "The server takes only Windows sign-ins."
        case 102...111, 132, 133: "Microsoft Entra ID’s token wasn’t accepted."
        case 122, 123, 124: "The user name or password is empty."
        case 126: "\(database) doesn’t exist."
        default: nil
        }
    }
}
