import Compression
import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// A stage's cloud storage on 127.0.0.1 for unit tests, of the S3, AZURE or GCS type: objects kept in memory with their
/// metadata, files sent whole or in parts (S3's multipart uploads, AZURE's blocks), read whole or by range, and every
/// request kept. S3 requests have their signatures checked with the keys the test gave. `override` answers chosen
/// requests in place of the store (a token that ran out, a failure).
final class SnowflakeFakeStorage: Sendable {
    enum Kind: Sendable {
        case s3
        case azure
        case gcs
    }

    struct Object: Sendable {
        var body: Data
        /// Metadata headers, by lowercase name.
        var metadata: [String: String]
    }

    typealias Request = TestHTTPServer.Request
    typealias Response = TestHTTPServer.Response

    let kind: Kind
    let server: TestHTTPServer
    let objects: LockedValue<[String: Object]>
    let kept: LockedValue<[Request]>
    /// Answers a request in place of the store when it gives a response.
    private let override: LockedValue<(@Sendable (Request) -> Response?)?>
    /// S3's secret keys, by key ID, for checking signatures.
    let secrets: LockedValue<[String: String]>
    /// Requests whose signature didn't check out.
    let badSignatures: LockedValue<[String]>

    private init(kind: Kind, server: TestHTTPServer, objects: LockedValue<[String: Object]>, kept: LockedValue<[Request]>,
                 override: LockedValue<(@Sendable (Request) -> Response?)?>, secrets: LockedValue<[String: String]>, badSignatures: LockedValue<[String]>) {
        self.kind = kind
        self.server = server
        self.objects = objects
        self.kept = kept
        self.override = override
        self.secrets = secrets
        self.badSignatures = badSignatures
    }

    static func start(_ kind: Kind, secrets: [String: String] = [:]) async throws -> SnowflakeFakeStorage {
        let objects = LockedValue<[String: Object]>([:])
        let kept = LockedValue<[Request]>([])
        let keys = LockedValue(secrets)
        let override = LockedValue<(@Sendable (Request) -> Response?)?>(nil)
        let bad = LockedValue<[String]>([])
        let parts = LockedValue<[String: [Int: Data]]>([:])
        let uploads = LockedValue<[String: [String: String]]>([:])
        let server = try await TestHTTPServer.start { request in
            kept.withLock { $0.append(request) }
            if kind == .s3, let problem = verifySignature(request, secrets: keys.value) { bad.withLock { $0.append(problem) } }
            if let response = override.value?(request) { return response }
            return handle(request, kind: kind, objects: objects, parts: parts, uploads: uploads)
        }
        return SnowflakeFakeStorage(kind: kind, server: server, objects: objects, kept: kept, override: override, secrets: keys, badSignatures: bad)
    }

    /// Answers requests `answer` returns a response for, in place of the store; nil stops.
    func intercept(_ answer: (@Sendable (Request) -> Response?)?) {
        override.set(answer)
    }

    func stop() {
        server.stop()
    }

    var baseURL: String { server.baseURL }

    /// The requests so far with `method`.
    func requests(_ method: String) -> [Request] {
        kept.value.filter { $0.method == method }
    }

    func object(_ path: String) -> Object? {
        objects.value[path]
    }

    func put(_ path: String, _ body: Data, metadata: [String: String] = [:]) {
        objects.withLock { $0[path] = Object(body: body, metadata: metadata) }
    }

    // MARK: The store

    private static func metadataPrefix(_ kind: Kind) -> String {
        switch kind {
        case .s3: "x-amz-meta-"
        case .azure: "x-ms-meta-"
        case .gcs: "x-goog-meta-"
        }
    }

