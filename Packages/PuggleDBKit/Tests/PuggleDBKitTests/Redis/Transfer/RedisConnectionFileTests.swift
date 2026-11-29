import CryptoKit
import Foundation
import Security
import Testing
@testable import PuggleDBKit

/// Connection files: Redis connections read from the files Redis apps export (nested JSON, base64 JSON, flat key
/// lists), each with what came through, and PuggleDB’s own exported and read back.
@Suite("Redis connection files", .timeLimit(.minutes(1)))
struct RedisConnectionFileTests {
    // MARK: Fixtures

    /// The test client certificate as PEM, its P-256 key as PKCS #8 and as SEC1 PEM, and its subject, from
    /// `Fixtures/PostgresTLS/client.p12`.
    private static func clientPEM() throws -> (certificate: String, key: String, sec1Key: String, subject: String?) {
        let url = try #require(Bundle.module.url(forResource: "client.p12", withExtension: nil, subdirectory: "Fixtures/PostgresTLS"))
        let identity = try ClientIdentity(pkcs12: Data(contentsOf: url), password: "puggle")
        var certificate: SecCertificate?
        var secKey: SecKey?
        SecIdentityCopyCertificate(identity.identity, &certificate)
        SecIdentityCopyPrivateKey(identity.identity, &secKey)
        let der = try #require(certificate.map { SecCertificateCopyData($0) as Data })
        let x963 = try #require(secKey.flatMap { SecKeyCopyExternalRepresentation($0, nil) as Data? })
        let key = try P256.Signing.PrivateKey(x963Representation: x963)
        let sec1 = RedisConnectionImportDER.sequence([
            RedisConnectionImportDER.integer(1), RedisConnectionImportDER.octetString(key.rawRepresentation),
            RedisConnectionImportDER.explicit(0, RedisConnectionImportDER.oid([1, 2, 840, 10045, 3, 1, 7])),
            RedisConnectionImportDER.explicit(1, RedisConnectionImportDER.element(0x03, Data([0]) + key.publicKey.x963Representation)),
        ])
        return (pem("CERTIFICATE", der), key.pemRepresentation, pem("EC PRIVATE KEY", sec1), identity.subjectSummary)
    }

    private static func pem(_ label: String, _ der: Data) -> String {
        "-----BEGIN \(label)-----\n" + der.base64EncodedString(options: .lineLength64Characters) + "\n-----END \(label)-----\n"
    }

    private static func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    // MARK: Nested JSON

