import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

private typealias Help = SnowflakeFileTransferTesting

private func decode(_ json: String) throws -> SnowflakeQueryData {
    try JSONDecoder().decode(SnowflakeQueryData.self, from: Data(json.utf8))
}

@Suite("Snowflake file transfers: replies")
struct SnowflakeFileTransferReplyTests {
    @Test("A PUT's reply says where the files go, with the stage's key, credentials and options")
    func upload() throws {
        let data = try decode("""
        {"command":"UPLOAD","src_locations":["/Users/me/data/*.csv"],"autoCompress":false,"sourceCompression":"GZIP","overwrite":"true",
         "parallel":"8","threshold":200000000,"queryId":"01b2",
         "stageInfo":{"locationType":"s3","location":"sfc-bucket/stages/abc/","region":"us-west-2","endPoint":"","isClientSideEncrypted":true,
           "creds":{"AWS_KEY_ID":"AKID","AWS_SECRET_KEY":"SECRET","AWS_TOKEN":"TOKEN"},"useS3RegionalUrl":true},
         "encryptionMaterial":{"queryStageMasterKey":"AAECAwQFBgcICQoLDA0ODw==","queryId":"01b2","smkId":9876543210}}
        """)
        let command = try #require(data.fileTransfer)
        #expect(command.direction == .upload)
        #expect(command.sourceLocations == ["/Users/me/data/*.csv"])
        #expect(command.autoCompress == false)
        #expect(command.sourceCompression == "gzip")
        #expect(command.overwrite)
        #expect(command.parallel == 8)
        #expect(command.threshold == 200_000_000)
        #expect(command.stage.locationType == "S3")
        #expect(command.stage.bucket == "sfc-bucket")
        #expect(command.stage.folder == "stages/abc/")
        #expect(command.stage.endPoint == nil)
        #expect(command.stage.useRegionalURL)
        #expect(command.stage.credential("AWS_TOKEN") == "TOKEN")
        #expect(command.uploadEncryption == SnowflakeFileEncryptionMaterial(masterKey: "AAECAwQFBgcICQoLDA0ODw==", queryID: "01b2", keyID: "9876543210"))
        #expect(data.queryID == "01b2")
    }

    @Test("A GET's reply has each file's key (or none) and presigned URL, in the files' order")
    func download() throws {
        let data = try decode("""
        {"command":"DOWNLOAD","src_locations":["a.csv.gz","b.csv.gz"],"localLocation":"~/Downloads/","parallel":10,
         "stageInfo":{"locationType":"GCS","location":"bucket/stages/x","creds":{}},
         "presignedUrls":["https://storage.test/a?sig=1",null],
         "encryptionMaterial":[null,{"queryStageMasterKey":"AAECAwQFBgcICQoLDA0ODw==","queryId":"q","smkId":"7"}]}
        """)
        let command = try #require(data.fileTransfer)
        #expect(command.direction == .download)
        #expect(command.localLocation == "~/Downloads/")
        #expect(command.stage.folder == "stages/x/")
        #expect(command.downloadEncryption(at: 0) == nil)
        #expect(command.downloadEncryption(at: 1)?.keyID == "7")
        #expect(command.downloadEncryption(at: 2) == nil)
        #expect(command.presignedURL(at: 0) == "https://storage.test/a?sig=1")
        #expect(command.presignedURL(at: 1) == nil)
    }

    @Test("Other replies have no file transfer, so they're read as results")
    func others() throws {
        #expect(try decode(#"{"rowtype":[],"rowset":[],"queryId":"q"}"#).fileTransfer == nil)
        #expect(try decode(#"{"command":"SELECT","stageInfo":{"locationType":"S3"}}"#).fileTransfer == nil)
        #expect(try decode(#"{"command":"UPLOAD"}"#).fileTransfer == nil)
    }
}

