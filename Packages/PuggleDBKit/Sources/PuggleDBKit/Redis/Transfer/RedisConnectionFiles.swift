import Foundation

// MARK: Import

/// Reads Redis connections from the files Redis apps export, into PuggleDB connections and their secrets, without
/// connecting:
/// - a JSON array of databases with nested settings: `name`, `host`, `port`, `db`, `username`, `password`,
///   `connectionType` (`STANDALONE`, `CLUSTER`, `SENTINEL`), `forceStandalone`, `tls`, `tlsServername`,
///   `verifyServerCert`, `caCert {name, certificate}`, `clientCert {name, certificate, key}`, `sentinelMaster {name,
///   username, password}`, `ssh`, `sshOptions {host, port, username, password, privateKey, passphrase}`, `compressor`,
///   `keyNameFormat`, `tags [{key, value}]`, `environment`, `timeout`;
/// - the same, encoded in base64, with `connectionName`, `auth`, `cluster`, `separator`, `connectionReadOnly`,
///   `sslOptions {ca, cert, key, servername, rejectUnauthorized}` and `sentinelOptions {masterName, nodePassword,
///   sentinelPassword}` among its fields;
/// - a JSON array of flat key lists: `name`, `host`, `port`, `auth`, `username`, `ssl`, `ssl_ca_cert_path`,
///   `ssl_local_cert_path`, `ssl_private_key_path`, `ssh_host`, `ssh_port`, `ssh_user`, `ssh_password`,
///   `ssh_private_key_path`, `ssh_agent_path`, `namespace_separator`, `timeout_connect`, `timeout_execute`.
///
/// For each target field the first of its source fields that holds something wins. Certificates and keys are taken
/// only from the file’s own text: a field that names a file instead is left out (PuggleDB never opens files an import
/// names), and the item is partly imported. A client certificate and its private key become the PKCS #12 secret
/// connections keep them as. PuggleDB’s own export (`RedisConnectionExport`) reads back exactly.
public enum RedisConnectionImport {
    /// A file larger than this is refused before it’s read.
    public static let maxFileSize = 10 * 1024 * 1024

    /// Reads a file’s connections. Throws when it’s too large, can’t be read, or holds neither JSON nor base64 JSON.
    public static func read(contentsOf url: URL, folderID: UUID? = nil) throws -> RedisConnectionImportResult {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size > maxFileSize {
            throw TransferError("“\(url.lastPathComponent)” is larger than 10 MB, more than a file of connections holds. Choose the file the other app exported.")
        }
        return try read(try Data(contentsOf: url), folderID: folderID, fileName: url.lastPathComponent)
    }

    /// Reads connections from a file’s bytes, each new connection with an ID of its own, in `folderID`.
    public static func read(_ data: Data, folderID: UUID? = nil, fileName: String = "The file") throws -> RedisConnectionImportResult {
        let (items, format) = try RedisConnectionImportReading.items(data, fileName: fileName)
        return RedisConnectionImportResult(format: format, items: items.enumerated().map { index, value in
            RedisConnectionImportMapping.item(value, index: index, folderID: folderID)
        })
    }
}

/// How a file of connections was written.
public enum RedisConnectionImportFormat: String, Hashable, Sendable {
    /// A JSON array of connections with nested settings.
    case json
    /// The same JSON, encoded in base64.
    case base64JSON
    /// A JSON array of connections as flat lists of keys (`auth`, `ssl`, `ssh_host`…).
    case flatJSON
}

/// What an import found: each connection in the file, in order.
public struct RedisConnectionImportResult: Hashable, Sendable {
    /// How the file was written.
    public var format: RedisConnectionImportFormat
    /// Every connection in the file, in its order, each with how it came through.
    public var items: [RedisConnectionImportItem]

    /// A result of these items, from a file written this way.
    public init(format: RedisConnectionImportFormat, items: [RedisConnectionImportItem]) {
        self.format = format
        self.items = items
    }

    /// The connections to save, with their secrets: every item but those that failed.
    public var connections: [(connection: SavedConnection, secrets: ConnectionSecrets)] {
        items.compactMap { item in item.connection.map { ($0, item.secrets) } }
    }

    /// How many came through whole.
    public var importedCount: Int { items.filter { $0.outcome == .imported }.count }
    /// How many came through without some of what the file held.
    public var partlyImportedCount: Int { items.filter { if case .partlyImported = $0.outcome { true } else { false } }.count }
    /// How many couldn’t be imported.
    public var failedCount: Int { items.filter { if case .failed = $0.outcome { true } else { false } }.count }
}