    private static func handle(_ request: Request, kind: Kind, objects: LockedValue<[String: Object]>, parts: LockedValue<[String: [Int: Data]]>,
                               uploads: LockedValue<[String: [String: String]]>) -> Response {
        let path = request.path
        let prefix = metadataPrefix(kind)
        let metadata = request.headers.filter { $0.key.hasPrefix(prefix) }
        switch request.method {
        case "HEAD":
            guard let object = objects.value[path] else { return Response(status: 404) }
            return Response(status: 200, headers: object.metadata)
        case "GET":
            guard let object = objects.value[path] else { return Response(status: 404) }
            if let range = request.headers["range"], let bounds = Self.range(range, size: object.body.count) {
                guard let bounds else { return Response(status: 416) }
                var headers = object.metadata
                headers["Content-Range"] = "bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(object.body.count)"
                return Response(status: 206, headers: headers, body: object.body.subdata(in: bounds))
            }
            return Response(status: 200, headers: object.metadata, body: object.body)
        case "PUT" where kind == .s3 && request.query["uploadId"] != nil:
            let number = Int(request.query["partNumber"] ?? "") ?? 0
            parts.withLock { $0[request.query["uploadId"] ?? "", default: [:]][number] = request.body }
            return Response(status: 200, headers: ["ETag": "\"etag-\(number)\""])
        case "POST" where kind == .s3 && request.query["uploads"] != nil:
            let id = "upload-\(UUID().uuidString.prefix(8))"
            uploads.withLock { $0[id] = metadata }
            return Response(status: 200, body: Data("<InitiateMultipartUploadResult><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>".utf8))
        case "POST" where kind == .s3 && request.query["uploadId"] != nil:
            let id = request.query["uploadId"] ?? ""
            let xml = String(decoding: request.body, as: UTF8.self)
            let numbers = xml.components(separatedBy: "<PartNumber>").dropFirst().compactMap { Int($0.components(separatedBy: "</PartNumber>")[0]) }
            let stored = parts.value[id] ?? [:]
            guard numbers == Array(1...max(1, stored.count)), numbers.count == stored.count else {
                return Response(status: 200, body: Data("<Error><Code>InvalidPart</Code><Message>Parts don't match.</Message></Error>".utf8))
            }
            let body = numbers.reduce(into: Data()) { $0.append(stored[$1] ?? Data()) }
            objects.withLock { $0[path] = Object(body: body, metadata: uploads.value[id] ?? [:]) }
            return Response(status: 200, body: Data("<CompleteMultipartUploadResult><ETag>\"whole\"</ETag></CompleteMultipartUploadResult>".utf8))
        case "DELETE" where kind == .s3:
            parts.withLock { _ = $0.removeValue(forKey: request.query["uploadId"] ?? "") }
            return Response(status: 204)
        case "PUT" where kind == .azure && request.query["comp"] == "block":
            parts.withLock { $0[path + "#" + (request.query["blockid"] ?? ""), default: [:]][0] = request.body }
            return Response(status: 201)
        case "PUT" where kind == .azure && request.query["comp"] == "blocklist":
            let xml = String(decoding: request.body, as: UTF8.self)
            let ids = xml.components(separatedBy: "<Latest>").dropFirst().map { $0.components(separatedBy: "</Latest>")[0] }
            var assembled = Data()
            for id in ids {
                guard let block = parts.value[path + "#" + id]?[0] else { return Response(status: 400, headers: ["x-ms-error-code": "InvalidBlockList"]) }
                assembled.append(block)
            }
            guard request.headers["x-ms-blob-content-md5"] == Data(Insecure.MD5.hash(data: assembled)).base64EncodedString() else {
                return Response(status: 400, headers: ["x-ms-error-code": "Md5Mismatch"])
            }
            let body = assembled
            objects.withLock { $0[path] = Object(body: body, metadata: metadata) }
            return Response(status: 201)
        case "PUT":
            if kind == .azure, request.headers["x-ms-blob-type"] != "BlockBlob" { return Response(status: 400) }
            if kind == .gcs, request.headers["x-goog-if-generation-match"] == "0", objects.value[path] != nil { return Response(status: 412) }
            objects.withLock { $0[path] = Object(body: request.body, metadata: metadata) }
            return Response(status: kind == .azure ? 201 : 200)
        default:
            return Response(status: 405)
        }
    }

