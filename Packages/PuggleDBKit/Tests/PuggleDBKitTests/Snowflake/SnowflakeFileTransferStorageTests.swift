import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

private typealias Server = SnowflakeScriptedServer
private typealias Help = SnowflakeFileTransferTesting

/// A scripted account whose statements are answered by `reply` (with the statement, its number and the storage's
/// address), a fake storage of one type, and a connection to run PUT and GET on.
private struct Harness {
    let server: SnowflakeScriptedServer
    let storage: SnowflakeFakeStorage
    let session: any SnowflakeSession
    let connection: any SnowflakeConnection
    let folder: URL

    static func start(_ kind: SnowflakeFakeStorage.Kind, access: (any SnowflakeFileAccess)? = nil, secrets: [String: String] = [:],
                      reply: @escaping @Sendable (_ sql: String, _ number: Int, _ base: String) -> Server.Response) async throws -> Harness {
        let storage = try await SnowflakeFakeStorage.start(kind, secrets: secrets)
        let server = try await Server.start()
        let count = LockedValue(0)
        let base = storage.baseURL
        server.on(Server.queryPath) { request in
            let sql = Server.json(request)["sqlText"] as? String ?? ""
            let number = count.withLock { value in
                value += 1
                return value
            }
            return reply(sql, number, base)
        }
        let session = try await SnowflakeConnector(files: access).open(server.profile(), secrets: ConnectionSecrets(password: "pw"))
        let connection = try await session.openSnowflakeConnection(to: "")
        return Harness(server: server, storage: storage, session: session, connection: connection, folder: try Help.folder())
    }

    func stop() async {
        await connection.close()
        await session.disconnect()
        server.stop()
        storage.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    /// Runs a statement, with a job when there's one, and small parts.
    func run(_ sql: String, job: SnowflakeFileTransferJob? = nil, tuning: SnowflakeFileTransferTuning = Harness.tuning) async throws -> [RelationalEvent] {
        try await SnowflakeFileTransferTuning.$current.withValue(tuning) {
            try await SnowflakeFileTransferJob.$current.withValue(job) {
                try await Help.events(connection.run(sql))
            }
        }
    }

    static let tuning = SnowflakeFileTransferTuning(retryDelays: [10, 20])

    /// A file of `count` bytes in the harness's folder.
    func file(_ name: String, _ count: Int, seed: Int = 1) throws -> (URL, Data) {
        let url = folder.appendingPathComponent(name)
        let data = Help.text(count, seed: seed)
        try data.write(to: url)
        return (url, data)
    }

    // MARK: Replies

    static func s3(_ base: String, key: String = "AKID1", secret: String = "secret-1") -> [String: Any] {
        ["locationType": "S3", "location": "puggle-bucket/stages/abc/", "region": "us-west-2", "endPoint": base, "isClientSideEncrypted": true,
         "creds": ["AWS_KEY_ID": key, "AWS_SECRET_KEY": secret, "AWS_TOKEN": "token-" + key]]
    }

    static func azure(_ base: String, token: String = "?sv=2024-01-01&sig=abc%2Bdef") -> [String: Any] {
        ["locationType": "AZURE", "location": "puggle-container/stages/abc/", "storageAccount": "puggleacct", "endPoint": base,
         "isClientSideEncrypted": true, "creds": ["AZURE_SAS_TOKEN": token]]
    }

    static var material: [String: Any] { ["queryStageMasterKey": Help.masterKey, "queryId": "01b2-put", "smkId": 4242] }

    static func upload(_ stage: [String: Any], sources: [String] = ["/tmp/ignored.csv"], encrypted: Bool = true, autoCompress: Bool = true,
                       overwrite: Bool = false, sourceCompression: String = "auto_detect") -> Server.Response {
        var data: [String: Any] = ["command": "UPLOAD", "src_locations": sources, "autoCompress": autoCompress, "sourceCompression": sourceCompression,
                                   "overwrite": overwrite, "parallel": 3, "stageInfo": stage, "queryId": "q-put"]
        if encrypted { data["encryptionMaterial"] = material }
        return Server.success(data)
    }

    static func download(_ stage: [String: Any], sources: [String], encrypted: Bool = true, presigned: [String]? = nil) -> Server.Response {
        var data: [String: Any] = ["command": "DOWNLOAD", "src_locations": sources, "localLocation": "~/Downloads/", "parallel": 2, "stageInfo": stage,
                                   "queryId": "q-get"]
        if encrypted { data["encryptionMaterial"] = sources.map { _ in material } }
        if let presigned { data["presignedUrls"] = presigned }
        return Server.success(data)
    }
}

private func row(_ events: [RelationalEvent], _ index: Int = 0) -> RelationalRow {
    let rows = Help.rows(events)
    return index < rows.count ? rows[index] : []
}

@Suite("Snowflake file transfers: stages' storage", .serialized, .timeLimit(.minutes(2)))
struct SnowflakeFileTransferStorageTests {
    // MARK: S3