/// One connection from a file, and how it came through.
public struct RedisConnectionImportItem: Hashable, Sendable, Identifiable {
    /// How a connection came through.
    public enum Outcome: Hashable, Sendable {
        /// Imported with everything the file held for it.
        case imported
        /// Imported without some of what the file held: each a sentence saying what, and what to do.
        case partlyImported([String])
        /// Not imported, and why.
        case failed(String)
    }

    /// Its place in the file, from 0.
    public var index: Int
    /// Its name in the file, or its address when it has none.
    public var name: String
    /// “cache.example.com:6379”, or “” when the file gives no host.
    public var address: String
    /// The connection to save; nil when it failed.
    public var connection: SavedConnection?
    /// Its secrets, for the keychain.
    public var secrets: ConnectionSecrets
    /// How it came through.
    public var outcome: Outcome

    /// Its place in the file, which tells items apart.
    public var id: Int { index }

    /// An item as an import finds it.
    public init(index: Int, name: String, address: String, connection: SavedConnection?, secrets: ConnectionSecrets, outcome: Outcome) {
        self.index = index
        self.name = name
        self.address = address
        self.connection = connection
        self.secrets = secrets
        self.outcome = outcome
    }
}

/// Finds a file’s list of connections and how it was written.
enum RedisConnectionImportReading {
    /// Keys only flat key lists have.
    private static let flatKeys: Set<String> = ["auth", "ssl", "ssh_host", "ssh_user", "ssl_ca_cert_path", "ssl_local_cert_path", "ssl_private_key_path",
                                                "timeout_connect", "timeout_execute", "namespace_separator", "ssh_agent_path"]

    static func items(_ data: Data, fileName: String) throws -> (items: [PGJSONValue], format: RedisConnectionImportFormat) {
        var bytes = Array(data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        let first = bytes.first { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }
        let unreadable = TransferError("\(fileName) isn’t a file of Redis connections: it holds neither a JSON list of connections nor one encoded in base64.")
        let json: PGJSONValue
        var format = RedisConnectionImportFormat.json
        if first == UInt8(ascii: "[") || first == UInt8(ascii: "{") {
            do {
                json = try PGJSONParser.parse(bytes)
            } catch {
                throw TransferError("\(fileName) couldn’t be read as JSON: \(error.message) (line \(error.line), column \(error.column)).")
            }
        } else {
            let text = String(decoding: bytes, as: UTF8.self).filter { !$0.isWhitespace }
            guard let decoded = Data(base64Encoded: text), let parsed = try? PGJSONParser.parse(Array(decoded)) else { throw unreadable }
            json = parsed
            format = .base64JSON
        }
        let items: [PGJSONValue]
        switch json {
        case .array(let list):
            items = list
        case .object:
            items = (json.member("connections") ?? json.member("databases"))?.items ?? [json]
        default:
            throw unreadable
        }
        if format == .json, items.contains(where: { item in
            guard case .object(let members) = item else { return false }
            return members.contains { flatKeys.contains($0.key) }
        }) {
            format = .flatJSON
        }
        return (items, format)
    }
}

/// One connection’s fields made into PuggleDB’s settings and secrets.
enum RedisConnectionImportMapping {
    /// A connection’s fields, looked up by path (“sshOptions.host”).
    struct Fields {
        let value: PGJSONValue

        func raw(_ path: String) -> PGJSONValue? {
            var current: PGJSONValue? = value
            for part in path.split(separator: ".") { current = current?.member(String(part)) }
            return current
        }

        /// The first of the paths that holds something: not null, and not an empty string.
        func first(_ paths: [String]) -> PGJSONValue? {
            for path in paths {
                if let found = raw(path), found != .null, found != .string("") { return found }
            }
            return nil
        }

        func string(_ paths: String...) -> String? {
            switch first(paths) {
            case .string(let text)?: text
            case .number(let digits)?: digits
            case .bool(let flag)?: flag ? "true" : "false"
            default: nil
            }
        }

        func bool(_ paths: String...) -> Bool? {
            switch first(paths) {
            case .bool(let flag)?: flag
            case .number(let digits)?: digits != "0"
            case .string(let text)?: ["true", "yes", "1"].contains(text.lowercased()) ? true : ["false", "no", "0"].contains(text.lowercased()) ? false : nil
            default: nil
            }
        }

        func isNull(_ path: String) -> Bool { raw(path) == .null }
    }