@Suite("Snowflake file transfers: compression")
struct SnowflakeFileTransferCompressionTests {
    @Test("A file's compression is known by its extension, in any case, then by its first bytes")
    func detection() {
        #expect(SnowflakeFileCompression.detect(fileName: "orders.csv.GZ", head: []) == .gzip)
        #expect(SnowflakeFileCompression.detect(fileName: "orders.csv.bz2", head: []) == .bzip2)
        #expect(SnowflakeFileCompression.detect(fileName: "orders.csv.zst", head: []) == .zstd)
        #expect(SnowflakeFileCompression.detect(fileName: "orders.br", head: []) == .brotli)
        #expect(SnowflakeFileCompression.detect(fileName: "archive.Z", head: []) == .compress)
        #expect(SnowflakeFileCompression.detect(fileName: "data.parquet", head: []) == .parquet)
        #expect(SnowflakeFileCompression.detect(fileName: "noname", head: [0x1F, 0x8B, 8, 0]) == .gzip)
        #expect(SnowflakeFileCompression.detect(fileName: "noname", head: Array("BZh91AY".utf8)) == .bzip2)
        #expect(SnowflakeFileCompression.detect(fileName: "noname", head: [0x28, 0xB5, 0x2F, 0xFD, 0]) == .zstd)
        #expect(SnowflakeFileCompression.detect(fileName: "noname", head: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) == .xz)
        #expect(SnowflakeFileCompression.detect(fileName: "noname", head: Array("PAR1abc".utf8)) == .parquet)
        #expect(SnowflakeFileCompression.detect(fileName: "noname", head: Array("ORCabc".utf8)) == .orc)
        #expect(SnowflakeFileCompression.detect(fileName: "orders.csv", head: Array("id,name\n".utf8)) == nil)
        #expect(SnowflakeFileCompression.detect(fileName: ".gz", head: []) == nil)
    }

    @Test("SOURCE_COMPRESSION's names and aliases find their compression; unsupported ones say so")
    func names() {
        #expect(SnowflakeFileCompression.named("bz2") == .bzip2)
        #expect(SnowflakeFileCompression.named("BROTLI") == .brotli)
        #expect(SnowflakeFileCompression.named("raw_deflate") == .rawDeflate)
        #expect(SnowflakeFileCompression.named("x-gzip") == .gzip)
        #expect(SnowflakeFileCompression.named("none") == SnowflakeFileCompression.none)
        #expect(SnowflakeFileCompression.named("snappy") == nil)
        #expect(SnowflakeFileCompression.xz.isSupported == false)
        #expect(SnowflakeFileCompression.lzma.isSupported == false)
        #expect(SnowflakeFileCompression.zstd.isSupported)
    }

    @Test("Gzipping gives gzip's format with no name or time in it, the same bytes every time, and its digest")
    func gzip() throws {
        let folder = try Help.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("rows.csv")
        let text = Help.text(3_000_000)
        try text.write(to: source)
        let first = folder.appendingPathComponent("one.gz")
        let second = folder.appendingPathComponent("two.gz")
        let progress = LockedValue<Int64>(0)
        let made = try SnowflakeGzipWriter.gzip(source, to: first) { read in progress.set(read) }
        _ = try SnowflakeGzipWriter.gzip(source, to: second) { _ in }
        let bytes = try Data(contentsOf: first)
        #expect(bytes == (try Data(contentsOf: second)))
        #expect(Array(bytes.prefix(8)) == [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0])
        #expect(made.size == Int64(bytes.count))
        #expect(made.digest == Help.digest(bytes))
        #expect(progress.value == Int64(text.count))
        #expect(try Help.gunzip(bytes) == text)
        #expect(bytes.count < text.count / 2)
        // An empty file gzips too.
        let empty = folder.appendingPathComponent("empty.csv")
        try Data().write(to: empty)
        let gzipped = folder.appendingPathComponent("empty.gz")
        _ = try SnowflakeGzipWriter.gzip(empty, to: gzipped) { _ in }
        #expect(try Help.gunzip(try Data(contentsOf: gzipped)) == Data())
    }
}

@Suite("Snowflake file transfers: encryption")
struct SnowflakeFileTransferEncryptionTests {
    @Test("Files of every length come back from CBC as they went in, padded to whole blocks", arguments: [0, 1, 15, 16, 17, 4096, 1_048_579])
    func cbc(length: Int) throws {
        let plain = Help.text(length, seed: length)
        let key = try SnowflakeFileEncryption.randomBytes(32)
        let iv = try SnowflakeFileEncryption.randomBytes(16)
        let encrypting = try SnowflakeFileCipher(encrypting: true, key: key, iv: iv)
        var sealed = Data()
        var offset = 0
        while offset < plain.count {
            let end = min(offset + 1000, plain.count)
            sealed += try encrypting.update(plain.subdata(in: offset..<end))
            offset = end
        }
        sealed += try encrypting.finish()
        #expect(sealed.count == (length / 16 + 1) * 16)
        let decrypting = try SnowflakeFileCipher(encrypting: false, key: key, iv: iv)
        #expect(try decrypting.update(sealed) + decrypting.finish() == plain)
    }