    /// A `Range` header's bytes in a body of `size`: nil when it isn't one; .some(nil) when it can't be met.
    private static func range(_ header: String, size: Int) -> Range<Int>?? {
        guard header.hasPrefix("bytes="), let dash = header.firstIndex(of: "-") else { return nil }
        guard let start = Int(header[header.index(header.startIndex, offsetBy: 6)..<dash]),
              let end = Int(header[header.index(after: dash)...]) else { return nil }
        guard start < size else { return .some(nil) }
        return .some(start..<min(end + 1, size))
    }

    /// Why an S3 request's signature doesn't check out, or nil when it does.
    static func verifySignature(_ request: Request, secrets: [String: String]) -> String? {
        guard let authorization = request.headers["authorization"] else { return "\(request.method) \(request.path): no signature" }
        var fields: [String: String] = [:]
        for part in authorization.dropFirst(AWSSignatureV4.algorithm.count).split(separator: ",") {
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
        }
        guard let credential = fields["Credential"]?.split(separator: "/"), credential.count == 5, let secret = secrets[String(credential[0])] else {
            return "\(request.method) \(request.path): unknown key"
        }
        let signed = (fields["SignedHeaders"] ?? "").split(separator: ";").map(String.init)
        guard signed.contains("host"), signed.contains("x-amz-date"), signed.contains("x-amz-content-sha256") else {
            return "\(request.method) \(request.path): headers not signed"
        }
        let headers = signed.map { ($0, request.headers[$0] ?? "") }
        let hash = SHA256.hash(data: request.body).map { String(format: "%02x", $0) }.joined()
        guard request.headers["x-amz-content-sha256"] == hash else { return "\(request.method) \(request.path): body hash" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        guard let date = formatter.date(from: request.headers["x-amz-date"] ?? "") else { return "\(request.method) \(request.path): no date" }
        let signing = AWSSignatureV4.Request(method: request.method, path: request.path, query: request.query.map { ($0.key, $0.value) },
                                             headers: headers, body: [UInt8](request.body))
        let expected = AWSSignatureV4.signature(for: signing, secretAccessKey: secret,
                                                scope: AWSSignatureV4.Scope(date: date, region: String(credential[2]), service: String(credential[3])))
        return expected == fields["Signature"] ? nil : "\(request.method) \(request.path): wrong signature"
    }
}

/// Helpers for the file transfer tests.
enum SnowflakeFileTransferTesting {
    /// A master key of 16 bytes, in base64.
    static let masterKey = Data((0..<16).map { UInt8($0 * 7 + 1) }).base64EncodedString()
    static let material = SnowflakeFileEncryptionMaterial(masterKey: masterKey, queryID: "01b2-put", keyID: "4242")

    /// A folder of its own in the temporary folder.
    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SnowflakeFileTransfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Text of `count` bytes, varied enough to compress a little.
    static func text(_ count: Int, seed: Int = 1) -> Data {
        var bytes = [UInt8]()
        bytes.reserveCapacity(count)
        var value = UInt32(truncatingIfNeeded: seed &* 2_654_435_761)
        while bytes.count < count {
            value = value &* 1_103_515_245 &+ 12_345
            let word = "row \(value % 1000),\(value % 7 == 0 ? "seven" : "other"),\(value >> 16)\n"
            bytes += Array(word.utf8)
        }
        return Data(bytes.prefix(count))
    }