    static func item(_ value: PGJSONValue, index: Int, folderID: UUID?) -> RedisConnectionImportItem {
        let fields = Fields(value: value)
        let given = fields.string("name", "connectionName")
        func failed(_ reason: String, address: String = "") -> RedisConnectionImportItem {
            RedisConnectionImportItem(index: index, name: given ?? address, address: address, connection: nil, secrets: ConnectionSecrets(), outcome: .failed(reason))
        }
        guard case .object = value else { return failed("It isn’t a JSON object.") }
        guard let host = fields.string("host")?.trimmingCharacters(in: .whitespaces), !host.isEmpty else { return failed("It has no host.") }
        let groupName = fields.string("sentinelMaster.name", "sentinelOptions.masterName", "sentinelOptions.name")
        var deployment = Self.deployment(fields, groupName: groupName)
        var port = deployment == .sentinel ? RedisHost.defaultSentinelPort : RedisHost.defaultPort
        if let text = fields.string("port") {
            guard let number = Int(text), (0...65535).contains(number) else { return failed("Its port, \(TransferText.quoted(text)), isn’t a number from 0 to 65535.", address: host) }
            port = number
        }
        let address = RedisHost(host: host, port: port).displayString
        var database = 0
        if let text = fields.string("db") {
            guard let number = Int(text), number >= 0 else { return failed("Its database, \(TransferText.quoted(text)), isn’t a number from 0 up.", address: address) }
            database = number
        }
        if let given, given.count > 500 { return failed("Its name is longer than 500 characters.", address: address) }
        var notes: [String] = []
        var secrets = ConnectionSecrets()
        var profile: RedisProfile
        if let saved = puggleDBProfile(fields) {
            profile = saved
            readSecrets(fields, deployment: profile.deployment, into: &secrets)
            readExtraSecrets(fields, into: &secrets)
            if profile.tls.usesClientCertificate, secrets.clientCertificate == nil {
                notes.append("Its client certificate wasn’t in the file, which was exported without secrets. Choose it in the connection’s TLS settings.")
            }
            if profile.ssh?.authMethod == .privateKey, secrets.sshPrivateKey == nil {
                notes.append("Its SSH private key wasn’t in the file, which was exported without secrets. Choose it in the connection’s SSH settings.")
            }
        } else {
            if fields.bool("forceStandalone") == true, deployment != .sentinel { deployment = .standalone }
            profile = RedisProfile(name: given ?? "", deployment: deployment, hosts: [RedisHost(host: host, port: port)], database: database)
            if deployment == .sentinel {
                profile.sentinel = RedisSentinelSettings(group: groupName ?? "", username: fields.string("username") ?? "")
                profile.username = fields.string("sentinelMaster.username") ?? ""
                if groupName == nil { notes.append("Its Sentinel group’s name isn’t in the file. Choose the group in the connection’s settings.") }
            } else {
                profile.username = fields.string("username") ?? ""
            }
            readSecrets(fields, deployment: deployment, into: &secrets)
            readTLS(fields, profile: &profile, secrets: &secrets, notes: &notes)
            readSSH(fields, profile: &profile, secrets: &secrets, notes: &notes)
            if profile.ssh == nil {
                secrets.sshPassword = nil
                secrets.sshPrivateKey = nil
                secrets.sshPrivateKeyPassphrase = nil
            }
            readOptions(fields, profile: &profile, notes: &notes)
        }
        profile.id = ConnectionProfile.ID(UUID())
        profile.lastConnectedAt = nil
        var connection = SavedConnection(redis: profile, folderID: folderID)
        connection.tags = tags(fields)
        return RedisConnectionImportItem(index: index, name: given ?? address, address: address, connection: connection, secrets: secrets,
                                         outcome: notes.isEmpty ? .imported : .partlyImported(notes))
    }

    /// An explicit connection type, else `type`, else `cluster`, else a Sentinel group’s name; else whatever the server
    /// turns out to be.
    private static func deployment(_ fields: Fields, groupName: String?) -> RedisDeployment {
        for kind in [fields.string("connectionType"), fields.string("type")].compactMap({ $0?.lowercased() }) {
            switch kind {
            case "cluster": return .cluster
            case "sentinel": return .sentinel
            case "standalone": return .automatic
            default: continue
            }
        }
        if fields.bool("cluster") == true { return .cluster }
        if groupName != nil { return .sentinel }
        return .automatic
    }

