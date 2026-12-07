import Foundation

/// A stage whose storage is of the AZURE type: requests carry the reply's SAS token, the file's digest and encryption
/// details are stored as the blob's metadata, and big files go as blocks put together by a block list.
struct SnowflakeAzureFileStore: SnowflakeFileStore {
    let http: SnowflakeHTTPClient
    /// The storage account's address.
    let base: URL
    let container: String
    /// The stage's folder in the container, ending with "/".
    let folder: String
    /// The SAS token's query, without its "?".
    let token: String
    let threshold: Int64
    let tuning: SnowflakeFileTransferTuning

    var canLookUp: Bool { true }

    init(stage: SnowflakeFileStageInfo, http: SnowflakeHTTPClient, threshold: Int64?, tuning: SnowflakeFileTransferTuning) throws {
        guard let token = stage.credential("AZURE_SAS_TOKEN") else {
            throw SnowflakeFileTransferFailure("Snowflake didn’t send credentials for this stage’s cloud storage, so PuggleDB can’t reach it.")
        }
        guard !stage.bucket.isEmpty else {
            throw SnowflakeFileTransferFailure("Snowflake didn’t say where in its cloud storage this stage’s files are.")
        }
        self.http = http
        self.token = token.hasPrefix("?") ? String(token.dropFirst()) : token
        container = stage.bucket
        folder = stage.folder
        self.threshold = threshold ?? tuning.multipartThreshold
        self.tuning = tuning
        if let endPoint = stage.endPoint, let url = try SnowflakeFileStorageRequests.baseURL(endPoint) {
            base = url
        } else {
            guard let account = stage.storageAccount, !account.isEmpty, let endPoint = stage.endPoint, !endPoint.isEmpty else {
                throw SnowflakeFileTransferFailure("Snowflake didn’t send the address of this stage’s cloud storage, so PuggleDB can’t reach it.")
            }
            let domain = endPoint.lowercased().hasPrefix("blob.") ? String(endPoint.dropFirst(5)) : endPoint
            guard let url = URL(string: "https://" + account + ".blob." + domain) else {
                throw SnowflakeFileTransferFailure("Snowflake sent an address for this stage’s cloud storage that PuggleDB can’t read.")
            }
            base = url
        }
    }

    /// A request for the blob at `name`, with the SAS token.
    func request(_ method: String, _ name: String, query: [(name: String, value: String)] = [], headers: [(name: String, value: String)] = [],
                 body: Data? = nil, timeout: TimeInterval = 120) -> SnowflakeHTTPRequest {
        let url = SnowflakeFileStorageRequests.address(base, path: "/" + container + "/" + folder + name) + "?" + token
        return SnowflakeHTTPRequest(method: method, path: url, query: query, headers: headers, body: body, timeout: timeout)
    }

    /// Whether a reply says the SAS token ran out: 403, which a HEAD says only in its error-code header.
    static func isExpired(_ reply: SnowflakeHTTPReply) -> Bool {
        guard reply.status == 403 else { return false }
        let code = reply.headers["x-ms-error-code"] ?? SnowflakeFileStorageRequests.element("Code", in: String(decoding: reply.body.prefix(2048), as: UTF8.self))
        return code == nil || code == "AuthenticationFailed"
    }

    /// What's stored with the blob, from a reply's headers.
    static func stored(_ reply: SnowflakeHTTPReply) -> SnowflakeStoredFile {
        let encryption = reply.headers["x-ms-meta-encryptiondata"].flatMap {
            SnowflakeFileEncryption.metadata(encryptionData: $0, materialDescription: reply.headers["x-ms-meta-matdesc"])
        }
        return SnowflakeStoredFile(size: reply.headers["content-length"].flatMap { Int64($0) }, digest: reply.headers["x-ms-meta-sfcdigest"],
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

    /// The blob's metadata headers.
    static func metadataHeaders(_ data: SnowflakePreparedUpload) -> [(name: String, value: String)] {
        var headers: [(name: String, value: String)] = [("x-ms-meta-sfcdigest", data.digest)]
        if let encryption = data.encryption {
            headers += [("x-ms-meta-encryptiondata", SnowflakeFileEncryption.encryptionData(encryption, agentAlgorithm: "AES_CBC_128")),
                        ("x-ms-meta-matdesc", encryption.materialDescription)]
        }
        return headers
    }

    /// A block's ID: base64 of its number, every one as long as the others.
    static func blockID(_ index: Int) -> String {
        Data(String(format: "puggledb-%08d", index).utf8).base64EncodedString()
    }

    func upload(_ name: String, _ data: SnowflakePreparedUpload, overwrite: Bool, parallel: Int,
                progress: @escaping @Sendable (Int64) -> Void) async throws -> SnowflakeUploadOutcome {
        let metadata = Self.metadataHeaders(data)
        guard data.size >= threshold else {
            let headers = [("x-ms-blob-type", "BlockBlob"), ("Content-Type", "application/octet-stream")] + metadata
            let reply = try await SnowflakeFileStorageRequests.send(request("PUT", name, headers: headers, body: try data.whole(), timeout: 300), over: http)
            if Self.isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
            guard reply.status == 201 || reply.status == 200 else { throw SnowflakeFileStorageRequests.failure(reply, doing: "“\(name)”") }
            progress(data.size)
            return .uploaded
        }
        let partSize = tuning.partSize(for: data.size)
        let count = Int((data.size + partSize - 1) / partSize)
        let sent = LockedValue<Int64>(0)
        let ids = try await SnowflakeFileParts.run(count: count, atOnce: parallel) { index in
            let offset = Int64(index) * partSize
            let body = try data.read(offset: offset, count: Int(min(partSize, data.size - offset)))
            let id = Self.blockID(index)
            let reply = try await SnowflakeFileStorageRequests.send(
                request("PUT", name, query: [("comp", "block"), ("blockid", id)], body: body, timeout: 300), over: http)
            if Self.isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
            guard reply.status == 201 || reply.status == 200 else {
                throw SnowflakeFileStorageRequests.failure(reply, doing: "part \(index + 1) of “\(name)”")
            }
            progress(sent.withLock { total in
                total += Int64(body.count)
                return total
            })
            return id
        }
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><BlockList>"
        for id in ids { xml += "<Latest>" + id + "</Latest>" }
        xml += "</BlockList>"
        let headers = [("Content-Type", "application/xml"), ("x-ms-blob-content-type", "application/octet-stream"),
                       ("x-ms-blob-content-md5", data.md5)] + metadata
        let reply = try await SnowflakeFileStorageRequests.send(
            request("PUT", name, query: [("comp", "blocklist")], headers: headers, body: Data(xml.utf8), timeout: 300), over: http)
        if Self.isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
        guard reply.status == 201 || reply.status == 200 else {
            throw SnowflakeFileStorageRequests.failure(reply, doing: "to put “\(name)” together from its parts")
        }
        return .uploaded
    }

    func download(_ name: String, index: Int, begin: (SnowflakeStoredFile) throws -> Void, receive: (Data) throws -> Void) async throws {
        try await SnowflakeFileStorageRequests.downloadInPieces(
            name: name, partSize: tuning.downloadPartSize,
            request: { range in request("GET", name, headers: range.map { [("Range", $0)] } ?? [], timeout: 300) },
            http: http, metadata: Self.stored, isExpired: Self.isExpired, begin: begin, receive: receive)
    }
}
