import CryptoKit
import Foundation

/// A stage whose storage is of the S3 type: requests signed with the reply's short-lived keys (Signature Version 4),
/// the file's digest and encryption details stored as the object's metadata, and big files sent in parts.
struct SnowflakeS3FileStore: SnowflakeFileStore {
    let http: SnowflakeHTTPClient
    /// The storage's address: the bucket's own host, or a host the bucket's name goes after in the path.
    let base: URL
    let bucketInPath: Bool
    let bucket: String
    /// The stage's folder in the bucket, ending with "/".
    let folder: String
    let region: String
    let keyID: String
    let secret: String
    let token: String?
    let threshold: Int64
    let tuning: SnowflakeFileTransferTuning

    var canLookUp: Bool { true }

    init(stage: SnowflakeFileStageInfo, http: SnowflakeHTTPClient, threshold: Int64?, tuning: SnowflakeFileTransferTuning) throws {
        guard let keyID = stage.credential("AWS_KEY_ID"), let secret = stage.credential("AWS_SECRET_KEY") else {
            throw SnowflakeFileTransferFailure("Snowflake didn’t send credentials for this stage’s cloud storage, so PuggleDB can’t reach it.")
        }
        guard !stage.bucket.isEmpty else {
            throw SnowflakeFileTransferFailure("Snowflake didn’t say where in its cloud storage this stage’s files are.")
        }
        self.http = http
        self.keyID = keyID
        self.secret = secret
        token = stage.credential("AWS_TOKEN")
        bucket = stage.bucket
        folder = stage.folder
        region = stage.region ?? "us-east-1"
        self.threshold = threshold ?? tuning.multipartThreshold
        self.tuning = tuning
        // A bucket with dots in its name doesn't fit the storage's certificate as a host name of its own.
        let dotted = stage.bucket.contains(".")
        if let endPoint = stage.endPoint {
            if let url = try SnowflakeFileStorageRequests.baseURL(endPoint) {
                base = url
                bucketInPath = true
            } else {
                guard let url = URL(string: "https://" + (dotted ? endPoint : stage.bucket + "." + endPoint)) else {
                    throw SnowflakeFileTransferFailure("Snowflake sent an address for this stage’s cloud storage that PuggleDB can’t read.")
                }
                base = url
                bucketInPath = dotted
            }
        } else {
            guard let region = stage.region, !region.isEmpty else {
                throw SnowflakeFileTransferFailure("Snowflake didn’t send the address of this stage’s cloud storage, so PuggleDB can’t reach it.")
            }
            let host = "s3." + region + "." + AWSRegion(code: region, name: region).domain
            guard let url = URL(string: "https://" + (dotted ? host : stage.bucket + "." + host)) else {
                throw SnowflakeFileTransferFailure("Snowflake sent a region for this stage’s cloud storage that PuggleDB can’t read.")
            }
            base = url
            bucketInPath = dotted
        }
    }

    /// The object's path, not yet encoded.
    func path(_ name: String) -> String {
        (bucketInPath ? "/" + bucket : "") + "/" + folder + name
    }

    /// The `Host` header URLSession sends, which the signature covers.
    var hostHeader: String {
        (base.host ?? "") + (base.port.map { ":\($0)" } ?? "")
    }

    /// A request signed with the stage's keys: every header given, the date, the body's hash and the session token.
    func request(_ method: String, _ name: String, query: [(name: String, value: String)] = [], headers: [(name: String, value: String)] = [],
                 body: Data? = nil, timeout: TimeInterval = 120) -> SnowflakeHTTPRequest {
        let raw = path(name)
        let bytes = [UInt8](body ?? Data())
        let now = Date()
        var sent = headers
        sent.append(("x-amz-date", AWSSignatureV4.amzDate(now)))
        sent.append(("x-amz-content-sha256", SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()))
        if let token { sent.append(("x-amz-security-token", token)) }
        let signing = AWSSignatureV4.Request(method: method, path: raw, query: query, headers: sent + [("host", hostHeader)], body: bytes)
        let authorization = AWSSignatureV4.authorization(for: signing, accessKeyID: keyID, secretAccessKey: secret,
                                                         scope: AWSSignatureV4.Scope(date: now, region: region, service: "s3"))
        sent.append(("Authorization", authorization))
        let url = SnowflakeFileStorageRequests.address(base, path: raw)
        return SnowflakeHTTPRequest(method: method, path: url, query: query, headers: sent, body: body, timeout: timeout)
    }

    /// Whether a reply says the keys ran out: 400 with ExpiredToken (a HEAD's 400 has no body to say so).
    static func isExpired(_ reply: SnowflakeHTTPReply) -> Bool {
        let body = String(decoding: reply.body.prefix(2048), as: UTF8.self)
        return (reply.status == 400 && (reply.body.isEmpty || body.contains("ExpiredToken"))) || (reply.status == 403 && body.contains("ExpiredToken"))
    }

    /// What's stored with the object, from a reply's headers.
    static func stored(_ reply: SnowflakeHTTPReply) -> SnowflakeStoredFile {
        var encryption: SnowflakeFileEncryptionMetadata?
        if let key = reply.headers["x-amz-meta-x-amz-key"], let iv = reply.headers["x-amz-meta-x-amz-iv"] {
            encryption = SnowflakeFileEncryptionMetadata(key: key, iv: iv, materialDescription: reply.headers["x-amz-meta-x-amz-matdesc"] ?? "")
        }
        return SnowflakeStoredFile(size: reply.headers["content-length"].flatMap { Int64($0) }, digest: reply.headers["x-amz-meta-sfc-digest"],
                                   encryption: encryption)
    }

