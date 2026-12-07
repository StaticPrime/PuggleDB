import CryptoKit
import Foundation

/// A stage's cloud storage, as PUT and GET reach it: the place a reply names, with its short-lived credentials (or
/// presigned URLs). Every request goes through the account's `SnowflakeHTTPClient`, so it takes the profile's proxy and
/// TLS checks the storage's real host name; plain HTTP goes only to a host on this Mac.
protocol SnowflakeFileStore: Sendable {
    /// Whether `info(of:)` can say what the stage has (a store reached by presigned URLs can't ask).
    var canLookUp: Bool { get }

    /// What the stage has at `name` (in the stage's folder), nil when it has nothing there.
    func info(of name: String) async throws -> SnowflakeStoredFile?

    /// Sends a prepared file to `name`, in parts when it's big. `.alreadyThere` when the storage refused to replace a
    /// file that's there (without `overwrite`).
    func upload(_ name: String, _ data: SnowflakePreparedUpload, overwrite: Bool, parallel: Int,
                progress: @escaping @Sendable (Int64) -> Void) async throws -> SnowflakeUploadOutcome

    /// Receives the file at `name` (the GET's file at `index`), in order: `begin` with what's stored with it, then
    /// `receive` with each piece.
    func download(_ name: String, index: Int, begin: (SnowflakeStoredFile) throws -> Void, receive: (Data) throws -> Void) async throws
}

enum SnowflakeUploadOutcome: Sendable {
    case uploaded
    /// The storage kept the file that was there.
    case alreadyThere
}

/// What's stored with a staged file.
struct SnowflakeStoredFile: Sendable, Hashable {
    var size: Int64?
    /// The SHA-256 of its contents before encryption, in base64 (`sfc-digest`), when the uploader stored one.
    var digest: String?
    var encryption: SnowflakeFileEncryptionMetadata?
}

/// Failures a store reports for the transfer to act on.
enum SnowflakeFileStoreError: Error, Sendable {
    /// The reply's credentials (or presigned URL) ran out: the statement is sent again for new ones.
    case credentialsExpired
}

/// A file made ready to upload: gzipped when it must be, its digest taken, and encrypted when the stage wants it.
struct SnowflakePreparedUpload: Sendable {
    /// What goes to the stage: a temporary file, or the person's file itself when nothing had to change.
    var url: URL
    var isTemporary: Bool
    /// The bytes that go.
    var size: Int64
    /// SHA-256 of the file before encryption (after gzipping), in base64: `sfc-digest`.
    var digest: String
    /// MD5 of the bytes that go, in base64.
    var md5: String
    var encryption: SnowflakeFileEncryptionMetadata?

    /// `count` bytes from `offset`, for one part.
    func read(offset: Int64, count: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: count) ?? Data()
    }

    /// The whole file, mapped rather than read when it's big.
    func whole() throws -> Data {
        try Data(contentsOf: url, options: size > 1 << 20 ? .alwaysMapped : [])
    }

    /// Prepares `source` in one pass: gzipped (when `gzip`), its digest taken, encrypted with a new key of its own
    /// (when there's `material`), and written to a temporary file in `folder` unless nothing changed.
    static func prepare(_ source: URL, gzip: Bool, material: SnowflakeFileEncryptionMaterial?, in folder: URL,
                        progress: (Int64) -> Void) throws -> SnowflakePreparedUpload {
        var digest = SHA256()
        var md5 = Insecure.MD5()
        var size: Int64 = 0
        var read: Int64 = 0
        guard gzip || material != nil else {
            try SnowflakeFileReader.forEachChunk(of: source) { chunk in
                digest.update(data: chunk)
                md5.update(data: chunk)
                size += Int64(chunk.count)
                progress(size)
            }
            return SnowflakePreparedUpload(url: source, isTemporary: false, size: size, digest: Data(digest.finalize()).base64EncodedString(),
                                           md5: Data(md5.finalize()).base64EncodedString(), encryption: nil)
        }
        let gzipper = gzip ? try SnowflakeGzipWriter() : nil
        var cipher: SnowflakeFileCipher?
        var encryption: SnowflakeFileEncryptionMetadata?
        if let material {
            let made = try SnowflakeFileEncryption.newFileKey(material)
            cipher = try SnowflakeFileCipher(encrypting: true, key: made.key, iv: made.iv)
            encryption = made.metadata
        }
        let destination = folder.appendingPathComponent("puggledb-put-" + UUID().uuidString.lowercased())
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw SnowflakeFileTransferFailure("PuggleDB couldn’t make a temporary file to prepare “\(source.lastPathComponent)” in.")
        }
        do {
            let out = try FileHandle(forWritingTo: destination)
            defer { try? out.close() }
            func send(_ plain: Data) throws {
                guard !plain.isEmpty else { return }
                digest.update(data: plain)
                let sealed = try cipher?.update(plain) ?? plain
                md5.update(data: sealed)
                size += Int64(sealed.count)
                try out.write(contentsOf: sealed)
            }
            try SnowflakeFileReader.forEachChunk(of: source) { chunk in
                try send(try gzipper?.compress(chunk) ?? chunk)
                read += Int64(chunk.count)
                progress(read)
            }
            if let gzipper { try send(try gzipper.finish()) }
            if let cipher {
                let last = try cipher.finish()
                md5.update(data: last)
                size += Int64(last.count)
                try out.write(contentsOf: last)
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return SnowflakePreparedUpload(url: destination, isTemporary: true, size: size, digest: Data(digest.finalize()).base64EncodedString(),
                                       md5: Data(md5.finalize()).base64EncodedString(), encryption: encryption)
    }
}