    @Test("A nested export's every field maps: name, address, database, user, TLS with its CA and client certificate, SSH, compression, tags, environment, timeout: catches a field dropped on the way")
    func nestedFields() throws {
        let client = try Self.clientPEM()
        let data = try Self.json([[
            "id": "8c3c1a1e", "host": "cache.example.com", "port": 6380, "name": "Pug Cache", "db": 2, "username": "app", "password": "s3cret",
            "connectionType": "STANDALONE", "provider": "REDIS", "lastConnection": "2026-11-01T10:00:00.000Z", "modules": [],
            "tls": true, "tlsServername": "cache.internal", "verifyServerCert": false,
            "caCert": ["id": "1", "name": "ca.pem", "certificate": client.certificate],
            "clientCert": ["id": "2", "name": "client", "certificate": client.certificate, "key": client.sec1Key],
            "ssh": true, "sshOptions": ["host": "bastion.example.com", "port": 2222, "username": "deploy", "password": NSNull(),
                                        "privateKey": "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==\n-----END OPENSSH PRIVATE KEY-----\n", "passphrase": "pp"],
            "compressor": "GZIP", "forceStandalone": false, "tags": [["key": "Env", "value": "Production"], ["key": "env", "value": "dup"]],
            "environment": "production", "timeout": 45000, "keyNameFormat": "HEX",
        ] as [String: Any]])
        let result = try RedisConnectionImport.read(data)
        #expect(result.format == .json && result.importedCount == 1)
        let item = try #require(result.items.first)
        #expect(item.outcome == .imported && item.name == "Pug Cache" && item.address == "cache.example.com:6380")
        let profile = try #require(item.connection?.redis)
        #expect(profile.name == "Pug Cache" && profile.hosts == [RedisHost(host: "cache.example.com", port: 6380)] && profile.database == 2)
        #expect(profile.deployment == .automatic && profile.username == "app" && item.secrets.password == "s3cret")
        #expect(profile.usesTLS && profile.tlsServerName == "cache.internal" && profile.tls.allowsInvalidCertificates && profile.tls.allowsInvalidHostnames)
        #expect(profile.tls.caCertificate == CACertificate(fileName: "ca.pem", pem: client.certificate))
        #expect(profile.tls.usesClientCertificate)
        // The client certificate and its key became the PKCS #12 file connections keep, and it opens.
        let p12 = try #require(item.secrets.clientCertificate)
        let opened = try ClientIdentity(pkcs12: p12, password: try #require(item.secrets.clientCertificatePassword))
        #expect(opened.subjectSummary == client.subject)
        #expect(profile.transport == .ssh && profile.ssh == SSHSettings(host: "bastion.example.com", port: 2222, username: "deploy", authMethod: .privateKey,
                                                                         privateKeyFileName: "Imported key"))
        #expect(item.secrets.sshPrivateKey.map { String(decoding: $0, as: UTF8.self) }?.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----") == true)
        #expect(item.secrets.sshPrivateKeyPassphrase == "pp" && item.secrets.sshPassword == nil)
        #expect(profile.compression == .gzip && profile.environment == .production && profile.connectTimeoutSeconds == 45 && profile.keyNameFormat == .hex)
        #expect(item.connection?.tags == [ConnectionTag(key: "env", value: "production")])
        #expect(profile.lastConnectedAt == nil)
    }

    @Test("A Sentinel connection's own user and password are the sentinels', and its group's are the primary's: catches the sentinels' password sent to the primary")
    func sentinel() throws {
        let data = try Self.json([
            ["host": "sentinel.example.com", "username": "watcher", "password": "sentinel-pass", "connectionType": "SENTINEL",
             "sentinelMaster": ["name": "mymaster", "username": "app", "password": "primary-pass"]] as [String: Any],
            ["host": "s2", "port": 26380, "sentinelMaster": ["name": "other"]] as [String: Any],
        ])
        let result = try RedisConnectionImport.read(data)
        let first = try #require(result.items.first?.connection?.redis)
        #expect(first.deployment == .sentinel && first.hosts == [RedisHost(host: "sentinel.example.com", port: 26379)])
        #expect(first.sentinel == RedisSentinelSettings(group: "mymaster", username: "watcher") && first.username == "app")
        #expect(result.items[0].secrets.sentinelPassword == "sentinel-pass" && result.items[0].secrets.password == "primary-pass")
        // A group’s name alone makes it a Sentinel connection.
        #expect(result.items[1].connection?.redis?.deployment == .sentinel && result.items[1].connection?.redis?.sentinel?.group == "other")
    }

    @Test("Items that can't be imported fail with a reason, and items with a file's path for a certificate import without it, saying so: catches a whole file refused for one item")
    func outcomes() throws {
        let data = try Self.json([
            ["name": "No host"] as [String: Any],
            ["host": "a", "port": 70000] as [String: Any],
            ["host": "b", "db": -1] as [String: Any],
            ["host": "c", "connectionType": "CLUSTER", "caCert": ["name": "ca", "certificate": "/Users/pug/ca.pem"]] as [String: Any],
            ["host": "d", "clientCert": ["name": "client", "certificate": "-----BEGIN CERTIFICATE-----\nAA==\n-----END CERTIFICATE-----"]] as [String: Any],
            ["host": "e", "compressor": "Mystery", "sshOptions": ["host": "jump"]] as [String: Any],
            "not an object",
        ])
        let result = try RedisConnectionImport.read(data)
        #expect(result.items.map(\.outcome) == [
            .failed("It has no host."),
            .failed("Its port, “70000”, isn’t a number from 0 to 65535."),
            .failed("Its database, “-1”, isn’t a number from 0 up."),
            .partlyImported(["Its CA certificate is a file’s name, “/Users/pug/ca.pem”, rather than the certificate, and PuggleDB doesn’t open files an import names. Choose the certificate in the connection’s TLS settings."]),
            .partlyImported(["Its client certificate came without its private key (the file was exported without secrets), so it was left out."]),
            .partlyImported(["Its SSH tunnel was left out: the file gives no SSH user name.",
                             "Its compression, “Mystery”, is one PuggleDB doesn’t know, so values are shown as they are."]),
            .failed("It isn’t a JSON object."),
        ])
        #expect(result.failedCount == 4 && result.partlyImportedCount == 3 && result.connections.count == 3)
        #expect(result.items[0].name == "No host" && result.items[3].name == "c:6379")
        let cluster = try #require(result.items[3].connection?.redis)
        #expect(cluster.deployment == .cluster && cluster.usesTLS && cluster.tls.caCertificate == nil && !cluster.tls.allowsInvalidCertificates)
        #expect(result.items[5].connection?.redis?.ssh == nil)
    }

    // MARK: Base64 and flat keys

    @Test("A base64 export reads with its own names: connectionName, auth, cluster, separator, read-only, sslOptions, sentinelOptions: catches the base64 form refused")
    func base64() throws {
        let client = try Self.clientPEM()
        let items: [[String: Any]] = [
            ["connectionName": "Legacy", "host": "10.0.0.5", "port": 7000, "auth": "pw", "cluster": true, "separator": "/", "connectionReadOnly": true,
             "sslOptions": ["ca": client.certificate, "cert": client.certificate, "key": client.key, "servername": "redis.internal",
                            "rejectUnauthorized": true]],
            ["connectionName": "Watched", "host": "s1", "port": 26379, "auth": "sentinel-pw",
             "sentinelOptions": ["masterName": "mymaster", "nodePassword": "node-pw"]],
            ["connectionName": "Paths", "host": "p", "sslOptions": ["key": "/keys/client.key", "cert": "/keys/client.crt", "ca": ""],
             "sshOptions": ["host": "jump", "port": 22, "username": "me", "privatekey": "/Users/me/.ssh/id_ed25519"]],
        ]
        let data = try Self.json(items).base64EncodedData(options: .lineLength76Characters)
        let result = try RedisConnectionImport.read(data)
        #expect(result.format == .base64JSON)
        let legacy = try #require(result.items[0].connection?.redis)
        #expect(result.items[0].outcome == .imported && legacy.name == "Legacy" && legacy.deployment == .cluster && result.items[0].secrets.password == "pw")
        #expect(legacy.keyDelimiters == ["/"] && legacy.isReadOnly && legacy.tlsServerName == "redis.internal" && !legacy.tls.allowsInvalidCertificates)
        #expect(legacy.tls.usesClientCertificate && result.items[0].secrets.clientCertificate != nil)
        let watched = try #require(result.items[1].connection?.redis)
        #expect(watched.deployment == .sentinel && watched.sentinel?.group == "mymaster")
        #expect(result.items[1].secrets.sentinelPassword == "sentinel-pw" && result.items[1].secrets.password == "node-pw")
        guard case .partlyImported(let notes) = result.items[2].outcome else { Issue.record("Paths should be partly imported"); return }
        #expect(notes.count == 2 && notes[0].contains("“/keys/client.crt”") && notes[1].contains("“/Users/me/.ssh/id_ed25519”"))
        #expect(result.items[2].connection?.redis?.ssh?.authMethod == .privateKey && result.items[2].secrets.sshPrivateKey == nil)
    }

    @Test("A flat key list reads: auth, ssl, the SSH keys, an agent left out, the separator and timeouts: catches flat keys ignored")
    func flatKeys() throws {
        let data = try Self.json([[
            "name": "Old Box", "host": "box.local", "port": 6379, "auth": "pw", "username": "", "ssl": true, "ssl_ca_cert_path": "",
            "ssl_local_cert_path": "", "ssl_private_key_path": "", "ssh_host": "jump.local", "ssh_port": 2200, "ssh_user": "ops", "ssh_password": "ssh-pw",
            "ssh_private_key_path": "", "ssh_agent_path": "/tmp/agent.sock", "namespace_separator": "::", "timeout_connect": 60000, "timeout_execute": 120500,
            "keys_pattern": "*", "db_scan_limit": 20,
        ] as [String: Any]])
        let result = try RedisConnectionImport.read(data)
        #expect(result.format == .flatJSON)
        let item = try #require(result.items.first)
        let profile = try #require(item.connection?.redis)
        #expect(profile.usesTLS && !profile.tls.allowsInvalidCertificates && item.secrets.password == "pw" && profile.username.isEmpty)
        #expect(profile.ssh == SSHSettings(host: "jump.local", port: 2200, username: "ops") && item.secrets.sshPassword == "ssh-pw")
        #expect(profile.keyDelimiters == ["::"] && profile.connectTimeoutSeconds == 60 && profile.commandTimeoutSeconds == 121)
        #expect(item.outcome == .partlyImported([
            "It signs in to its SSH server with an agent, “/tmp/agent.sock”, and PuggleDB signs in with a password or a private key. Set one in the connection’s SSH settings.",
        ]))
    }

    @Test("A file that's neither JSON nor base64 JSON, or too large, is refused whole, saying why: catches a crash on a stray file")
    func unreadableFiles() throws {
        #expect(throws: TransferError("notes.txt isn’t a file of Redis connections: it holds neither a JSON list of connections nor one encoded in base64.")) {
            _ = try RedisConnectionImport.read(Data("hello there".utf8), fileName: "notes.txt")
        }
        #expect(throws: TransferError.self) { _ = try RedisConnectionImport.read(Data("[{\"host\": ".utf8)) }
        let folder = try RedisTransferTest.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let large = folder.appendingPathComponent("large.json")
        try Data(count: RedisConnectionImport.maxFileSize + 1).write(to: large)
        #expect(throws: TransferError.self) { _ = try RedisConnectionImport.read(contentsOf: large) }
        // One object rather than a list is one connection; an object holding a list is that list.
        #expect(try RedisConnectionImport.read(Data(#"{"host":"solo"}"#.utf8)).items.count == 1)
        #expect(try RedisConnectionImport.read(Data(#"{"connections":[{"host":"a"},{"host":"b"}]}"#.utf8)).items.count == 2)
    }

    @Test("The certificate helpers accept PKCS #8, RSA and EC keys and refuse encrypted ones: catches an EC key made into a file that won't open")
    func keys() throws {
        // An RSA key (PKCS #1) goes inside PKCS #8 as it is, under rsaEncryption.
        let rsa = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let pkcs1 = try #require(SecKeyCopyExternalRepresentation(rsa, nil) as Data?)
        let rsaInfo = try #require(RedisConnectionImportDER.elements(of: try RedisConnectionImportCertificates.privateKeyInfo(Self.pem("RSA PRIVATE KEY", pkcs1))))
        #expect(rsaInfo.count == 3 && rsaInfo[2].contents == pkcs1)
        #expect(RedisConnectionImportDER.elements(ofContents: rsaInfo[1].contents)?.first?.raw == RedisConnectionImportDER.oid([1, 2, 840, 113549, 1, 1, 1]))
        // A SEC1 key naming its curve, as OpenSSL writes one.
        let key = P256.Signing.PrivateKey()
        let sec1 = RedisConnectionImportDER.sequence([
            RedisConnectionImportDER.integer(1), RedisConnectionImportDER.octetString(key.rawRepresentation),
            RedisConnectionImportDER.explicit(0, RedisConnectionImportDER.oid([1, 2, 840, 10045, 3, 1, 7])),
            RedisConnectionImportDER.explicit(1, RedisConnectionImportDER.element(0x03, Data([0]) + key.publicKey.x963Representation)),
        ])
        let info = try RedisConnectionImportCertificates.privateKeyInfo(Self.pem("EC PRIVATE KEY", sec1))
        let fields = try #require(RedisConnectionImportDER.elements(of: info))
        #expect(fields.count == 3 && fields[0].contents == Data([0]))
        let algorithm = try #require(RedisConnectionImportDER.elements(ofContents: fields[1].contents))
        #expect(algorithm.map(\.raw) == [RedisConnectionImportDER.oid([1, 2, 840, 10045, 2, 1]), RedisConnectionImportDER.oid([1, 2, 840, 10045, 3, 1, 7])])
        #expect(try P256.Signing.PrivateKey(derRepresentation: info).rawRepresentation == key.rawRepresentation)
        // PKCS #8 passes through; a SEC1 key with its curve spelled out instead of named can’t be made PKCS #8 here.
        #expect(try RedisConnectionImportCertificates.privateKeyInfo(key.pemRepresentation) == key.derRepresentation)
        let explicitCurve = try String(contentsOf: try #require(Bundle.module.url(forResource: "ecdsa-p256-sec1", withExtension: nil, subdirectory: "Fixtures/SSHKeys")),
                                       encoding: .utf8)
        #expect(throws: TransferError("its client key is an EC key that doesn’t name its curve")) {
            _ = try RedisConnectionImportCertificates.privateKeyInfo(explicitCurve)
        }
        #expect(throws: TransferError.self) {
            _ = try RedisConnectionImportCertificates.privateKeyInfo("-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----")
        }
        #expect(throws: TransferError.self) {
            _ = try RedisConnectionImportCertificates.privateKeyInfo("-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,00\n\nAAAA\n-----END RSA PRIVATE KEY-----")
        }
        // RFC 7292’s derivation, against a known answer (key ID 1, “smeg”, salt 0A58CF64530D823F, one iteration).
        let derived = RedisConnectionImportPKCS12.derive(password: "smeg", salt: [0x0A, 0x58, 0xCF, 0x64, 0x53, 0x0D, 0x82, 0x3F], id: 1, length: 24, iterations: 1)
        #expect(derived.map { String(format: "%02X", $0) }.joined() == "8AAAE6297B6CB04642AB5B077851284EB7128F1A2A7FBCA3")
    }

    // MARK: Export

    @Test("PuggleDB's export reads back exactly, secrets left out unless asked for, and other kinds of connection passed over: catches a round trip that loses settings")
    func exportRoundTrip() throws {
        let client = try Self.clientPEM()
        let p12 = try RedisConnectionImportCertificates.pkcs12(certificate: client.certificate, key: client.key, password: "pw")
        var profile = RedisProfile(name: "Pug Cache", deployment: .sentinel, hosts: [RedisHost(host: "s1", port: 26379), RedisHost(host: "s2", port: 26380)],
                                   sentinel: RedisSentinelSettings(group: "mymaster", username: "watcher"), username: "app", database: 3,
                                   tls: TLSSettings(isEnabled: true, caCertificate: CACertificate(fileName: "ca.pem", pem: client.certificate), usesClientCertificate: true),
                                   transport: .ssh, ssh: SSHSettings(host: "jump", port: 22, username: "ops", authMethod: .privateKey, privateKeyFileName: "id_ed25519"),
                                   proxy: ProxySettings(kind: .socks5, host: "proxy", port: 1080, username: "p"), protocolPreference: .resp3, keyDelimiters: [":", "/"],
                                   environment: .production, compression: .zstd, isReadOnly: true, lastConnectedAt: Date(), extraParameters: ["x": "y"])
        profile.color = .default
        var connection = SavedConnection(redis: profile)
        connection.tags = [ConnectionTag(key: "env", value: "prod")]
        let secrets = ConnectionSecrets(password: "primary", clientCertificate: p12, clientCertificatePassword: "pw", sshPrivateKey: Data("-----BEGIN OPENSSH PRIVATE KEY-----\nx\n-----END OPENSSH PRIVATE KEY-----".utf8),
                                        sshPrivateKeyPassphrase: "pp", proxyPassword: "proxy-pw", sentinelPassword: "sentinel")
        let mongo = SavedConnection(mongoDB: ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Mongo", endpoint: .hosts([HostAddress(host: "m")])))

        let withoutSecrets = try RedisConnectionExport.json([connection, mongo])
        let text = String(decoding: withoutSecrets, as: UTF8.self)
        #expect(!text.contains("primary") && !text.contains("proxy-pw") && !text.contains("OPENSSH") && !text.contains("Mongo"))
        let plain = try RedisConnectionImport.read(withoutSecrets)
        #expect(plain.items.count == 1)
        let plainItem = try #require(plain.items.first)
        #expect(plainItem.secrets == ConnectionSecrets())
        var expected = profile
        expected.lastConnectedAt = nil
        expected.id = try #require(plainItem.connection?.id)
        #expect(plainItem.connection?.redis == expected && plainItem.connection?.tags == connection.tags)
        #expect(plainItem.connection?.id != profile.id)
        #expect(plainItem.outcome == .partlyImported([
            "Its client certificate wasn’t in the file, which was exported without secrets. Choose it in the connection’s TLS settings.",
            "Its SSH private key wasn’t in the file, which was exported without secrets. Choose it in the connection’s SSH settings.",
        ]))

        let full = try RedisConnectionImport.read(try RedisConnectionExport.json([connection], secrets: [profile.id: secrets]))
        let item = try #require(full.items.first)
        #expect(item.outcome == .imported && item.secrets == secrets)

        // Other apps read the common fields: a Sentinel connection’s top-level password is the sentinels’.
        let object = try #require(try JSONSerialization.jsonObject(with: RedisConnectionExport.json([connection], secrets: [profile.id: secrets])) as? [[String: Any]])
        #expect(object[0]["host"] as? String == "s1" && object[0]["port"] as? Int == 26379 && object[0]["connectionType"] as? String == "SENTINEL")
        #expect(object[0]["password"] as? String == "sentinel" && (object[0]["sentinelMaster"] as? [String: Any])?["password"] as? String == "primary")
        #expect(object[0]["compressor"] as? String == "ZSTD" && object[0]["environment"] as? String == "production")
    }
}
