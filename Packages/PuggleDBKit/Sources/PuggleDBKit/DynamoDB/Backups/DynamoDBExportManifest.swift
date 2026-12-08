import Foundation

/// An export's manifests, as ExportTableToPointInTime writes them beside its data files: `manifest-summary.json`
/// (what was exported, when, how many items) and `manifest-files.json` (one JSON line per data file: its key, its item
/// count and its checksums).
public struct DynamoDBExportManifest: Hashable, Sendable {
    /// One data file.
    public struct File: Hashable, Sendable, Identifiable {
        /// The file's key in the bucket: `<prefix>/AWSDynamoDB/<id>/data/<name>.json.gz`.
        public var dataFileS3Key: String
        public var itemCount: Int
        /// The MD5 of the file, in base64.
        public var md5Checksum: String?
        public var eTag: String?

        public init(dataFileS3Key: String, itemCount: Int = 0, md5Checksum: String? = nil, eTag: String? = nil) {
            self.dataFileS3Key = dataFileS3Key
            self.itemCount = itemCount
            self.md5Checksum = md5Checksum
            self.eTag = eTag
        }

        public var id: String { dataFileS3Key }

        /// The file's name: the key's last part.
        public var name: String { dataFileS3Key.split(separator: "/").last.map(String.init) ?? dataFileS3Key }
    }

    /// "2020-06-30" for a full export, "2023-08-01" for an incremental one.
    public var version: String?
    public var exportARN: String?
    public var tableARN: String?
    public var tableID: String?
    public var startTime: Date?
    public var endTime: Date?
    public var exportTime: Date?
    public var s3Bucket: String?
    public var s3Prefix: String?
    public var s3SseAlgorithm: String?
    public var s3SseKmsKeyID: String?
    /// The files manifest's key.
    public var manifestFilesS3Key: String?
    public var billedSizeBytes: Int?
    public var itemCount: Int?
    /// "DYNAMODB_JSON" or "ION".
    public var outputFormat: String?
    /// "FULL_EXPORT" or "INCREMENTAL_EXPORT"; nil from an export that predates incremental ones.
    public var exportType: String?
    /// An incremental export's view: "NEW_AND_OLD_IMAGES" or "NEW_IMAGE".
    public var outputView: String?
    public var exportFromTime: Date?
    public var exportToTime: Date?
    /// The data files, from the files manifest.
    public var files: [File]

    public init(version: String? = nil, exportARN: String? = nil, tableARN: String? = nil, tableID: String? = nil, startTime: Date? = nil,
                endTime: Date? = nil, exportTime: Date? = nil, s3Bucket: String? = nil, s3Prefix: String? = nil, s3SseAlgorithm: String? = nil,
                s3SseKmsKeyID: String? = nil, manifestFilesS3Key: String? = nil, billedSizeBytes: Int? = nil, itemCount: Int? = nil,
                outputFormat: String? = nil, exportType: String? = nil, outputView: String? = nil, exportFromTime: Date? = nil,
                exportToTime: Date? = nil, files: [File] = []) {
        self.version = version
        self.exportARN = exportARN
        self.tableARN = tableARN
        self.tableID = tableID
        self.startTime = startTime
        self.endTime = endTime
        self.exportTime = exportTime
        self.s3Bucket = s3Bucket
        self.s3Prefix = s3Prefix
        self.s3SseAlgorithm = s3SseAlgorithm
        self.s3SseKmsKeyID = s3SseKmsKeyID
        self.manifestFilesS3Key = manifestFilesS3Key
        self.billedSizeBytes = billedSizeBytes
        self.itemCount = itemCount
        self.outputFormat = outputFormat
        self.exportType = exportType
        self.outputView = outputView
        self.exportFromTime = exportFromTime
        self.exportToTime = exportToTime
        self.files = files
    }

    /// Whether it's an incremental export's, whose lines carry keys and images rather than items.
    public var isIncremental: Bool { exportType == DynamoDBExportType.incremental.rawValue }

    /// The summary manifest's contents. Throws `DynamoDBValueError` for text that isn't one.
    public static func summary(from data: Data) throws(DynamoDBValueError) -> DynamoDBExportManifest {
        let json = try DynamoDBJSON.parse(data)
        guard case .object = json else { throw DynamoDBValueError("The summary manifest isn’t a JSON object.") }
        func text(_ key: String) -> String? { json.wireMember(key)?.wireString }
        func time(_ key: String) -> Date? { text(key).flatMap(DynamoDBS3Reader.date) ?? json.wireMember(key)?.wireDate }
        return DynamoDBExportManifest(version: text("version"), exportARN: text("exportArn"), tableARN: text("tableArn"), tableID: text("tableId"),
                                      startTime: time("startTime"), endTime: time("endTime"), exportTime: time("exportTime"), s3Bucket: text("s3Bucket"),
                                      s3Prefix: text("s3Prefix"), s3SseAlgorithm: text("s3SseAlgorithm"), s3SseKmsKeyID: text("s3SseKmsKeyId"),
                                      manifestFilesS3Key: text("manifestFilesS3Key"), billedSizeBytes: json.wireMember("billedSizeBytes")?.wireInt,
                                      itemCount: json.wireMember("itemCount")?.wireInt, outputFormat: text("outputFormat"),
                                      exportType: text("exportType"), outputView: text("outputView"), exportFromTime: time("exportFromTime"),
                                      exportToTime: time("exportToTime"))
    }