    /// The passwords: for a Sentinel connection the top-level ones are the sentinels’, and the group’s are the
    /// primary’s.
    private static func readSecrets(_ fields: Fields, deployment: RedisDeployment, into secrets: inout ConnectionSecrets) {
        let password = fields.string("password", "auth")
        if deployment == .sentinel {
            secrets.sentinelPassword = fields.string("sentinelOptions.sentinelPassword") ?? password
            secrets.password = fields.string("sentinelMaster.password", "sentinelOptions.nodePassword")
        } else {
            secrets.password = password
        }
        secrets.sshPassword = fields.string("sshOptions.password", "ssh_password", "sshPassword")
        if let key = fields.string("sshOptions.privateKey", "sshOptions.privatekey", "ssh_private_key_path", "sshKeyFile"), isPrivateKey(key) {
            secrets.sshPrivateKey = Data(key.utf8)
            secrets.sshPrivateKeyPassphrase = fields.string("sshOptions.passphrase", "sshKeyPassphrase") ?? secrets.sshPassword
        }
    }

    /// The secrets only PuggleDB’s own export carries: a client certificate, the proxy’s password, a key that isn’t text.
    private static func readExtraSecrets(_ fields: Fields, into secrets: inout ConnectionSecrets) {
        if let encoded = fields.string("puggledb.secrets.clientCertificate"), let data = Data(base64Encoded: encoded) {
            secrets.clientCertificate = data
            secrets.clientCertificatePassword = fields.string("puggledb.secrets.clientCertificatePassword")
        }
        secrets.proxyPassword = fields.string("puggledb.secrets.proxyPassword")
        if secrets.sshPrivateKey == nil, let encoded = fields.string("puggledb.secrets.sshPrivateKey"), let data = Data(base64Encoded: encoded) {
            secrets.sshPrivateKey = data
            secrets.sshPrivateKeyPassphrase = fields.string("sshOptions.passphrase") ?? secrets.sshPrivateKeyPassphrase
        }
    }

    /// The settings PuggleDB’s own export keeps whole.
    private static func puggleDBProfile(_ fields: Fields) -> RedisProfile? {
        guard let saved = fields.raw("puggledb.profile"), case .object = saved else { return nil }
        return try? JSONDecoder().decode(RedisProfile.self, from: Data(PGJSONWriter.bytes(saved, pretty: false)))
    }

    private static func readTLS(_ fields: Fields, profile: inout RedisProfile, secrets: inout ConnectionSecrets, notes: inout [String]) {
        var tls = TLSSettings(isEnabled: false)
        var usesTLS = fields.bool("tls", "ssl") ?? false
        if let ca = fields.string("caCert.certificate", "caCert", "sslOptions.ca", "ssl_ca_cert_path") {
            usesTLS = true
            if !RedisConnectionImportCertificates.isPEM(ca) {
                notes.append("Its CA certificate is a file’s name, \(TransferText.quoted(ca)), rather than the certificate, and PuggleDB doesn’t open files an import names. "
                             + "Choose the certificate in the connection’s TLS settings.")
            } else if RedisConnectionImportCertificates.isCertificate(ca) {
                tls.caCertificate = CACertificate(fileName: fields.string("caCert.name") ?? "Imported CA certificate", pem: ca)
            } else {
                notes.append("Its CA certificate isn’t a PEM certificate PuggleDB can read, so it was left out.")
            }
        }
        let certificate = fields.string("clientCert.certificate", "certificate", "sslOptions.cert", "ssl_local_cert_path")
        let key = fields.string("clientCert.key", "keyFile", "sslOptions.key", "ssl_private_key_path")
        if certificate != nil || key != nil {
            usesTLS = true
            if let path = [certificate, key].compactMap({ $0 }).first(where: { !RedisConnectionImportCertificates.isPEM($0) }) {
                notes.append("Its client certificate is a file’s name, \(TransferText.quoted(path)), rather than the certificate, and PuggleDB doesn’t open files an "
                             + "import names. Choose the certificate in the connection’s TLS settings.")
            } else if let certificate, let key {
                let password = RedisConnectionImportCertificates.randomPassword()
                do {
                    secrets.clientCertificate = try RedisConnectionImportCertificates.pkcs12(certificate: certificate, key: key, password: password)
                    secrets.clientCertificatePassword = password
                    tls.usesClientCertificate = true
                } catch {
                    notes.append("Its client certificate was left out: " + error.message + ".")
                }
            } else if certificate != nil {
                notes.append("Its client certificate came without its private key (the file was exported without secrets), so it was left out.")
            } else {
                notes.append("Its client key came without its certificate, so it was left out.")
            }
        }
        if usesTLS {
            let verifies = fields.isNull("verifyServerCert") ? false : fields.bool("verifyServerCert", "sslOptions.rejectUnauthorized") ?? true
            tls.allowsInvalidCertificates = !verifies
            tls.allowsInvalidHostnames = !verifies
        }
        tls.isEnabled = usesTLS
        profile.tls = tls
        profile.tlsServerName = fields.string("tlsServername", "sslOptions.servername")
    }