    func info(of name: String) async throws -> SnowflakeStoredFile? {
        let reply = try await SnowflakeFileStorageRequests.send(request("HEAD", name), over: http)
        if Self.isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
        switch reply.status {
        case 200: return Self.stored(reply)
        case 404: return nil
        default: throw SnowflakeFileStorageRequests.failure(reply, doing: "to say whether the stage has “\(name)”")
        }
    }

    /// The object's metadata headers.
    static func metadataHeaders(_ data: SnowflakePreparedUpload) -> [(name: String, value: String)] {
        var headers: [(name: String, value: String)] = [("x-amz-meta-sfc-digest", data.digest)]
        if let encryption = data.encryption {
            headers += [("x-amz-meta-x-amz-key", encryption.key), ("x-amz-meta-x-amz-iv", encryption.iv),
                        ("x-amz-meta-x-amz-matdesc", encryption.materialDescription)]
        }
        return headers
    }

    func upload(_ name: String, _ data: SnowflakePreparedUpload, overwrite: Bool, parallel: Int,
                progress: @escaping @Sendable (Int64) -> Void) async throws -> SnowflakeUploadOutcome {
        let headers = [("Content-Type", "application/octet-stream")] + Self.metadataHeaders(data)
        guard data.size >= threshold else {
            let reply = try await SnowflakeFileStorageRequests.send(request("PUT", name, headers: headers, body: try data.whole(), timeout: 300), over: http)
            if Self.isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
            guard reply.status == 200 else { throw SnowflakeFileStorageRequests.failure(reply, doing: "“\(name)”") }
            progress(data.size)
            return .uploaded
        }
        // In parts: started, each part sent (a few at once), then put together; one that fails is let go of.
        let started = try await SnowflakeFileStorageRequests.send(request("POST", name, query: [("uploads", "")], headers: headers), over: http)
        if Self.isExpired(started) { throw SnowflakeFileStoreError.credentialsExpired }
        guard started.status == 200, let uploadID = SnowflakeFileStorageRequests.element("UploadId", in: String(decoding: started.body, as: UTF8.self)),
              !uploadID.isEmpty else {
            throw SnowflakeFileStorageRequests.failure(started, doing: "to start sending “\(name)” in parts")
        }
        do {
            let partSize = tuning.partSize(for: data.size)
            let count = Int((data.size + partSize - 1) / partSize)
            let sent = LockedValue<Int64>(0)
            let tags = try await SnowflakeFileParts.run(count: count, atOnce: parallel) { index in
                let offset = Int64(index) * partSize
                let body = try data.read(offset: offset, count: Int(min(partSize, data.size - offset)))
                let reply = try await SnowflakeFileStorageRequests.send(
                    request("PUT", name, query: [("partNumber", String(index + 1)), ("uploadId", uploadID)], body: body, timeout: 300), over: http)
                if Self.isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
                guard reply.status == 200, let tag = reply.headers["etag"] else {
                    throw SnowflakeFileStorageRequests.failure(reply, doing: "part \(index + 1) of “\(name)”")
                }
                progress(sent.withLock { total in
                    total += Int64(body.count)
                    return total
                })
                return tag
            }
            var xml = "<CompleteMultipartUpload>"
            for (index, tag) in tags.enumerated() {
                xml += "<Part><PartNumber>\(index + 1)</PartNumber><ETag>" + SnowflakeFileParts.xmlEscaped(tag) + "</ETag></Part>"
            }
            xml += "</CompleteMultipartUpload>"
            let finished = try await SnowflakeFileStorageRequests.send(
                request("POST", name, query: [("uploadId", uploadID)], headers: [("Content-Type", "application/xml")], body: Data(xml.utf8), timeout: 300),
                over: http)
            if Self.isExpired(finished) { throw SnowflakeFileStoreError.credentialsExpired }
            // The storage may answer 200 and still say it failed, in the body.
            let said = String(decoding: finished.body.prefix(4096), as: UTF8.self)
            guard finished.status == 200, !said.contains("<Error>") else {
                throw SnowflakeFileStorageRequests.failure(finished, doing: "to put “\(name)” together from its parts")
            }
            return .uploaded
        } catch {
            let abort = request("DELETE", name, query: [("uploadId", uploadID)])
            let http = http
            await Task.detached { _ = try? await http.send(abort) }.value
            throw error
        }
    }

    func download(_ name: String, index: Int, begin: (SnowflakeStoredFile) throws -> Void, receive: (Data) throws -> Void) async throws {
        try await SnowflakeFileStorageRequests.downloadInPieces(
            name: name, partSize: tuning.downloadPartSize,
            request: { range in
                // The stored Content-Encoding is answered as identity, so URLSession hands the bytes on as they are.
                request("GET", name, query: [("response-content-encoding", "identity")], headers: range.map { [("Range", $0)] } ?? [], timeout: 300)
            },
            http: http, metadata: Self.stored, isExpired: Self.isExpired, begin: begin, receive: receive)
    }
}

/// Sends a file's parts a few at a time and gathers what each gave back, in order.
enum SnowflakeFileParts {
    static func run<Value: Sendable>(count: Int, atOnce: Int, _ part: @escaping @Sendable (Int) async throws -> Value) async throws -> [Value] {
        try await withThrowingTaskGroup(of: (Int, Value).self) { group in
            var results = [Value?](repeating: nil, count: count)
            var next = 0
            let width = max(1, min(atOnce, 16))
            while next < min(width, count) {
                let index = next
                group.addTask { (index, try await part(index)) }
                next += 1
            }
            while let (index, value) = try await group.next() {
                results[index] = value
                if next < count {
                    let index = next
                    group.addTask { (index, try await part(index)) }
                    next += 1
                }
            }
            return results.compactMap { $0 }
        }
    }

    /// Text made safe inside an XML element.
    static func xmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