    @Test("PUT gzips, encrypts and signs an upload, stores its digest and key with the object, and reports the file's row")
    func s3Upload() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in Harness.upload(Harness.s3(base)) }
        defer { Task { await harness.stop() } }
        let (file, text) = try harness.file("orders.csv", 50_000)
        let progress = LockedValue<[SnowflakeFileTransferProgress]>([])
        let events = try await harness.run("PUT 'file://\(file.path)' @~/in/",
                                           job: SnowflakeFileTransferJob(uploads: [file]) { step in progress.withLock { $0.append(step) } })
        #expect(Help.columns(events) == SnowflakeFileResults.uploadColumns)
        let result = row(events)
        #expect(Array(result.prefix(3)) == ["orders.csv", "orders.csv.gz", "50000"])
        #expect(Array(result.suffix(4)) == ["NONE", "GZIP", "UPLOADED", ""])
        let object = try #require(harness.storage.object("/puggle-bucket/stages/abc/orders.csv.gz"))
        #expect(result[3] == String(object.body.count))
        let key = try #require(object.metadata["x-amz-meta-x-amz-key"])
        let iv = try #require(object.metadata["x-amz-meta-x-amz-iv"])
        #expect(object.metadata["x-amz-meta-x-amz-matdesc"] == #"{"queryId":"01b2-put","smkId":"4242","keySize":"128"}"#)
        let gzipped = try Help.decrypt(object.body, key: key, iv: iv)
        #expect(object.metadata["x-amz-meta-sfc-digest"] == Help.digest(gzipped))
        #expect(try Help.gunzip(gzipped) == text)
        // Every request was signed with the reply's keys, and carried its token; HEAD first, as OVERWRITE is off.
        #expect(harness.storage.badSignatures.value.isEmpty)
        #expect(harness.storage.kept.value.map(\.method) == ["HEAD", "PUT"])
        #expect(harness.storage.kept.value.allSatisfy { $0.headers["x-amz-security-token"] == "token-AKID1" })
        #expect(harness.storage.kept.value.allSatisfy { $0.headers["authorization"]?.contains("/us-west-2/s3/aws4_request") == true })
        // Progress went from preparing to sending to finished.
        let phases = progress.value.map(\.phase)
        #expect(phases.first == .preparing)
        #expect(phases.contains(.sending))
        #expect(progress.value.last?.status == "UPLOADED")
        #expect(progress.value.allSatisfy { $0.file == file.path })
    }

    @Test("A big file goes in parts a few at a time, put together in order, without gzip or encryption when the reply says so")
    func s3Parts() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in
            Harness.upload(Harness.s3(base), encrypted: false, autoCompress: false, overwrite: true)
        }
        defer { Task { await harness.stop() } }
        let (file, text) = try harness.file("big.csv", 10_000)
        let tuning = SnowflakeFileTransferTuning(multipartThreshold: 4000, partSize: 1500, retryDelays: [10])
        let events = try await harness.run("PUT 'file://\(file.path)' @~", job: SnowflakeFileTransferJob(uploads: [file]), tuning: tuning)
        #expect(row(events) == ["big.csv", "big.csv", "10000", "10000", "NONE", "NONE", "UPLOADED", ""])
        let object = try #require(harness.storage.object("/puggle-bucket/stages/abc/big.csv"))
        #expect(object.body == text)
        #expect(object.metadata["x-amz-meta-sfc-digest"] == Help.digest(text))
        #expect(object.metadata["x-amz-meta-x-amz-key"] == nil)
        let posts = harness.storage.requests("POST")
        #expect(posts.count == 2)
        #expect(posts.first?.query["uploads"] == "")
        #expect(harness.storage.requests("PUT").count == 7)
        #expect(harness.storage.requests("PUT").allSatisfy { $0.query["uploadId"] == posts.last?.query["uploadId"] })
        // OVERWRITE needs no look first.
        #expect(harness.storage.requests("HEAD").isEmpty)
        #expect(harness.storage.badSignatures.value.isEmpty)
    }

    @Test("Without OVERWRITE a file the stage has is skipped, saying whether it's the same; with it, it's replaced")
    func s3Skips() async throws {
        let overwrite = LockedValue(false)
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in
            Harness.upload(Harness.s3(base), encrypted: false, autoCompress: false, overwrite: overwrite.value)
        }
        defer { Task { await harness.stop() } }
        let (file, text) = try harness.file("same.csv", 2000)
        let (other, _) = try harness.file("other.csv", 2000, seed: 2)
        harness.storage.put("/puggle-bucket/stages/abc/same.csv", text, metadata: ["x-amz-meta-sfc-digest": Help.digest(text)])
        harness.storage.put("/puggle-bucket/stages/abc/other.csv", Data("old".utf8), metadata: ["x-amz-meta-sfc-digest": Help.digest(Data("old".utf8))])
        let same = try await harness.run("PUT 'file://\(file.path)' @~", job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(row(same)[6] == "SKIPPED")
        #expect(row(same)[7] == "Skipped: the stage already has “same.csv”, with the same contents.")
        #expect(row(same)[3] == "0")
        let changed = try await harness.run("PUT 'file://\(other.path)' @~", job: SnowflakeFileTransferJob(uploads: [other]))
        #expect(row(changed)[6] == "SKIPPED")
        #expect(row(changed)[7] == "Skipped: the stage already has a file named “other.csv”. PUT with OVERWRITE = TRUE replaces it.")
        #expect(harness.storage.object("/puggle-bucket/stages/abc/other.csv")?.body == Data("old".utf8))
        overwrite.set(true)
        let replaced = try await harness.run("PUT 'file://\(other.path)' @~ OVERWRITE = TRUE", job: SnowflakeFileTransferJob(uploads: [other]))
        #expect(row(replaced)[6] == "UPLOADED")
        #expect(harness.storage.object("/puggle-bucket/stages/abc/other.csv")?.body.count == 2000)
    }

    @Test("Credentials that ran out are renewed by sending the PUT again, and the upload goes on with the new ones")
    func s3Renewal() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1", "AKID2": "secret-2"]) { _, number, base in
            Harness.upload(number == 1 ? Harness.s3(base) : Harness.s3(base, key: "AKID2", secret: "secret-2"))
        }
        defer { Task { await harness.stop() } }
        let refused = LockedValue(false)
        harness.storage.intercept { request in
            guard request.method == "PUT", !refused.value else { return nil }
            refused.set(true)
            return TestHTTPServer.Response(status: 400, body: Data("<Error><Code>ExpiredToken</Code><Message>The provided token has expired.</Message></Error>".utf8))
        }
        let (file, _) = try harness.file("orders.csv", 3000)
        let sql = "PUT 'file://\(file.path)' @~"
        let events = try await harness.run(sql, job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(row(events)[6] == "UPLOADED")
        #expect(harness.server.statements == [sql, sql])
        let puts = harness.storage.requests("PUT")
        #expect(puts.count == 2)
        #expect(puts.last?.headers["authorization"]?.contains("Credential=AKID2/") == true)
        #expect(harness.storage.badSignatures.value.isEmpty)
    }

    @Test("GET reads a file by ranges, decrypts it, checks its digest and saves it by its name; another's digest that doesn't match isn't saved")
    func s3Download() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in
            Harness.download(Harness.s3(base), sources: ["data/report.csv.gz", "data/bad.csv"])
        }
        defer { Task { await harness.stop() } }
        let plain = Help.text(5000)
        let (sealed, encryption) = try Help.encrypt(plain)
        harness.storage.put("/puggle-bucket/stages/abc/data/report.csv.gz", sealed, metadata: [
            "x-amz-meta-x-amz-key": encryption.key, "x-amz-meta-x-amz-iv": encryption.iv, "x-amz-meta-x-amz-matdesc": encryption.materialDescription,
            "x-amz-meta-sfc-digest": Help.digest(plain),
        ])
        let (badSealed, badEncryption) = try Help.encrypt(Data("abc".utf8))
        harness.storage.put("/puggle-bucket/stages/abc/data/bad.csv", badSealed, metadata: [
            "x-amz-meta-x-amz-key": badEncryption.key, "x-amz-meta-x-amz-iv": badEncryption.iv, "x-amz-meta-sfc-digest": Help.digest(Data("xyz".utf8)),
        ])
        let tuning = SnowflakeFileTransferTuning(downloadPartSize: 1000, retryDelays: [10])
        let events = try await harness.run("GET @~/data/ 'file:///tmp/'", job: SnowflakeFileTransferJob(downloadFolder: harness.folder), tuning: tuning)
        #expect(Help.columns(events) == SnowflakeFileResults.downloadColumns)
        #expect(row(events, 0) == ["report.csv.gz", "5000", "DOWNLOADED", ""])
        #expect(row(events, 1)[2] == "ERROR")
        #expect(row(events, 1)[3].map { $0.contains("digest doesn’t match") } == true)
        #expect(try Data(contentsOf: harness.folder.appendingPathComponent("report.csv.gz")) == plain)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.folder.path) == ["report.csv.gz"])
        let gets = harness.storage.requests("GET").filter { $0.path.hasSuffix("report.csv.gz") }
        #expect(gets.count == Int((Int64(sealed.count) + 999) / 1000))
        #expect(gets.allSatisfy { $0.query["response-content-encoding"] == "identity" && $0.headers["range"] != nil })
        #expect(harness.storage.badSignatures.value.isEmpty)
    }

    // MARK: AZURE

    @Test("AZURE: the SAS token goes on every request, the blob keeps its digest and encryption data, and big files go as blocks")
    func azureUpload() async throws {
        let harness = try await Harness.start(.azure) { _, _, base in Harness.upload(Harness.azure(base)) }
        defer { Task { await harness.stop() } }
        let (small, smallText) = try harness.file("small.csv", 3000)
        let (big, bigText) = try harness.file("big.json", 200_000, seed: 3)
        let tuning = SnowflakeFileTransferTuning(multipartThreshold: 4000, partSize: 8000, retryDelays: [10])
        let first = try await harness.run("PUT 'file://\(small.path)' @~", job: SnowflakeFileTransferJob(uploads: [small]), tuning: tuning)
        #expect(row(first)[6] == "UPLOADED")
        let second = try await harness.run("PUT 'file://\(big.path)' @~", job: SnowflakeFileTransferJob(uploads: [big]), tuning: tuning)
        #expect(row(second)[6] == "UPLOADED")
        for (name, text) in [("small.csv.gz", smallText), ("big.json.gz", bigText)] {
            let object = try #require(harness.storage.object("/puggle-container/stages/abc/" + name))
            let data = try #require(object.metadata["x-ms-meta-encryptiondata"])
            let encryption = try #require(SnowflakeFileEncryption.metadata(encryptionData: data, materialDescription: object.metadata["x-ms-meta-matdesc"]))
            #expect(encryption.materialDescription.contains("\"smkId\":\"4242\""))
            let gzipped = try Help.decrypt(object.body, key: encryption.key, iv: encryption.iv)
            #expect(object.metadata["x-ms-meta-sfcdigest"] == Help.digest(gzipped))
            #expect(try Help.gunzip(gzipped) == text)
        }
        let requests = harness.storage.kept.value
        #expect(requests.allSatisfy { $0.query["sig"] == "abc+def" && $0.query["sv"] == "2024-01-01" })
        let blocks = requests.filter { $0.query["comp"] == "block" }
        #expect(blocks.count > 1)
        #expect(Set(blocks.compactMap { $0.query["blockid"]?.count }).count == 1)
        #expect(requests.filter { $0.query["comp"] == "blocklist" }.count == 1)
    }

    @Test("AZURE: a SAS token that ran out is renewed, and GET reads by ranges")
    func azureRenewalAndDownload() async throws {
        let harness = try await Harness.start(.azure) { sql, number, base in
            sql.hasPrefix("GET") ? Harness.download(Harness.azure(base), sources: ["in/a.csv"], encrypted: false)
                : Harness.upload(Harness.azure(base, token: number == 1 ? "sig=old" : "sig=new"), encrypted: false)
        }
        defer { Task { await harness.stop() } }
        harness.storage.intercept { request in
            request.query["sig"] == "old" ? TestHTTPServer.Response(status: 403, headers: ["x-ms-error-code": "AuthenticationFailed"]) : nil
        }
        let (file, text) = try harness.file("a.csv", 2500)
        let sql = "PUT 'file://\(file.path)' @~/in/"
        let events = try await harness.run(sql, job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(row(events)[6] == "UPLOADED")
        #expect(harness.server.statements == [sql, sql])
        harness.storage.put("/puggle-container/stages/abc/in/a.csv", text, metadata: ["x-ms-meta-sfcdigest": Help.digest(text)])
        let tuning = SnowflakeFileTransferTuning(downloadPartSize: 1000, retryDelays: [10])
        let got = try await harness.run("GET @~/in/ 'file:///tmp/'", job: SnowflakeFileTransferJob(downloadFolder: harness.folder), tuning: tuning)
        #expect(row(got) == ["a.csv", "2500", "DOWNLOADED", ""])
        #expect(try Data(contentsOf: harness.folder.appendingPathComponent("a.csv")) == text)
        #expect(harness.storage.requests("GET").count == 3)
    }

    // MARK: GCS

    @Test("GCS with presigned URLs: each file's URL is asked for by its name, and a file that's there is kept")
    func gcsPresigned() async throws {
        let harness = try await Harness.start(.gcs) { sql, _, base in
            // As the stand-in does: a URL for the file the statement names.
            let named = SnowflakeFileStatements.localPath(in: sql) ?? ""
            let name = named.split(separator: "/").last.map(String.init) ?? named
            let signed = "X-Goog-SignedHeaders=host%3Bx-goog-if-generation-match%3Bx-goog-meta-sfc-digest"
            return Harness.upload(["locationType": "GCS", "location": "stages/abc/", "creds": [String: String](),
                                   "presignedUrl": base + "/puggle-bucket/stages/abc/" + name + "?" + signed], encrypted: false)
        }
        defer { Task { await harness.stop() } }
        let (file, text) = try harness.file("orders.csv", 4000)
        let sql = "PUT 'file://\(file.path)' @~"
        let first = try await harness.run(sql, job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(row(first)[1] == "orders.csv.gz")
        #expect(row(first)[6] == "UPLOADED")
        // The reply's URL was for orders.csv, so the PUT went again for orders.csv.gz alone.
        #expect(harness.server.statements == [sql, "PUT file://orders.csv.gz @~"])
        let object = try #require(harness.storage.object("/puggle-bucket/stages/abc/orders.csv.gz"))
        #expect(try Help.gunzip(object.body) == text)
        #expect(object.metadata["x-goog-meta-sfc-digest"] == Help.digest(object.body))
        #expect(harness.storage.requests("PUT").first?.headers["x-goog-if-generation-match"] == "0")
        #expect(harness.storage.requests("HEAD").isEmpty)
        let again = try await harness.run(sql, job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(row(again)[6] == "SKIPPED")
        #expect(row(again)[7] == "Skipped: the stage already has a file named “orders.csv.gz”. PUT with OVERWRITE = TRUE replaces it.")
    }

    @Test("GCS with an access token: requests carry it to the address the reply names; without one, nothing is sent")
    func gcsToken() async throws {
        let withAddress = LockedValue(true)
        let harness = try await Harness.start(.gcs) { sql, _, base in
            var stage: [String: Any] = ["locationType": "GCS", "location": "puggle-bucket/stages/abc/", "creds": ["GCS_ACCESS_TOKEN": "gcs-token"]]
            if withAddress.value { stage["endPoint"] = base }
            return sql.hasPrefix("GET") ? Harness.download(stage, sources: ["a.csv.gz"], encrypted: false) : Harness.upload(stage, encrypted: false)
        }
        defer { Task { await harness.stop() } }
        let (file, _) = try harness.file("a.csv", 1000)
        let events = try await harness.run("PUT 'file://\(file.path)' @~", job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(row(events)[6] == "UPLOADED")
        #expect(harness.storage.kept.value.map(\.method) == ["HEAD", "PUT"])
        #expect(harness.storage.kept.value.allSatisfy { $0.headers["authorization"] == "Bearer gcs-token" })
        let got = try await harness.run("GET @~ 'file:///tmp/'", job: SnowflakeFileTransferJob(downloadFolder: harness.folder))
        #expect(row(got)[2] == "DOWNLOADED")
        withAddress.set(false)
        let before = harness.storage.kept.value.count
        let refused = try await harness.run("PUT 'file://\(file.path)' @~", job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(Help.errors(refused) == ["Snowflake didn’t send the address of this stage’s cloud storage, so PuggleDB can’t reach it."])
        #expect(Help.rows(refused).isEmpty)
        #expect(harness.storage.kept.value.count == before)
    }

    @Test("GCS GET with presigned URLs reads each file from its own URL")
    func gcsPresignedDownload() async throws {
        let harness = try await Harness.start(.gcs) { _, _, base in
            Harness.download(["locationType": "GCS", "location": "stages/abc/", "creds": [String: String]()], sources: ["x/a.csv", "x/b.csv"],
                             encrypted: false, presigned: [base + "/b/a.csv?X-Goog-Signature=1", base + "/b/b.csv?X-Goog-Signature=2"])
        }
        defer { Task { await harness.stop() } }
        harness.storage.put("/b/a.csv", Data("aaa".utf8))
        harness.storage.put("/b/b.csv", Data("bbbb".utf8), metadata: ["x-goog-meta-sfc-digest": Help.digest(Data("bbbb".utf8))])
        let events = try await harness.run("GET @~/x/ 'file:///tmp/'", job: SnowflakeFileTransferJob(downloadFolder: harness.folder))
        #expect(Help.rows(events) == [["a.csv", "3", "DOWNLOADED", ""], ["b.csv", "4", "DOWNLOADED", ""]])
        #expect(try String(contentsOf: harness.folder.appendingPathComponent("b.csv"), encoding: .utf8) == "bbbb")
    }

    // MARK: Upload Files… and Download…

    @Test("Upload Files… sends a PUT for each file, reports progress and gathers their rows; Download… keeps the stage's folders")
    func transfersAPI() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { sql, _, base in
            sql.hasPrefix("GET") ? Harness.download(Harness.s3(base), sources: ["raw/2024/01/a.csv", "raw/2024/b.csv"], encrypted: false)
                : Harness.upload(Harness.s3(base), encrypted: false)
        }
        defer { Task { await harness.stop() } }
        let (one, _) = try harness.file("one.csv", 1000)
        let (two, _) = try harness.file("two.csv", 1000, seed: 2)
        let raw = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "RAW")
        let folder = SnowflakeStageLocation(.named(raw), path: "2024/")
        let progress = LockedValue<[SnowflakeFileTransferProgress]>([])
        let report = await SnowflakeFileTransferTuning.$current.withValue(Harness.tuning) {
            await SnowflakeFileTransfers.upload([SnowflakeFileUpload(file: one, folder: folder), SnowflakeFileUpload(file: two, folder: folder)],
                                                on: harness.connection) { step in progress.withLock { $0.append(step) } }
        }
        #expect(report.count(of: "UPLOADED") == 2)
        #expect(report.errors.isEmpty)
        #expect(harness.server.statements == [
            SnowflakeFileStatements.put(one, into: folder), SnowflakeFileStatements.put(two, into: folder),
        ])
        #expect(Set(progress.value.filter { $0.phase == .finished }.map(\.file)) == [one.path, two.path])
        harness.storage.put("/puggle-bucket/stages/abc/raw/2024/01/a.csv", Data("a".utf8))
        harness.storage.put("/puggle-bucket/stages/abc/raw/2024/b.csv", Data("bb".utf8))
        let downloads = harness.folder.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let got = await SnowflakeFileTransfers.download(files: [], folders: [], from: folder, into: downloads, on: harness.connection) { _ in }
        #expect(got.rows == [["01/a.csv", "1", "DOWNLOADED", ""], ["b.csv", "2", "DOWNLOADED", ""]])
        #expect(try String(contentsOf: downloads.appendingPathComponent("01/a.csv"), encoding: .utf8) == "a")
        #expect(harness.server.statements.last == "GET @SHOP.PUBLIC.RAW/2024/ 'file://\(downloads.path)/' PARALLEL = 10")
    }

    @Test("A PUT that fails as a whole stops Upload Files…, and the files after it say so")
    func transfersStop() async throws {
        let harness = try await Harness.start(.s3) { _, _, _ in Server.failure("002003", "Stage 'SHOP.PUBLIC.GONE' does not exist or not authorized.") }
        defer { Task { await harness.stop() } }
        let (one, _) = try harness.file("one.csv", 10)
        let (two, _) = try harness.file("two.csv", 10)
        let gone = SnowflakeStageLocation.named(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "GONE"))
        let report = await SnowflakeFileTransfers.upload([SnowflakeFileUpload(file: one, folder: gone), SnowflakeFileUpload(file: two, folder: gone)],
                                                         on: harness.connection) { _ in }
        #expect(report.errors == ["Stage 'SHOP.PUBLIC.GONE' does not exist or not authorized."])
        #expect(report.count(of: "ERROR") == 2)
        #expect(report.rows.last?.last == "Not uploaded: PuggleDB stopped at the error before it.")
        #expect(!report.wasStopped)
        #expect(harness.server.statements.count == 1)
    }

    @Test("Stopping Upload Files… keeps the rows of the files done, and the file under way and those after it say they weren't uploaded")
    func transfersStopped() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in Harness.upload(Harness.s3(base), encrypted: false) }
        defer { Task { await harness.stop() } }
        let (one, _) = try harness.file("one.csv", 100)
        let (two, _) = try harness.file("two.csv", 100, seed: 2)
        let (three, _) = try harness.file("three.csv", 100, seed: 3)
        let folder = SnowflakeStageLocation(.user)
        let handle = LockedValue<Task<SnowflakeFileTransferReport, Never>?>(nil)
        let wanted = LockedValue(false)
        let running = Task {
            await SnowflakeFileTransferTuning.$current.withValue(Harness.tuning) {
                await SnowflakeFileTransfers.upload([one, two, three].map { SnowflakeFileUpload(file: $0, folder: folder) }, on: harness.connection) { step in
                    // Stop as the second file starts.
                    guard step.file == two.path, step.phase != .finished, !wanted.value else { return }
                    wanted.set(true)
                    handle.value?.cancel()
                }
            }
        }
        handle.set(running)
        if wanted.value { running.cancel() }
        let report = await running.value
        #expect(report.wasStopped)
        #expect(report.errors.isEmpty)
        #expect(report.rows.map { [$0[0], $0[6], $0[7]] } == [
            ["one.csv", "UPLOADED", ""], ["two.csv", "ERROR", SnowflakeFileTransfers.stoppedPartWay],
            ["three.csv", "ERROR", SnowflakeFileTransfers.notUploadedStopped],
        ])
        #expect(harness.server.statements.count == 2)
    }

    @Test("Stopping Download… keeps the rows of the files done, from their progress, and leaves no part of a file behind")
    func downloadStopped() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in
            Harness.download(Harness.s3(base), sources: ["raw/a.csv", "raw/b.csv"], encrypted: false)
        }
        defer { Task { await harness.stop() } }
        harness.storage.put("/puggle-bucket/stages/abc/raw/a.csv", Data("a".utf8))
        harness.storage.put("/puggle-bucket/stages/abc/raw/b.csv", Data("bb".utf8))
        let downloads = harness.folder.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let raw = SnowflakeStageLocation(.user, path: "raw/")
        let handle = LockedValue<Task<SnowflakeFileTransferReport, Never>?>(nil)
        let wanted = LockedValue(false)
        let running = Task {
            await SnowflakeFileTransfers.download(files: [], folders: [], from: raw, into: downloads, on: harness.connection) { step in
                // Stop once the first file is saved.
                guard step.phase == .finished, step.status == "DOWNLOADED", !wanted.value else { return }
                wanted.set(true)
                handle.value?.cancel()
            }
        }
        handle.set(running)
        if wanted.value { running.cancel() }
        let report = await running.value
        #expect(report.wasStopped)
        let rows = report.rows.map { [$0[0], $0[2]] }
        #expect(rows.contains(["a.csv", "DOWNLOADED"]) || rows.contains(["b.csv", "DOWNLOADED"]))
        #expect(report.rows.allSatisfy { $0[2] == "DOWNLOADED" || $0[3] == SnowflakeFileTransfers.stoppedPartWay })
        // The GET under way winds down after the stop, discarding what it had of a file.
        var left: [String] = []
        for _ in 0..<40 {
            left = (try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? []
            if left.allSatisfy({ !$0.hasSuffix(".part") }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(left.allSatisfy { !$0.hasSuffix(".part") })
        #expect(report.rows.filter { $0[2] == "DOWNLOADED" }.allSatisfy { left.contains($0[0] ?? "") })
    }
}

@Suite("Snowflake file transfers: refusals and the person's files", .serialized, .timeLimit(.minutes(2)))
struct SnowflakeFileTransferRefusalTests {
    @Test("A stage of the LOCAL_FS type is refused before anything is asked or moved")
    func localFS() async throws {
        let access = SnowflakeScriptedFileAccess(files: [URL(fileURLWithPath: "/etc/hosts")])
        let harness = try await Harness.start(.s3, access: access) { _, _, _ in
            Harness.upload(["locationType": "LOCAL_FS", "location": "/var/lib/stage/", "creds": [String: String]()], sources: ["/etc/hosts"], encrypted: false)
        }
        defer { Task { await harness.stop() } }
        let events = try await harness.run("PUT file:///etc/hosts @~")
        #expect(Help.errors(events).first?.contains("LOCAL_FS") == true)
        #expect(Help.rows(events).isEmpty)
        #expect(access.asked.value.isEmpty)
        #expect(harness.storage.kept.value.isEmpty)
    }

    @Test("Plain HTTP goes only to this Mac: another host's address is refused, and so is a presigned URL to one")
    func plainHTTP() async throws {
        let harness = try await Harness.start(.gcs) { sql, _, _ in
            sql.hasPrefix("GET") ? Harness.download(["locationType": "GCS", "location": "b/", "creds": [String: String]()], sources: ["a.csv"],
                                                    encrypted: false, presigned: ["http://192.0.2.10/b/a.csv?sig=1"])
                : Harness.upload(Harness.s3("http://192.0.2.10:9000"), encrypted: false)
        }
        defer { Task { await harness.stop() } }
        let (file, _) = try harness.file("a.csv", 10)
        let put = try await harness.run("PUT 'file://\(file.path)' @~", job: SnowflakeFileTransferJob(uploads: [file]))
        #expect(Help.errors(put).first?.contains("isn’t HTTPS") == true)
        let get = try await harness.run("GET @~ 'file:///tmp/'", job: SnowflakeFileTransferJob(downloadFolder: harness.folder))
        #expect(row(get)[2] == "ERROR")
        #expect(row(get)[3].map { $0.contains("isn’t HTTPS") } == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.folder.path).filter { !$0.hasSuffix(".csv") }.isEmpty)
    }

    @Test("A console's PUT and GET ask the person, with the statement's paths; cancelling cancels the run; with nobody to ask they fail")
    func console() async throws {
        let folder = try Help.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chosen = folder.appendingPathComponent("chosen.csv")
        try Help.text(100).write(to: chosen)
        let access = SnowflakeScriptedFileAccess(files: [chosen], folder: folder)
        let harness = try await Harness.start(.s3, access: access, secrets: ["AKID1": "secret-1"]) { sql, _, base in
            sql.hasPrefix("GET") ? Harness.download(Harness.s3(base), sources: [], encrypted: false)
                : Harness.upload(Harness.s3(base), sources: ["~/data/*.csv"], encrypted: false)
        }
        defer { Task { await harness.stop() } }
        let put = try await harness.run("PUT file://~/data/*.csv @~")
        #expect(row(put)[0] == "chosen.csv")
        #expect(row(put)[6] == "UPLOADED")
        #expect(access.asked.value == ["upload " + SnowflakeFileStatements.homeFolder + "/data/*.csv"])
        // GET with no files asks nothing.
        let get = try await harness.run("GET @~/nothing/ file://~/Downloads/")
        #expect(Help.rows(get).isEmpty)
        #expect(access.asked.value.count == 1)
        let cancelling = try await Harness.start(.s3, access: SnowflakeScriptedFileAccess()) { _, _, base in Harness.upload(Harness.s3(base), encrypted: false) }
        defer { Task { await cancelling.stop() } }
        await #expect(throws: CancellationError.self) { _ = try await cancelling.run("PUT file:///tmp/x.csv @~") }
        let nobody = try await Harness.start(.s3) { _, _, base in Harness.upload(Harness.s3(base), encrypted: false) }
        defer { Task { await nobody.stop() } }
        let refused = try await nobody.run("PUT file:///tmp/x.csv @~")
        #expect(Help.errors(refused) == ["PUT uploads files the person using PuggleDB chooses, and there’s nobody to ask here."])
    }

    @Test("A folder, or a file compressed in a way Snowflake can't load, gets an ERROR row while the other files go")
    func badFiles() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in Harness.upload(Harness.s3(base), encrypted: false) }
        defer { Task { await harness.stop() } }
        let (good, _) = try harness.file("good.csv", 100)
        let xz = harness.folder.appendingPathComponent("packed.xz")
        try Data([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00, 1, 2, 3]).write(to: xz)
        let sub = harness.folder.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let events = try await harness.run("PUT file:///x/* @~", job: SnowflakeFileTransferJob(uploads: [good, xz, sub]))
        let rows = Help.rows(events)
        #expect(rows.map { $0[6] } == ["UPLOADED", "ERROR", "ERROR"])
        #expect(rows[1][7]?.contains("XZ") == true)
        #expect(rows[2][7] == "“sub” is a folder; PUT uploads files.")
        #expect(harness.storage.object("/puggle-bucket/stages/abc/good.csv.gz") != nil)
    }

    @Test("Names from the server that would leave the chosen folder aren't saved, and two files of one name keep the first")
    func unsafeNames() async throws {
        let harness = try await Harness.start(.s3, secrets: ["AKID1": "secret-1"]) { _, _, base in
            Harness.download(Harness.s3(base), sources: ["x/a.csv", "y/a.csv", ".."], encrypted: false)
        }
        defer { Task { await harness.stop() } }
        harness.storage.put("/puggle-bucket/stages/abc/x/a.csv", Data("x".utf8))
        harness.storage.put("/puggle-bucket/stages/abc/y/a.csv", Data("y".utf8))
        let events = try await harness.run("GET @~ 'file:///tmp/'", job: SnowflakeFileTransferJob(downloadFolder: harness.folder))
        let rows = Help.rows(events)
        #expect(rows.map { $0[2] } == ["DOWNLOADED", "ERROR", "ERROR"])
        #expect(rows[1][3] == "Not downloaded: another file of this GET is saved as “a.csv”.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: harness.folder.path) == ["a.csv"])
        #expect(try String(contentsOf: harness.folder.appendingPathComponent("a.csv"), encoding: .utf8) == "x")
    }
}