    private static func readSSH(_ fields: Fields, profile: inout RedisProfile, secrets: inout ConnectionSecrets, notes: inout [String]) {
        let host = fields.string("sshOptions.host", "ssh_host", "sshHost")
        let agent = fields.string("ssh_agent_path")
        guard fields.bool("ssh") != false, host != nil || agent != nil else { return }
        if let agent {
            notes.append("It signs in to its SSH server with an agent, \(TransferText.quoted(agent)), and PuggleDB signs in with a password or a private key. "
                         + "Set one in the connection’s SSH settings.")
        }
        guard let host else { return }
        guard let username = fields.string("sshOptions.username", "ssh_user", "sshUser") else {
            notes.append("Its SSH tunnel was left out: the file gives no SSH user name.")
            return
        }
        var port = SSHSettings.defaultPort
        if let text = fields.string("sshOptions.port", "ssh_port", "sshPort") {
            guard let number = Int(text), (1...65535).contains(number) else {
                notes.append("Its SSH tunnel was left out: its port, \(TransferText.quoted(text)), isn’t a number from 1 to 65535.")
                return
            }
            port = number
        }
        var ssh = SSHSettings(host: host, port: port, username: username)
        if let key = fields.string("sshOptions.privateKey", "sshOptions.privatekey", "ssh_private_key_path", "sshKeyFile") {
            ssh.authMethod = .privateKey
            if isPrivateKey(key) {
                ssh.privateKeyFileName = "Imported key"
            } else {
                notes.append("Its SSH private key is a file’s name, \(TransferText.quoted(key)), rather than the key, and PuggleDB doesn’t open files an import names. "
                             + "Choose the key in the connection’s SSH settings.")
            }
        }
        profile.ssh = ssh
        profile.transport = .ssh
    }

    private static func readOptions(_ fields: Fields, profile: inout RedisProfile, notes: inout [String]) {
        if let name = fields.string("compressor") {
            let compressions: [String: RedisCompression] = ["none": .none, "gzip": .gzip, "zstd": .zstd, "lz4": .lz4, "snappy": .snappy, "brotli": .brotli,
                                                            "phpgzcompress": .phpGZCompress]
            if let compression = compressions[name.lowercased()] {
                profile.compression = compression
            } else {
                notes.append("Its compression, \(TransferText.quoted(name)), is one PuggleDB doesn’t know, so values are shown as they are.")
            }
        }
        if fields.string("keyNameFormat")?.lowercased() == "hex" { profile.keyNameFormat = .hex }
        switch fields.string("environment")?.lowercased() {
        case "production"?: profile.environment = .production
        case "development"?: profile.environment = .development
        default: break
        }
        if let milliseconds = fields.string("timeout", "timeout_connect").flatMap({ Int($0) }), milliseconds > 0 {
            profile.connectTimeoutSeconds = (milliseconds + 999) / 1000
        }
        if let milliseconds = fields.string("timeout_execute").flatMap({ Int($0) }), milliseconds > 0 {
            profile.commandTimeoutSeconds = (milliseconds + 999) / 1000
        }
        if let separator = fields.string("namespace_separator", "separator") { profile.keyDelimiters = [separator] }
        if fields.bool("connectionReadOnly") == true { profile.isReadOnly = true }
    }

    /// The `tags` list’s key and value pairs, each key once.
    private static func tags(_ fields: Fields) -> [ConnectionTag] {
        var tags: [ConnectionTag] = []
        for item in fields.raw("tags")?.items ?? [] {
            guard let key = item.member("key")?.text, let value = item.member("value")?.text else { continue }
            let tag = ConnectionTag(key: key, value: value)
            guard !tag.key.isEmpty, !tag.value.isEmpty, !tags.contains(where: { $0.key == tag.key }) else { continue }
            tags.append(tag)
        }
        return tags
    }