/// How big parts are, and when a file goes in parts. Tests make them small.
struct SnowflakeFileTransferTuning: Sendable {
    /// Files at least this big go in parts, unless the reply says otherwise.
    var multipartThreshold: Int64 = 64 << 20
    /// The size of an upload's part (more for a file that would need more than `maxParts`).
    var partSize: Int64 = 8 << 20
    /// The most parts one upload may have.
    var maxParts: Int64 = 10_000
    /// The size of a download's piece.
    var downloadPartSize: Int64 = 16 << 20
    /// Waits between tries of a request that failed for a moment, in milliseconds.
    var retryDelays: [Int] = [500, 1500]

    @TaskLocal static var current = SnowflakeFileTransferTuning()

    /// The part size for a file of `size` bytes: `partSize`, or more so it needs at most `maxParts` parts.
    func partSize(for size: Int64) -> Int64 {
        max(partSize, (size + maxParts - 1) / maxParts)
    }
}

/// Requests to a stage's storage: addresses checked, and requests that failed for a moment sent again.
enum SnowflakeFileStorageRequests {
    /// The base URL a reply's `endPoint` names when it's a whole URL ("https://host:port"), checked; nil when it's a host
    /// name alone.
    static func baseURL(_ endPoint: String) throws -> URL? {
        guard endPoint.contains("://") else { return nil }
        guard let url = URL(string: endPoint.hasSuffix("/") ? String(endPoint.dropLast()) : endPoint) else {
            throw SnowflakeFileTransferFailure("Snowflake sent an address for this stage’s cloud storage that PuggleDB can’t read.")
        }
        try check(url)
        return url
    }

    /// An address requests may go to: HTTPS, or plain HTTP to a host on this Mac.
    static func check(_ url: URL) throws {
        let scheme = url.scheme?.lowercased() ?? ""
        guard let host = url.host, !host.isEmpty, scheme == "https" || (scheme == "http" && SnowflakeProfile.isLoopback(host)) else {
            throw SnowflakeFileTransferFailure("Snowflake sent an address for this stage’s cloud storage that isn’t HTTPS, so PuggleDB didn’t use it.")
        }
    }

    /// A base URL with a path after it, the path's segments percent-encoded.
    static func address(_ base: URL, path: String) -> String {
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text + encodedPath(path.hasPrefix("/") ? path : "/" + path)
    }

