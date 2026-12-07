import Foundation

/// What Snowflake answers a PUT or a GET with: not a result, but what the client does itself. The files go between this
/// Mac and the stage's cloud storage by the client's own requests, and the client then makes the statement's result, a
/// row for each file.
struct SnowflakeFileTransferCommand: Decodable, Sendable {
    enum Direction: Sendable {
        /// PUT: files from this Mac to the stage.
        case upload
        /// GET: files from the stage to this Mac.
        case download
    }

    var direction: Direction
    /// PUT: the local paths the statement named, as it wrote them (a pattern too: "/data/*.csv"). GET: the stage's
    /// files, as names in its storage.
    var sourceLocations: [String]
    /// GET: the local folder the statement named.
    var localLocation: String?
    var stage: SnowflakeFileStageInfo
    /// PUT: the key every file is encrypted with (one, or none when the stage isn't encrypted by the client). GET: each
    /// file's, in `sourceLocations`' order, nil for a file that isn't encrypted.
    var encryption: [SnowflakeFileEncryptionMaterial?]
    /// GET from a stage reached by presigned URLs: one for each file, in `sourceLocations`' order.
    var presignedURLs: [String?]
    /// PUT: files that aren't compressed are gzipped on the way.
    var autoCompress: Bool
    /// PUT's SOURCE_COMPRESSION, in lower case: "auto_detect", "none", or a compression ("gzip", "bz2").
    var sourceCompression: String
    /// PUT: a file the stage already has is replaced.
    var overwrite: Bool
    /// How many files (or parts of one big file) go at once.
    var parallel: Int
    /// Files at least this big go in parts, in bytes; nil for PuggleDB's own size.
    var threshold: Int64?

    private enum CodingKeys: String, CodingKey {
        case command, src_locations, localLocation, stageInfo, encryptionMaterial, presignedUrls, autoCompress, sourceCompression, overwrite
        case parallel, threshold
    }

    init(direction: Direction, sourceLocations: [String], localLocation: String? = nil, stage: SnowflakeFileStageInfo,
         encryption: [SnowflakeFileEncryptionMaterial?] = [], presignedURLs: [String?] = [], autoCompress: Bool = true,
         sourceCompression: String = "auto_detect", overwrite: Bool = false, parallel: Int = 4, threshold: Int64? = nil) {
        self.direction = direction
        self.sourceLocations = sourceLocations
        self.localLocation = localLocation
        self.stage = stage
        self.encryption = encryption
        self.presignedURLs = presignedURLs
        self.autoCompress = autoCompress
        self.sourceCompression = sourceCompression
        self.overwrite = overwrite
        self.parallel = parallel
        self.threshold = threshold
    }

    /// Reads a reply's data; throws unless it's PUT's or GET's (`command` UPLOAD or DOWNLOAD, with the stage's place).
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? {
            (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: key))?.text
        }
        switch text(.command)?.uppercased() {
        case "UPLOAD": direction = .upload
        case "DOWNLOAD": direction = .download
        default: throw DecodingError.dataCorruptedError(forKey: .command, in: container, debugDescription: "Not a file transfer.")
        }
        stage = try container.decode(SnowflakeFileStageInfo.self, forKey: .stageInfo)
        sourceLocations = (try? container.decodeIfPresent([SnowflakeScalar].self, forKey: .src_locations))?.compactMap(\.text) ?? []
        localLocation = text(.localLocation)
        if let one = try? container.decodeIfPresent(SnowflakeFileEncryptionMaterial.self, forKey: .encryptionMaterial) {
            encryption = [one]
        } else if let each = try? container.decodeIfPresent([SnowflakeFileEncryptionMaterial?].self, forKey: .encryptionMaterial) {
            encryption = each
        } else {
            encryption = []
        }
        presignedURLs = (try? container.decodeIfPresent([SnowflakeScalar].self, forKey: .presignedUrls))?.map(\.text) ?? []
        autoCompress = text(.autoCompress).map(Self.flag) ?? true
        sourceCompression = text(.sourceCompression)?.lowercased() ?? "auto_detect"
        overwrite = text(.overwrite).map(Self.flag) ?? false
        parallel = text(.parallel).flatMap { Int($0) } ?? 4
        threshold = text(.threshold).flatMap { Int64($0) }
    }

    static func flag(_ text: String) -> Bool {
        ["true", "1", "yes", "on"].contains(text.lowercased())
    }

    /// PUT's one key, when the stage encrypts its files.
    var uploadEncryption: SnowflakeFileEncryptionMaterial? {
        encryption.first ?? nil
    }

    /// GET's key for the file at `index`, when it has one.
    func downloadEncryption(at index: Int) -> SnowflakeFileEncryptionMaterial? {
        index < encryption.count ? encryption[index] : nil
    }

    /// GET's presigned URL for the file at `index`, when the stage is reached that way.
    func presignedURL(at index: Int) -> String? {
        guard index < presignedURLs.count, let url = presignedURLs[index], !url.isEmpty else { return nil }
        return url
    }
}