    /// The files manifest's lines. Throws `DynamoDBValueError` naming the line that doesn't read.
    public static func files(from data: Data) throws(DynamoDBValueError) -> [File] {
        var files: [File] = []
        for (index, line) in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let json: RelationalJSONValue
            do {
                json = try DynamoDBJSON.parse(Data(trimmed.utf8))
            } catch {
                throw DynamoDBValueError("Line \(index + 1) of the files manifest doesn’t read: \(error.message)")
            }
            guard let key = json.wireMember("dataFileS3Key")?.wireString else {
                throw DynamoDBValueError("Line \(index + 1) of the files manifest names no data file.")
            }
            files.append(File(dataFileS3Key: key, itemCount: json.wireMember("itemCount")?.wireInt ?? 0,
                              md5Checksum: json.wireMember("md5Checksum")?.wireString, eTag: json.wireMember("etag")?.wireString))
        }
        return files
    }

    /// Reads an export's manifests from Amazon S3: the summary at `location`, then the files manifest it names (as a
    /// key in the bucket, or under the summary's folder when it isn't there).
    public static func read(_ location: DynamoDBS3Location, with reader: DynamoDBS3Reader) async throws -> DynamoDBExportManifest {
        var manifest = try summary(from: try await reader.object(location))
        let folder = location.key.split(separator: "/", omittingEmptySubsequences: false).dropLast().joined(separator: "/")
        let filesKey = manifest.manifestFilesS3Key ?? (folder.isEmpty ? "" : folder + "/") + "manifest-files.json"
        let filesData: Data
        do {
            filesData = try await reader.object(DynamoDBS3Location(bucket: location.bucket, key: filesKey))
        } catch let error as DynamoDBError where error.code == "NoSuchKey" && !folder.isEmpty && !filesKey.hasPrefix(folder) {
            filesData = try await reader.object(DynamoDBS3Location(bucket: location.bucket, key: folder + "/manifest-files.json"))
        }
        manifest.files = try files(from: filesData)
        return manifest
    }
}

/// A line of an export's data file: an item of a full export, or one change of an incremental export (the item's key,
/// and its images after and before the change; no new image for a deletion).
public struct DynamoDBExportRecord: Hashable, Sendable {
    public var item: DynamoDBItem?
    public var keys: DynamoDBItem?
    public var newImage: DynamoDBItem?
    public var oldImage: DynamoDBItem?
    /// When the change was written, in microseconds since 1970.
    public var writeTimestampMicros: Int?

    public init(item: DynamoDBItem? = nil, keys: DynamoDBItem? = nil, newImage: DynamoDBItem? = nil, oldImage: DynamoDBItem? = nil,
                writeTimestampMicros: Int? = nil) {
        self.item = item
        self.keys = keys
        self.newImage = newImage
        self.oldImage = oldImage
        self.writeTimestampMicros = writeTimestampMicros
    }

    /// The item it carries: a full export's item, or an incremental export's new image (nil for a deletion).
    public var currentItem: DynamoDBItem? { item ?? newImage }

    /// Whether it's an incremental export's deletion.
    public var isDeletion: Bool { item == nil && keys != nil && newImage == nil }
}

/// Reading an export's data files, which are gzip-compressed DynamoDB JSON lines.
public enum DynamoDBExportData {
    /// The records of one data file's bytes (gzip-compressed, or not), up to `limit`. Throws `DynamoDBValueError` for a
    /// line that doesn't read, and the decompressor's error for a damaged file.
    public static func records(in data: Data, name: String, limit: Int = .max) throws -> [DynamoDBExportRecord] {
        let bytes = [UInt8](data)
        let isGzip = bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B
        let source: any ChunkSource = isGzip ? GzipChunkSource(MemoryChunkSource(bytes), name: name) : MemoryChunkSource(bytes)
        var text: [UInt8] = []
        while let chunk = try source.nextChunk() { text += chunk }
        var records: [DynamoDBExportRecord] = []
        for (index, line) in text.split(separator: 0x0A).enumerated() where records.count < limit {
            let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            do {
                records.append(try record(Data(trimmed.utf8)))
            } catch {
                throw DynamoDBValueError("Line \(index + 1) of \(name) doesn’t read: \(error.message)")
            }
        }
        return records
    }

    /// One line of a data file. Throws `DynamoDBValueError` for one that doesn't read, or an Amazon Ion line.
    public static func record(_ line: Data) throws(DynamoDBValueError) -> DynamoDBExportRecord {
        if line.starts(with: Array("$ion".utf8)) {
            throw DynamoDBValueError("It’s Amazon Ion, which PuggleDB shows only for DynamoDB JSON exports.")
        }
        let json = try DynamoDBJSON.parse(line)
        if let item = json.wireMember("Item") { return DynamoDBExportRecord(item: try DynamoDBJSON.item(item, path: "")) }
        guard json.wireMember("Keys") != nil || json.wireMember("NewImage") != nil else {
            throw DynamoDBValueError("It has neither an item nor a change.")
        }
        return DynamoDBExportRecord(keys: try json.wireMember("Keys").map { value throws(DynamoDBValueError) in try DynamoDBJSON.item(value, path: "") },
                                    newImage: try json.wireMember("NewImage").map { value throws(DynamoDBValueError) in
                                        try DynamoDBJSON.item(value, path: "")
                                    },
                                    oldImage: try json.wireMember("OldImage").map { value throws(DynamoDBValueError) in
                                        try DynamoDBJSON.item(value, path: "")
                                    },
                                    writeTimestampMicros: json.wireMember("Metadata")?.wireMember("WriteTimestampMicros")?.wireMember("N")?.wireInt
                                        ?? json.wireMember("Metadata")?.wireMember("WriteTimestampMicros")?.wireInt)
    }
}