    @Test("A file's own key is wrapped with the stage's key, and the material description names the key")
    func keys() throws {
        let made = try SnowflakeFileEncryption.newFileKey(Help.material)
        #expect(made.key.count == 16)
        #expect(made.iv.count == 16)
        #expect(made.metadata.materialDescription == #"{"queryId":"01b2-put","smkId":"4242","keySize":"128"}"#)
        #expect(Data(base64Encoded: made.metadata.key)?.count == 32)
        let unwrapped = try SnowflakeFileEncryption.fileKey(made.metadata, material: Help.material)
        #expect(unwrapped.key == made.key)
        #expect(unwrapped.iv == made.iv)
        // Another master key never gives the file's key back: it fails, or (unpadding by chance) gives another key.
        let other = SnowflakeFileEncryptionMaterial(masterKey: Data(repeating: 9, count: 16).base64EncodedString(), queryID: "q", keyID: "1")
        #expect((try? SnowflakeFileEncryption.fileKey(made.metadata, material: other))?.key != made.key)
        // A wrapped key of a length AES doesn't have, or one that isn't base64, can't be used.
        let master = try SnowflakeFileEncryption.masterKey(Help.material)
        let odd = try SnowflakeFileEncryption.ecb(encrypting: true, try SnowflakeFileEncryption.randomBytes(20), key: master)
        var oddMetadata = made.metadata
        oddMetadata.key = Data(odd).base64EncodedString()
        #expect(throws: SnowflakeFileTransferFailure.self) { try SnowflakeFileEncryption.fileKey(oddMetadata, material: Help.material) }
        var unreadable = made.metadata
        unreadable.key = "not base64!"
        #expect(throws: SnowflakeFileTransferFailure.self) { try SnowflakeFileEncryption.fileKey(unreadable, material: Help.material) }
        let short = SnowflakeFileEncryptionMaterial(masterKey: "AAEC", queryID: "q", keyID: "1")
        #expect(throws: SnowflakeFileTransferFailure.self) { try SnowflakeFileEncryption.newFileKey(short) }
    }

    @Test("A preparation gzips, takes the digest before encrypting, and encrypts what's sent")
    func preparation() throws {
        let folder = try Help.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("orders.csv")
        let text = Help.text(200_000)
        try text.write(to: source)
        let prepared = try SnowflakePreparedUpload.prepare(source, gzip: true, material: Help.material, in: folder) { _ in }
        defer { try? FileManager.default.removeItem(at: prepared.url) }
        #expect(prepared.isTemporary)
        let sent = try Data(contentsOf: prepared.url)
        #expect(prepared.size == Int64(sent.count))
        #expect(prepared.md5 == Data(Insecure.MD5.hash(data: sent)).base64EncodedString())
        let encryption = try #require(prepared.encryption)
        let gzipped = try Help.decrypt(sent, key: encryption.key, iv: encryption.iv)
        #expect(prepared.digest == Help.digest(gzipped))
        #expect(try Help.gunzip(gzipped) == text)
        // Nothing to change: the file itself goes, with its digest.
        let plain = try SnowflakePreparedUpload.prepare(source, gzip: false, material: nil, in: folder) { _ in }
        #expect(!plain.isTemporary)
        #expect(plain.url == source)
        #expect(plain.digest == Help.digest(text))
    }

    @Test("GCM keeps its tag after the bytes and refuses anything changed")
    func gcm() throws {
        let plain = Help.text(10_000)
        let (sealed, metadata) = try SnowflakeFileGCM.encrypt(plain, material: Help.material)
        #expect(sealed.count == plain.count + 16)
        #expect(Data(base64Encoded: metadata.keyIV)?.count == 12)
        #expect(Data(base64Encoded: metadata.dataIV)?.count == 12)
        #expect(Data(base64Encoded: metadata.key)?.count == 32)
        #expect(metadata.keyAAD.isEmpty && metadata.dataAAD.isEmpty)
        #expect(try SnowflakeFileGCM.decrypt(sealed, metadata: metadata, material: Help.material) == plain)
        var changed = sealed
        changed[100] ^= 1
        #expect(throws: SnowflakeFileTransferFailure.self) { try SnowflakeFileGCM.decrypt(changed, metadata: metadata, material: Help.material) }
        var otherIV = metadata
        otherIV.dataIV = Data(repeating: 0, count: 12).base64EncodedString()
        #expect(throws: SnowflakeFileTransferFailure.self) { try SnowflakeFileGCM.decrypt(sealed, metadata: otherIV, material: Help.material) }
    }

