import Foundation

/// A stage whose storage is of the GCS type, reached as the reply says: with presigned URLs (one for each file, which
/// PuggleDB asks for by sending the PUT again for that file alone), or with an access token at the address the reply
/// names. The file's digest and encryption details are stored as the object's metadata; files go whole.
struct SnowflakeGCSFileStore: SnowflakeFileStore {
    enum Access: Sendable {
        /// An access token, and the storage's address.
        case token(String, base: URL)
        /// Presigned URLs: PUT's for the file the statement named, GET's for each file.
        case presigned
    }

    let http: SnowflakeHTTPClient
    let access: Access
    let bucket: String
    /// The stage's folder in the bucket, ending with "/".
    let folder: String
    /// The bucket is the address's host, so the path starts with the folder.
    let isVirtual: Bool
    /// PUT: the presigned URL the reply gave, for the file the statement named.
    let uploadURL: String?
    /// GET: each file's presigned URL.
    let downloadURLs: [String?]
    /// A presigned URL for uploading a file of this name: the PUT sent again for it alone.
    let presign: (@Sendable (String) async throws -> String?)?
    let tuning: SnowflakeFileTransferTuning

    var canLookUp: Bool {
        if case .token = access { return true }
        return false
    }

    init(stage: SnowflakeFileStageInfo, downloadURLs: [String?], http: SnowflakeHTTPClient, tuning: SnowflakeFileTransferTuning,
         presign: (@Sendable (String) async throws -> String?)?) throws {
        self.http = http
        bucket = stage.bucket
        folder = stage.folder
        isVirtual = stage.useVirtualURL
        uploadURL = stage.presignedURL
        self.downloadURLs = downloadURLs
        self.presign = presign
        self.tuning = tuning
        if let token = stage.credential("GCS_ACCESS_TOKEN") {
            // Without the address the reply would name, there's nowhere PuggleDB may send the token.
            guard let endPoint = stage.endPoint, !endPoint.isEmpty else {
                throw SnowflakeFileTransferFailure("Snowflake didn’t send the address of this stage’s cloud storage, so PuggleDB can’t reach it.")
            }
            guard let url = try SnowflakeFileStorageRequests.baseURL(endPoint) ?? URL(string: "https://" + endPoint) else {
                throw SnowflakeFileTransferFailure("Snowflake sent an address for this stage’s cloud storage that PuggleDB can’t read.")
            }
            access = .token(token, base: url)
        } else {
            access = .presigned
        }
    }

    /// The object's address, with the access token's base.
    func address(_ name: String, base: URL) -> String {
        SnowflakeFileStorageRequests.address(base, path: (isVirtual ? "" : "/" + bucket) + "/" + folder + name)
    }

    /// What's stored with the object, from a reply's headers.
    static func stored(_ reply: SnowflakeHTTPReply) -> SnowflakeStoredFile {
        let encryption = reply.headers["x-goog-meta-encryptiondata"].flatMap {
            SnowflakeFileEncryption.metadata(encryptionData: $0, materialDescription: reply.headers["x-goog-meta-matdesc"])
        }
        return SnowflakeStoredFile(size: reply.headers["content-length"].flatMap { Int64($0) }, digest: reply.headers["x-goog-meta-sfc-digest"],
                                   encryption: encryption)
    }

    /// Whether a reply says the token (401) or the presigned URL (400) ran out.
    func isExpired(_ reply: SnowflakeHTTPReply) -> Bool {
        switch access {
        case .token: reply.status == 401
        case .presigned: reply.status == 400
        }
    }

    func info(of name: String) async throws -> SnowflakeStoredFile? {
        guard case .token(let token, let base) = access else { return nil }
        let request = SnowflakeHTTPRequest(method: "HEAD", path: address(name, base: base), headers: [("Authorization", "Bearer " + token)])
        let reply = try await SnowflakeFileStorageRequests.send(request, over: http)
        if isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
        switch reply.status {
        case 200: return Self.stored(reply)
        case 404: return nil
        default: throw SnowflakeFileStorageRequests.failure(reply, doing: "to say whether the stage has “\(name)”")
        }
    }

    /// The object's metadata headers.
    static func metadataHeaders(_ data: SnowflakePreparedUpload) -> [(name: String, value: String)] {
        var headers: [(name: String, value: String)] = [("x-goog-meta-sfc-digest", data.digest)]
        if let encryption = data.encryption {
            headers += [("x-goog-meta-encryptiondata", SnowflakeFileEncryption.encryptionData(encryption, agentAlgorithm: "AES_CBC_256")),
                        ("x-goog-meta-matdesc", encryption.materialDescription)]
        }
        return headers
    }