    /// A path's segments percent-encoded, joined with slashes.
    static func encodedPath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false).map { PercentEncoding.encode(String($0)) }.joined(separator: "/")
    }

    /// Sends a request, again after a moment when it couldn't reach the storage or the storage was busy (408, 429, 5xx).
    static func send(_ request: SnowflakeHTTPRequest, over http: SnowflakeHTTPClient) async throws -> SnowflakeHTTPReply {
        let delays = SnowflakeFileTransferTuning.current.retryDelays
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let reply = try await http.send(request)
                if [408, 429, 500, 502, 503, 504].contains(reply.status), attempt < delays.count {
                    try await Task.sleep(for: .milliseconds(delays[attempt]))
                    attempt += 1
                    continue
                }
                return reply
            } catch let error as SnowflakeError where error.reason == .unreachable && attempt < delays.count {
                try await Task.sleep(for: .milliseconds(delays[attempt]))
                attempt += 1
            }
        }
    }

    /// A reply's failure as a sentence, with the storage's own code and message when its body has them.
    static func failure(_ reply: SnowflakeHTTPReply, doing action: String) -> SnowflakeFileTransferFailure {
        let body = String(decoding: reply.body.prefix(4096), as: UTF8.self)
        let code = reply.headers["x-ms-error-code"] ?? element("Code", in: body)
        let said = element("Message", in: body)
        var message = "The stage’s cloud storage refused \(action) (HTTP \(reply.status)"
        if let code, !code.isEmpty { message += ", " + code }
        message += ")."
        if let said, !said.isEmpty { message += " It said: " + said }
        return SnowflakeFileTransferFailure(message)
    }

    /// The text of an XML element's first appearance: `<UploadId>abc</UploadId>`.
    static func element(_ name: String, in xml: String) -> String? {
        guard let open = xml.range(of: "<" + name + ">"), let close = xml.range(of: "</" + name + ">", range: open.upperBound..<xml.endIndex) else {
            return nil
        }
        return String(xml[open.upperBound..<close.lowerBound])
    }

    /// The whole size from a 206 reply's `Content-Range` ("bytes 0-99/1234" is 1234); nil when it doesn't say.
    static func totalSize(_ reply: SnowflakeHTTPReply) -> Int64? {
        guard let range = reply.headers["content-range"], let slash = range.lastIndex(of: "/") else { return nil }
        return Int64(range[range.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }

    /// Transfer encodings URLSession takes off a reply by itself, which would hand back other bytes than the stage's.
    static func checkNotDecoded(_ reply: SnowflakeHTTPReply, name: String) throws {
        let encoding = (reply.headers["content-encoding"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard ["gzip", "x-gzip", "deflate", "br", "zstd"].contains(encoding) else { return }
        throw SnowflakeFileTransferFailure(
            "The stage’s cloud storage sent “\(name)” marked as compressed for the trip (\(encoding)), and macOS unpacks such replies on the way, so PuggleDB can’t save the file as the stage has it.")
    }

    /// Downloads a file a piece at a time with `Range` (the whole file when the storage sends it all), handing the
    /// pieces on in order. `request` makes the request for a range ("bytes=0-99"; nil for the whole file).
    static func downloadInPieces(name: String, partSize: Int64, request: (String?) throws -> SnowflakeHTTPRequest, http: SnowflakeHTTPClient,
                                 metadata: (SnowflakeHTTPReply) -> SnowflakeStoredFile, isExpired: (SnowflakeHTTPReply) -> Bool,
                                 begin: (SnowflakeStoredFile) throws -> Void, receive: (Data) throws -> Void) async throws {
        var offset: Int64 = 0
        var total: Int64?
        var begun = false
        repeat {
            let reply = try await send(try request("bytes=\(offset)-\(offset + partSize - 1)"), over: http)
            if isExpired(reply) { throw SnowflakeFileStoreError.credentialsExpired }
            switch reply.status {
            case 206:
                guard let size = totalSize(reply) else { throw SnowflakeFileTransferFailure("The stage’s cloud storage sent a piece of “\(name)” without saying how big the file is.") }
                total = size
            case 200 where offset == 0:
                // The storage sent the whole file at once.
                total = Int64(reply.body.count)
            case 416 where offset == 0:
                // An empty file has no first byte to start a range at: asked for whole.
                let whole = try await send(try request(nil), over: http)
                if isExpired(whole) { throw SnowflakeFileStoreError.credentialsExpired }
                guard whole.status == 200 else { throw failure(whole, doing: "to send “\(name)”") }
                try checkNotDecoded(whole, name: name)
                try begin(metadata(whole))
                try receive(whole.body)
                return
            case 404:
                throw SnowflakeFileTransferFailure("The stage no longer has “\(name)”.")
            default:
                throw failure(reply, doing: "to send “\(name)”")
            }
            try checkNotDecoded(reply, name: name)
            if !begun {
                var stored = metadata(reply)
                stored.size = total
                try begin(stored)
                begun = true
            }
            if reply.body.isEmpty && offset < (total ?? 0) {
                throw SnowflakeFileTransferFailure("The stage’s cloud storage stopped sending “\(name)” before its end.")
            }
            try receive(reply.body)
            offset += Int64(reply.body.count)
        } while offset < (total ?? 0)
    }
}