    private static func isPrivateKey(_ text: String) -> Bool {
        RedisConnectionImportCertificates.isPEM(text) && text.contains("PRIVATE KEY-----")
    }
}

// MARK: Export

/// Writes PuggleDB’s Redis connections as a JSON array other Redis apps import (the nested form `RedisConnectionImport`
/// reads first), with everything else PuggleDB keeps under `puggledb`, so PuggleDB reads the file back exactly. Secrets
/// are left out unless they’re given.
public enum RedisConnectionExport {
    /// The connections as JSON; connections of other kinds are passed over. With `secrets` (by connection), passwords,
    /// SSH keys and client certificates are written too, in plain text: the app warns before it asks for them.
    public static func json(_ connections: [SavedConnection], secrets: [ConnectionProfile.ID: ConnectionSecrets]? = nil) throws -> Data {
        var items: [[String: Any]] = []
        for connection in connections {
            guard let profile = connection.redis else { continue }
            items.append(try item(profile, tags: connection.tags, secrets: secrets?[profile.id]))
        }
        return try JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private static func item(_ profile: RedisProfile, tags: [ConnectionTag], secrets: ConnectionSecrets?) throws -> [String: Any] {
        let host = profile.hosts.first ?? RedisHost(host: "localhost")
        var item: [String: Any] = [
            "name": profile.name.isEmpty ? profile.suggestedName : profile.name,
            "host": host.host,
            "port": host.port,
            "db": profile.database,
            "tls": profile.usesTLS,
            "verifyServerCert": !profile.tls.allowsInvalidCertificates,
            "forceStandalone": profile.deployment == .standalone,
            "keyNameFormat": profile.keyNameFormat == .hex ? "HEX" : "Unicode",
            "environment": profile.environment.rawValue,
            "compressor": compressorName(profile.compression),
        ]
        switch profile.deployment {
        case .automatic: item["connectionType"] = "NOT CONNECTED"
        case .standalone: item["connectionType"] = "STANDALONE"
        case .cluster: item["connectionType"] = "CLUSTER"
        case .sentinel: item["connectionType"] = "SENTINEL"
        }
        if profile.deployment == .sentinel {
            item["username"] = profile.sentinel?.username ?? ""
            var group: [String: Any] = ["name": profile.sentinel?.group ?? "", "username": profile.username]
            if let password = secrets?.password { group["password"] = password }
            item["sentinelMaster"] = group
            if let password = secrets?.sentinelPassword { item["password"] = password }
        } else {
            item["username"] = profile.username
            if let password = secrets?.password { item["password"] = password }
        }
        if let serverName = profile.tlsServerName { item["tlsServername"] = serverName }
        if let ca = profile.tls.caCertificate { item["caCert"] = ["name": ca.fileName, "certificate": ca.pem] }
        if let seconds = profile.connectTimeoutSeconds { item["timeout"] = seconds * 1000 }
        if !tags.isEmpty { item["tags"] = tags.map { ["key": $0.key, "value": $0.value] } }
        item["ssh"] = profile.usesSSH
        var extra: [String: Any] = [:]
        if profile.usesSSH, let ssh = profile.ssh {
            var options: [String: Any] = ["host": ssh.host, "port": ssh.port, "username": ssh.username]
            if let password = secrets?.sshPassword { options["password"] = password }
            if let key = secrets?.sshPrivateKey {
                if let text = String(data: key, encoding: .utf8) { options["privateKey"] = text } else { extra["sshPrivateKey"] = key.base64EncodedString() }
                if let passphrase = secrets?.sshPrivateKeyPassphrase { options["passphrase"] = passphrase }
            }
            item["sshOptions"] = options
        }
        if let certificate = secrets?.clientCertificate {
            extra["clientCertificate"] = certificate.base64EncodedString()
            if let password = secrets?.clientCertificatePassword { extra["clientCertificatePassword"] = password }
        }
        if let password = secrets?.proxyPassword { extra["proxyPassword"] = password }
        var saved = profile
        saved.lastConnectedAt = nil
        var puggledb: [String: Any] = ["version": 1, "profile": try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved))]
        if !extra.isEmpty { puggledb["secrets"] = extra }
        item["puggledb"] = puggledb
        return item
    }

    private static func compressorName(_ compression: RedisCompression) -> String {
        switch compression {
        case .none: "NONE"
        case .gzip: "GZIP"
        case .zstd: "ZSTD"
        case .lz4: "LZ4"
        case .snappy: "SNAPPY"
        case .brotli: "Brotli"
        case .phpGZCompress: "PHPGZCompress"
        }
    }
}