    /// The presigned URL to upload `name` to: the reply's own when it's for that name, else one asked for it.
    func presignedUploadURL(_ name: String, fresh: Bool) async throws -> URL {
        var text: String?
        if !fresh, let given = uploadURL, URL(string: given)?.lastPathComponent == name {
            text = given
        } else {
            text = try await presign?(name)
        }
        guard let text, let url = URL(string: text) else {
            throw SnowflakeFileTransferFailure("Snowflake didn’t send an address to upload “\(name)” to.")
        }
        try SnowflakeFileStorageRequests.check(url)
        return url
    }

    /// Whether a presigned URL's signature covers the header that makes the storage keep a file that's there.
    static func signsGenerationMatch(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let signed = items.first { $0.name.lowercased() == "x-goog-signedheaders" }?.value ?? ""
        return signed.lowercased().split(separator: ";").contains("x-goog-if-generation-match")
    }

    func upload(_ name: String, _ data: SnowflakePreparedUpload, overwrite: Bool, parallel: Int,
                progress: @escaping @Sendable (Int64) -> Void) async throws -> SnowflakeUploadOutcome {
        var headers = [("Content-Type", "application/octet-stream")] + Self.metadataHeaders(data)
        let body = try data.whole()
        let reply: SnowflakeHTTPReply
        switch access {
        case .token(let token, let base):
            headers.append(("Authorization", "Bearer " + token))
            reply = try await SnowflakeFileStorageRequests.send(
                SnowflakeHTTPRequest(method: "PUT", path: address(name, base: base), headers: headers, body: body, timeout: 300), over: http)
            if isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
        case .presigned:
            var url = try await presignedUploadURL(name, fresh: false)
            var tries = 0
            while true {
                var sent = headers
                if !overwrite, Self.signsGenerationMatch(url) { sent.append(("x-goog-if-generation-match", "0")) }
                let attempt = try await SnowflakeFileStorageRequests.send(
                    SnowflakeHTTPRequest(method: "PUT", path: url.absoluteString, headers: sent, body: body, timeout: 300), over: http)
                // A presigned URL that ran out is asked for again, once.
                if isExpired(attempt), tries == 0 {
                    tries += 1
                    url = try await presignedUploadURL(name, fresh: true)
                    continue
                }
                reply = attempt
                break
            }
        }
        if reply.status == 412 { return .alreadyThere }
        guard reply.status == 200 || reply.status == 201 else { throw SnowflakeFileStorageRequests.failure(reply, doing: "“\(name)”") }
        progress(data.size)
        return .uploaded
    }

    func download(_ name: String, index: Int, begin: (SnowflakeStoredFile) throws -> Void, receive: (Data) throws -> Void) async throws {
        switch access {
        case .token(let token, let base):
            try await SnowflakeFileStorageRequests.downloadInPieces(
                name: name, partSize: tuning.downloadPartSize,
                request: { range in
                    SnowflakeHTTPRequest(method: "GET", path: address(name, base: base),
                                         headers: [("Authorization", "Bearer " + token)] + (range.map { [("Range", $0)] } ?? []), timeout: 300)
                },
                http: http, metadata: Self.stored, isExpired: isExpired, begin: begin, receive: receive)
        case .presigned:
            guard index < downloadURLs.count, let text = downloadURLs[index], let url = URL(string: text) else {
                throw SnowflakeFileTransferFailure("Snowflake didn’t send an address to download “\(name)” from.")
            }
            try SnowflakeFileStorageRequests.check(url)
            let reply = try await SnowflakeFileStorageRequests.send(SnowflakeHTTPRequest(method: "GET", path: url.absoluteString, timeout: 300), over: http)
            if isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
            if reply.status == 404 { throw SnowflakeFileTransferFailure("The stage no longer has “\(name)”.") }
            guard reply.status == 200 else { throw SnowflakeFileStorageRequests.failure(reply, doing: "to send “\(name)”") }
            try SnowflakeFileStorageRequests.checkNotDecoded(reply, name: name)
            var stored = Self.stored(reply)
            stored.size = Int64(reply.body.count)
            try begin(stored)
            try receive(reply.body)
        }
    }
}