    /// A gzip file's contents: its header checked, its deflate stream inflated, its CRC and size checked.
    static func gunzip(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { throw CocoaError(.fileReadCorruptFile) }
        let flags = bytes[3]
        var offset = 10
        if flags & 0x04 != 0 { offset += 2 + Int(bytes[10]) + Int(bytes[11]) << 8 }
        if flags & 0x08 != 0 { while bytes[offset] != 0 { offset += 1 }; offset += 1 }
        if flags & 0x10 != 0 { while bytes[offset] != 0 { offset += 1 }; offset += 1 }
        if flags & 0x02 != 0 { offset += 2 }
        let deflated = Data(bytes[offset..<(bytes.count - 8)])
        let inflated = deflated.isEmpty ? Data() : try (deflated as NSData).decompressed(using: .zlib) as Data
        var crc = CRC32()
        crc.update([UInt8](inflated))
        let trailer = Array(bytes.suffix(8))
        let storedCRC = UInt32(trailer[0]) | UInt32(trailer[1]) << 8 | UInt32(trailer[2]) << 16 | UInt32(trailer[3]) << 24
        let storedSize = UInt32(trailer[4]) | UInt32(trailer[5]) << 8 | UInt32(trailer[6]) << 16 | UInt32(trailer[7]) << 24
        guard storedCRC == crc.value, storedSize == UInt32(truncatingIfNeeded: inflated.count) else { throw CocoaError(.fileReadCorruptFile) }
        return inflated
    }

    /// A file's bytes decrypted with the stage's key and the metadata stored with it.
    static func decrypt(_ data: Data, key: String, iv: String, material: SnowflakeFileEncryptionMaterial = material) throws -> Data {
        let metadata = SnowflakeFileEncryptionMetadata(key: key, iv: iv, materialDescription: "")
        let (fileKey, fileIV) = try SnowflakeFileEncryption.fileKey(metadata, material: material)
        let cipher = try SnowflakeFileCipher(encrypting: false, key: fileKey, iv: fileIV)
        return try cipher.update(data) + cipher.finish()
    }

    /// A file's bytes encrypted as an uploader would, with the metadata to store beside them.
    static func encrypt(_ data: Data, material: SnowflakeFileEncryptionMaterial = material) throws -> (Data, SnowflakeFileEncryptionMetadata) {
        let made = try SnowflakeFileEncryption.newFileKey(material)
        let cipher = try SnowflakeFileCipher(encrypting: true, key: made.key, iv: made.iv)
        return (try cipher.update(data) + cipher.finish(), made.metadata)
    }

    static func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    /// The events of a run.
    static func events(_ stream: AsyncThrowingStream<RelationalEvent, any Error>) async throws -> [RelationalEvent] {
        var events: [RelationalEvent] = []
        for try await event in stream { events.append(event) }
        return events
    }

    static func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
        events.flatMap { event -> [RelationalRow] in
            if case .rows(let batch) = event { return batch.rows }
            return []
        }
    }

    static func columns(_ events: [RelationalEvent]) -> [String] {
        events.flatMap { event -> [String] in
            if case .columns(let columns) = event { return columns.map(\.name) }
            return []
        }
    }

    static func errors(_ events: [RelationalEvent]) -> [String] {
        events.compactMap { event -> String? in
            if case .message(let message) = event, message.severity == .error { return message.message }
            return nil
        }
    }
}

/// The person's side of a console's PUT and GET, scripted: the files and folder they'd choose, and what they were asked.
final class SnowflakeScriptedFileAccess: SnowflakeFileAccess {
    let files: [URL]
    let folder: URL?
    let asked = LockedValue<[String]>([])

    init(files: [URL] = [], folder: URL? = nil) {
        self.files = files
        self.folder = folder
    }

    func filesToUpload(_ path: String, for context: SnowflakeSignInContext) async throws -> [URL] {
        asked.withLock { $0.append("upload " + path) }
        guard !files.isEmpty else { throw CancellationError() }
        return files
    }

    func folderToDownload(_ path: String, for context: SnowflakeSignInContext) async throws -> URL {
        asked.withLock { $0.append("download " + path) }
        guard let folder else { throw CancellationError() }
        return folder
    }
}