    @Test("The encryption data stored with blobs and objects carries the wrapped key and IV, and reads back")
    func encryptionData() throws {
        let metadata = SnowflakeFileEncryptionMetadata(key: "S0VZ", iv: "SVY=", materialDescription: #"{"queryId":"q","smkId":"1","keySize":"128"}"#)
        let text = SnowflakeFileEncryption.encryptionData(metadata, agentAlgorithm: "AES_CBC_128")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(object["EncryptionMode"] as? String == "FullBlob")
        #expect((object["EncryptionAgent"] as? [String: Any])?["EncryptionAlgorithm"] as? String == "AES_CBC_128")
        #expect(SnowflakeFileEncryption.metadata(encryptionData: text, materialDescription: metadata.materialDescription) == metadata)
        #expect(SnowflakeFileEncryption.metadata(encryptionData: "{}", materialDescription: nil) == nil)
    }
}

@Suite("Snowflake file transfers: statements and names")
struct SnowflakeFileTransferStatementTests {
    static let raw = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "RAW")

    @Test("PUT and GET name the local file or folder as a quoted file URL, and the stage's folder")
    func statements() {
        let folder = SnowflakeStageLocation(.named(Self.raw), path: "2024/")
        let put = SnowflakeFileStatements.put(URL(fileURLWithPath: "/Users/me/My Files/it's.csv"), into: folder,
                                              options: SnowflakeFileUploadOptions(autoCompress: false, sourceCompression: "gzip", overwrite: true, parallel: 200))
        #expect(put == "PUT 'file:///Users/me/My Files/it''s.csv' @SHOP.PUBLIC.RAW/2024/ PARALLEL = 99 AUTO_COMPRESS = FALSE SOURCE_COMPRESSION = GZIP OVERWRITE = TRUE")
        #expect(SnowflakeFileStatements.put(URL(fileURLWithPath: "/tmp/a.csv"), into: SnowflakeStageLocation(.user))
            == "PUT 'file:///tmp/a.csv' @~ PARALLEL = 4 AUTO_COMPRESS = TRUE SOURCE_COMPRESSION = AUTO_DETECT OVERWRITE = FALSE")
        #expect(SnowflakeFileStatements.put(URL(fileURLWithPath: "/tmp/a.csv"), into: SnowflakeStageLocation(.user, path: "in"))
            .hasPrefix("PUT 'file:///tmp/a.csv' @~/in/ "))
        let get = SnowflakeFileStatements.get(folder, into: URL(fileURLWithPath: "/Users/me/Downloads", isDirectory: true), pattern: "^(raw/2024/a[.]csv)$")
        #expect(get == "GET @SHOP.PUBLIC.RAW/2024/ 'file:///Users/me/Downloads/' PARALLEL = 10 PATTERN = '^(raw/2024/a[.]csv)$'")
    }

    @Test("Download… gets folders whole and files by their exact names, those in one folder together")
    func gets() {
        let top = SnowflakeStageLocation.named(Self.raw)
        let into = URL(fileURLWithPath: "/tmp/out", isDirectory: true)
        let files = [SnowflakeStageFile(path: "b.csv", listedName: "raw/b.csv", size: 1), SnowflakeStageFile(path: "a.csv", listedName: "raw/a.csv", size: 1)]
        let statements = SnowflakeFileStatements.gets(files: files, folders: ["2024/"], in: top, into: into)
        #expect(statements == [
            "GET @SHOP.PUBLIC.RAW/2024/ 'file:///tmp/out/' PARALLEL = 10",
            "GET @SHOP.PUBLIC.RAW 'file:///tmp/out/' PARALLEL = 10 PATTERN = '^(raw/a[.]csv|raw/b[.]csv)$'",
        ])
        #expect(SnowflakeFileStatements.gets(files: [], folders: [], in: top, into: into) == ["GET @SHOP.PUBLIC.RAW 'file:///tmp/out/' PARALLEL = 10"])
    }

    @Test("A statement's local path is found quoted or bare, and replaced by one file's name to ask for its URL")
    func localPaths() {
        let quoted = "PUT 'file:///Users/me/My Files/it''s.csv' @~/x/ AUTO_COMPRESS = TRUE"
        #expect(SnowflakeFileStatements.localPath(in: quoted) == "/Users/me/My Files/it's.csv")
        #expect(SnowflakeFileStatements.replacingLocalPath(in: quoted, with: "it's.csv.gz") == "PUT 'file://it''s.csv.gz' @~/x/ AUTO_COMPRESS = TRUE")
        let bare = "put file:///tmp/data/*.csv @%ORDERS;"
        #expect(SnowflakeFileStatements.localPath(in: bare) == "/tmp/data/*.csv")
        #expect(SnowflakeFileStatements.replacingLocalPath(in: bare, with: "a.csv.gz") == "put file://a.csv.gz @%ORDERS;")
        #expect(SnowflakeFileStatements.localPath(in: "GET @~ 'file://C:\\\\temp\\\\'") == "C:\\temp\\")
        #expect(SnowflakeFileStatements.localPath(in: "LIST @~") == nil)
        #expect(SnowflakeFileStatements.replacingLocalPath(in: "LIST @~", with: "a") == nil)
    }

    @Test("A leading ~ is the person's real home folder")
    func tilde() {
        let home = SnowflakeFileStatements.homeFolder
        #expect(!home.contains("/Library/Containers/"))
        #expect(SnowflakeFileStatements.expandingTilde("~/data/*.csv") == home + "/data/*.csv")
        #expect(SnowflakeFileStatements.expandingTilde("~") == home)
        #expect(SnowflakeFileStatements.expandingTilde("/tmp/~x") == "/tmp/~x")
        #expect(SnowflakeFileStatements.expandingTilde("localhost/tmp/a") == "/tmp/a")
    }

    @Test("Downloaded files keep their folders below the stage's folder, or go by their names alone")
    func relativePaths() {
        let raw = SnowflakeStageLocation(.named(Self.raw), path: "2024/")
        #expect(SnowflakeDownloadNames.relativePath("raw/2024/01/a.csv", below: raw) == "01/a.csv")
        #expect(SnowflakeDownloadNames.relativePath("raw/2024/b.csv", below: raw) == "b.csv")
        #expect(SnowflakeDownloadNames.relativePath("raw/2024/01/a.csv", below: SnowflakeStageLocation.named(Self.raw)) == "2024/01/a.csv")
        #expect(SnowflakeDownloadNames.relativePath("in/2024/01/a.csv", below: SnowflakeStageLocation(.user, path: "in/")) == "2024/01/a.csv")
        #expect(SnowflakeDownloadNames.relativePath("raw/2024/01/a.csv", below: nil) == "a.csv")
        #expect(SnowflakeDownloadNames.relativePath("a.csv", below: nil) == "a.csv")
    }

    @Test("Names from the server are made safe: no parent folders, no leading slash, nothing outside the chosen folder")
    func safeNames() throws {
        #expect(SnowflakeDownloadNames.components("/etc/passwd") == ["etc", "passwd"])
        #expect(SnowflakeDownloadNames.components("a/./b") == ["a", "b"])
        #expect(SnowflakeDownloadNames.components("../a") == nil)
        #expect(SnowflakeDownloadNames.components("a/../../b") == nil)
        #expect(SnowflakeDownloadNames.components("a\0b") == nil)
        #expect(SnowflakeDownloadNames.components("") == nil)
        #expect(SnowflakeDownloadNames.components(String(repeating: "x", count: 256)) == nil)
        let folder = try Help.folder()
        let outside = try Help.folder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: outside)
        }
        let nested = try SnowflakeDownloadNames.destination("01/02/a.csv", in: folder)
        #expect(nested.path.hasPrefix(folder.standardizedFileURL.path + "/01/02/"))
        #expect(FileManager.default.fileExists(atPath: nested.deletingLastPathComponent().path))
        // A folder on the way that's a link to somewhere else is refused.
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: outside)
        #expect(throws: SnowflakeFileTransferFailure.self) { try SnowflakeDownloadNames.destination("link/a.csv", in: folder) }
        #expect(throws: SnowflakeFileTransferFailure.self) { try SnowflakeDownloadNames.destination("../a.csv", in: folder) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }
}
