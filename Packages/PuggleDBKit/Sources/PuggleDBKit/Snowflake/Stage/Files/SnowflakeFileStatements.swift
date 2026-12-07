import Foundation

/// How PUT goes about uploading: PUT's options.
public struct SnowflakeFileUploadOptions: Sendable, Hashable {
    /// Files that aren't compressed are gzipped on the way (and get ".gz" on their names).
    public var autoCompress: Bool
    /// How the files are compressed already: AUTO_DETECT (by name, then by content), NONE, or one of
    /// `sourceCompressions`.
    public var sourceCompression: String
    /// A file the stage already has is replaced; otherwise it's kept and the upload skipped.
    public var overwrite: Bool
    /// How many files, or parts of a big one, go at once: 1 to 99.
    public var parallel: Int

    public init(autoCompress: Bool = true, sourceCompression: String = "AUTO_DETECT", overwrite: Bool = false, parallel: Int = 4) {
        self.autoCompress = autoCompress
        self.sourceCompression = sourceCompression
        self.overwrite = overwrite
        self.parallel = parallel
    }

    /// SOURCE_COMPRESSION's values, as PUT writes them.
    public static let sourceCompressions = ["AUTO_DETECT", "GZIP", "BZ2", "BROTLI", "ZSTD", "DEFLATE", "RAW_DEFLATE", "NONE"]
}

/// PUT and GET as PuggleDB writes them, and the local paths a statement names.
public enum SnowflakeFileStatements {
    /// `PUT 'file:///Users/me/orders.csv' @SHOP.PUBLIC.RAW/2024/ AUTO_COMPRESS = TRUE …`: one file into a stage's folder.
    public static func put(_ file: URL, into folder: SnowflakeStageLocation, options: SnowflakeFileUploadOptions = SnowflakeFileUploadOptions()) -> String {
        let compression = options.sourceCompression.uppercased()
        return "PUT " + fileLiteral(file.path) + " " + folderSQL(folder)
            + " PARALLEL = \(min(99, max(1, options.parallel)))"
            + " AUTO_COMPRESS = " + (options.autoCompress ? "TRUE" : "FALSE")
            + " SOURCE_COMPRESSION = " + (SnowflakeFileUploadOptions.sourceCompressions.contains(compression) ? compression : "AUTO_DETECT")
            + " OVERWRITE = " + (options.overwrite ? "TRUE" : "FALSE")
    }

    /// `GET @SHOP.PUBLIC.RAW/2024/ 'file:///Users/me/Downloads/' PATTERN = '…'`: a stage's files (all those under a
    /// folder, or the ones `pattern` matches) into a folder on this Mac.
    public static func get(_ location: SnowflakeStageLocation, into folder: URL, pattern: String? = nil, parallel: Int = 10) -> String {
        var sql = "GET " + location.sql + " " + fileLiteral(folder.path.hasSuffix("/") ? folder.path : folder.path + "/")
            + " PARALLEL = \(min(99, max(1, parallel)))"
        if let pattern, !pattern.isEmpty { sql += " PATTERN = " + SnowflakeNames.literal(pattern) }
        return sql
    }

    /// The GETs that download the files and folders chosen in a stage's folder: a folder's everything under it, files
    /// by their exact names (those in one folder together), or with nothing chosen the whole folder.
    public static func gets(files: [SnowflakeStageFile], folders: [String], in location: SnowflakeStageLocation, into folder: URL,
                            parallel: Int = 10) -> [String] {
        guard !files.isEmpty || !folders.isEmpty else { return [get(location, into: folder, parallel: parallel)] }
        var statements = folders.map { path in
            get(location.at(path.hasSuffix("/") ? path : path + "/"), into: folder, parallel: parallel)
        }
        let byFolder = Dictionary(grouping: files) { location.at($0.path).parent?.path ?? "" }
        for path in byFolder.keys.sorted() {
            let names = (byFolder[path] ?? []).map(\.listedName).sorted()
            for start in stride(from: 0, to: names.count, by: 200) {
                let batch = names[start..<min(start + 200, names.count)]
                let pattern = "^(" + batch.map(SnowflakeStageFiles.regexEscaped).joined(separator: "|") + ")$"
                statements.append(get(location.at(path), into: folder, pattern: pattern, parallel: parallel))
            }
        }
        return statements
    }

    /// A stage's folder as PUT names it, ending with a slash so the files go in it: `@RAW/2024/`, `@~/`.
    static func folderSQL(_ folder: SnowflakeStageLocation) -> String {
        guard !folder.path.isEmpty else { return folder.stageReference }
        return folder.isFolder ? folder.sql : folder.at(folder.path + "/").sql
    }

    /// A local path as a statement writes it: `'file:///Users/me/My Files/a.csv'`.
    public static func fileLiteral(_ path: String) -> String {
        SnowflakeNames.literal("file://" + path)
    }

    /// The local path a PUT or GET names after `file://`, as written: "/Users/me/data/*.csv"; nil when it names none.
    public static func localPath(in sql: String) -> String? {
        localPathRange(in: sql).map { $0.path }
    }

    /// The statement with its local path made `name` alone (`file://orders.csv.gz`): the PUT that asks for one file's
    /// presigned URL. Nil when the statement names no local path.
    static func replacingLocalPath(in sql: String, with name: String) -> String? {
        guard let found = localPathRange(in: sql) else { return nil }
        let bare = name.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", "_", ".", "-": true
            default: false
            }
        }
        return sql.replacingCharacters(in: found.range, with: bare ? "file://" + name : fileLiteral(name))
    }

    /// Where a statement's `file://` path is: the whole literal when it's quoted, else the word; and the path itself.
    private static func localPathRange(in sql: String) -> (range: Range<String.Index>, path: String)? {
        guard let scheme = sql.range(of: "file://", options: .caseInsensitive) else { return nil }
        if scheme.lowerBound > sql.startIndex, sql[sql.index(before: scheme.lowerBound)] == "'" {
            let open = sql.index(before: scheme.lowerBound)
            var path = ""
            var index = scheme.upperBound
            while index < sql.endIndex {
                let character = sql[index]
                if character == "\\", sql.index(after: index) < sql.endIndex {
                    path.append(sql[sql.index(after: index)])
                    index = sql.index(index, offsetBy: 2)
                } else if character == "'" {
                    let next = sql.index(after: index)
                    if next < sql.endIndex, sql[next] == "'" {
                        path.append("'")
                        index = sql.index(after: next)
                    } else {
                        return (open..<next, path)
                    }
                } else {
                    path.append(character)
                    index = sql.index(after: index)
                }
            }
            return nil
        }
        var end = scheme.upperBound
        while end < sql.endIndex, !sql[end].isWhitespace, sql[end] != ";" { end = sql.index(after: end) }
        return (scheme.lowerBound..<end, String(sql[scheme.upperBound..<end]))
    }

    /// A local path with a leading `~` made the person's home folder (the real one, not the app's container); a path
    /// that names a host after `file://` (`localhost/…`) loses it.
    public static func expandingTilde(_ path: String) -> String {
        var path = path
        if path.lowercased().hasPrefix("localhost/") { path = String(path.dropFirst("localhost".count)) }
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return homeFolder + path.dropFirst()
    }

    /// The person's home folder.
    static var homeFolder: String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return String(cString: directory)
        }
        return NSHomeDirectory()
    }
}