/// Where a stage keeps its files, and how the client may reach them: `stageInfo` in PUT's and GET's replies.
struct SnowflakeFileStageInfo: Decodable, Sendable {
    /// "S3", "AZURE", "GCS", or "LOCAL_FS" (which PuggleDB refuses).
    var locationType: String
    /// The bucket or container, then the stage's folder in it: "bucket/stages/abc/".
    var location: String
    var region: String?
    /// The storage's own host (or base URL), when the reply names one.
    var endPoint: String?
    /// The storage account a stage of the AZURE type is in.
    var storageAccount: String?
    var isClientSideEncrypted: Bool
    /// Short-lived credentials for the stage's place: AWS_KEY_ID, AWS_SECRET_KEY, AWS_TOKEN, AZURE_SAS_TOKEN or
    /// GCS_ACCESS_TOKEN.
    var credentials: [String: String]
    /// PUT to a stage reached by presigned URLs: the URL for the file the statement named.
    var presignedURL: String?
    var useRegionalURL: Bool
    var useVirtualURL: Bool

    private enum CodingKeys: String, CodingKey {
        case locationType, location, region, endPoint, storageAccount, isClientSideEncrypted, creds, presignedUrl, useS3RegionalUrl, useRegionalUrl
        case useVirtualUrl
    }

    init(locationType: String, location: String, region: String? = nil, endPoint: String? = nil, storageAccount: String? = nil,
         isClientSideEncrypted: Bool = false, credentials: [String: String] = [:], presignedURL: String? = nil, useRegionalURL: Bool = false,
         useVirtualURL: Bool = false) {
        self.locationType = locationType.uppercased()
        self.location = location
        self.region = region
        self.endPoint = endPoint
        self.storageAccount = storageAccount
        self.isClientSideEncrypted = isClientSideEncrypted
        self.credentials = credentials
        self.presignedURL = presignedURL
        self.useRegionalURL = useRegionalURL
        self.useVirtualURL = useVirtualURL
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? {
            let value = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: key))?.text
            return value?.isEmpty == true ? nil : value
        }
        locationType = text(.locationType)?.uppercased() ?? ""
        location = text(.location) ?? ""
        region = text(.region)
        endPoint = text(.endPoint)
        storageAccount = text(.storageAccount)
        isClientSideEncrypted = text(.isClientSideEncrypted).map(SnowflakeFileTransferCommand.flag) ?? false
        let creds = (try? container.decodeIfPresent([String: SnowflakeScalar].self, forKey: .creds)) ?? [:]
        credentials = creds.compactMapValues(\.text)
        presignedURL = text(.presignedUrl)
        useRegionalURL = (text(.useS3RegionalUrl).map(SnowflakeFileTransferCommand.flag) ?? false)
            || (text(.useRegionalUrl).map(SnowflakeFileTransferCommand.flag) ?? false)
        useVirtualURL = text(.useVirtualUrl).map(SnowflakeFileTransferCommand.flag) ?? false
    }

    /// The bucket or container (`location` up to its first slash).
    var bucket: String {
        String(location.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }

    /// The stage's folder in the bucket, ending with "/" ("" for the bucket's top).
    var folder: String {
        let parts = location.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count > 1, !parts[1].isEmpty else { return "" }
        return parts[1].hasSuffix("/") ? String(parts[1]) : parts[1] + "/"
    }

    /// A credential by name, nil when it's missing or empty.
    func credential(_ name: String) -> String? {
        guard let value = credentials[name], !value.isEmpty else { return nil }
        return value
    }
}

/// A stage's key for one query's files: `encryptionMaterial`.
struct SnowflakeFileEncryptionMaterial: Decodable, Sendable, Hashable {
    /// The stage's master key, in base64: 16 or 32 bytes.
    var masterKey: String
    var queryID: String
    /// The master key's number, as text.
    var keyID: String

    private enum CodingKeys: String, CodingKey {
        case queryStageMasterKey, queryId, smkId
    }

    init(masterKey: String, queryID: String, keyID: String) {
        self.masterKey = masterKey
        self.queryID = queryID
        self.keyID = keyID
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .queryStageMasterKey))?.text, !key.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .queryStageMasterKey, in: container, debugDescription: "No key.")
        }
        masterKey = key
        queryID = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .queryId))?.text ?? ""
        keyID = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .smkId))?.text ?? ""
    }
}
