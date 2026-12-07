import Foundation

/// A file in a stage, as LIST lists it.
public struct SnowflakeStageFile: Hashable, Sendable, Identifiable {
    /// Its path in the stage: "2024/01/orders.csv.gz".
    public var path: String
    /// Its name as LIST gave it: an internal stage's files start with the stage's name ("raw/2024/orders.csv.gz"), an
    /// external stage's with its URL; the user's and a table's stage give the path alone.
    public var listedName: String
    /// Its size in bytes.
    public var size: Int64
    /// The hash LIST gives: an internal stage file's MD5, an external one's ETag; "" when there's none.
    public var md5: String
    /// When it was last changed, as LIST says; nil when it doesn't.
    public var lastModified: Date?

    public init(path: String, listedName: String? = nil, size: Int64, md5: String = "", lastModified: Date? = nil) {
        self.path = path
        self.listedName = listedName ?? path
        self.size = size
        self.md5 = md5
        self.lastModified = lastModified
    }

    public var id: String { path }

    /// Its name, without the folders it's in.
    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// A folder in a stage: what the files whose paths start with it have together.
public struct SnowflakeStageFolder: Hashable, Sendable, Identifiable {
    /// Its path in the stage, ending with "/": "2024/01/".
    public var path: String
    /// The files in it, in its folders too.
    public var fileCount: Int
    /// Their sizes added up, in bytes.
    public var size: Int64
    /// When the latest of them was changed.
    public var lastModified: Date?

    public var id: String { path }

    /// Its name, without its slash or the folders it's in.
    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// What one folder of a stage holds: the folders and files right in it, made from the files LIST found under it.
public struct SnowflakeStageListing: Hashable, Sendable {
    /// The folder's path ("" for the stage's top).
    public var folder: String
    /// The folders in it, by name.
    public var folders: [SnowflakeStageFolder]
    /// The files right in it, by name.
    public var files: [SnowflakeStageFile]
    /// LIST found more files than PuggleDB reads at once (`SnowflakeStageFiles.listLimit`): only the first are here.
    public var isPartial: Bool

    /// The folder's listing from `files`, every file under it (others are left out).
    public init(files: [SnowflakeStageFile], in folder: String, isPartial: Bool = false) {
        let folder = SnowflakeStageLocation.normalized(folder.isEmpty || folder.hasSuffix("/") ? folder : folder + "/")
        self.folder = folder
        self.isPartial = isPartial
        var direct: [SnowflakeStageFile] = []
        var folders: [String: SnowflakeStageFolder] = [:]
        for file in files where file.path.hasPrefix(folder) && file.path.count > folder.count {
            let rest = file.path.dropFirst(folder.count)
            if let slash = rest.firstIndex(of: "/") {
                let path = folder + rest[..<slash] + "/"
                var entry = folders[path] ?? SnowflakeStageFolder(path: path, fileCount: 0, size: 0, lastModified: nil)
                entry.fileCount += 1
                entry.size += file.size
                if let date = file.lastModified, entry.lastModified.map({ date > $0 }) ?? true { entry.lastModified = date }
                folders[path] = entry
            } else {
                direct.append(file)
            }
        }
        self.folders = folders.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.files = direct.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every file under the folder, in its folders too.
    public var totalFiles: Int { files.count + folders.reduce(0) { $0 + $1.fileCount } }

    /// Their sizes added up, in bytes.
    public var totalSize: Int64 { files.reduce(0) { $0 + $1.size } + folders.reduce(0) { $0 + $1.size } }
}

/// What's in a stage and what changes it without a warehouse: LIST, REMOVE, and refreshing a directory table.
public enum SnowflakeStageFiles {
    /// The most files one LIST reads; a stage with more shows the first ones and says so.
    public static let listLimit = 100_000
    /// The most files one REMOVE names; more go in more statements.
    static let removeBatch = 200

    // MARK: LIST

    /// `LIST @stage/path/`, with a PATTERN when there's one: a regular expression the whole name must match, as
    /// Snowflake reads it (`.*[.]csv`).
    public static func listSQL(_ location: SnowflakeStageLocation, pattern: String? = nil) -> String {
        var sql = "LIST " + location.sql
        if let pattern = pattern?.trimmingCharacters(in: .whitespacesAndNewlines), !pattern.isEmpty {
            sql += " PATTERN = " + SnowflakeNames.literal(pattern)
        }
        return sql
    }

    /// The files LIST finds under a location (in its folders too, as LIST goes all the way down), at most `listLimit`,
    /// and whether there were more. `url` is an external stage's URL (SHOW STAGES' `url`), which LIST starts its names
    /// with.
    public static func list(_ location: SnowflakeStageLocation, url: String? = nil, pattern: String? = nil, session: any RelationalSession,
                            database: String) async throws -> (files: [SnowflakeStageFile], isPartial: Bool) {
        let options = RelationalExecuteOptions(maxRows: listLimit + 1)
        let result = try await session.execute(listSQL(location, pattern: pattern), parameters: [], in: database, options: options).last
            ?? RelationalResult()
        let found = files(columns: result.columns.map(\.name), rows: result.rows, stage: location.stage, url: url)
        return (Array(found.prefix(listLimit)), found.count > listLimit)
    }

    /// A LIST result's files: its `name`, `size`, `md5` and `last_modified`, each name made a path in the stage.
    public static func files(columns: [String], rows: [RelationalRow], stage: SnowflakeStageLocation.Stage, url: String? = nil) -> [SnowflakeStageFile] {
        let columns = columns.map { $0.lowercased() }
        return rows.compactMap { row in
            let listed = SnowflakeShowRow(columns: columns, row: row)
            guard let name = listed["name"], !name.isEmpty else { return nil }
            return SnowflakeStageFile(path: path(ofListed: name, in: stage, url: url), listedName: name, size: listed.int64("size") ?? 0,
                                      md5: listed["md5"] ?? "", lastModified: listed["last_modified"].flatMap(date))
        }
    }

    /// A name LIST gives, as a path in the stage: an internal named stage's start with the stage's name (in lower case),
    /// an external one's with its URL; the user's and a table's stage give the path itself.
    public static func path(ofListed name: String, in stage: SnowflakeStageLocation.Stage, url: String?) -> String {
        guard case .named(let ref) = stage else { return name }
        if let url = url?.trimmingCharacters(in: .whitespaces), !url.isEmpty {
            let base = url.hasSuffix("/") ? url : url + "/"
            if name.lowercased().hasPrefix(base.lowercased()) { return String(name.dropFirst(base.count)) }
            // Written another way than the stage's URL (another host for the same place): past the scheme and the
            // first part (the bucket or account), then past the URL's own folders when the name has them.
            guard let scheme = name.range(of: "://") else { return name }
            var rest = name[scheme.upperBound...].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).dropFirst().first ?? ""
            let folders = (base.range(of: "://").map { base[$0.upperBound...] } ?? "").split(separator: "/").dropFirst().joined(separator: "/")
            if !folders.isEmpty, rest.lowercased().hasPrefix(folders.lowercased() + "/") { rest = rest.dropFirst(folders.count + 1) }
            return String(rest)
        }
        guard let slash = name.firstIndex(of: "/") else { return name }
        let first = name[..<slash]
        return first.lowercased() == ref.name.lowercased() ? String(name[name.index(after: slash)...]) : name
    }

    /// LIST's `last_modified`, as HTTP writes dates: "Tue, 21 Jan 2025 08:57:06 GMT".
    public static func date(_ text: String) -> Date? {
        let parts = text.replacingOccurrences(of: ",", with: " ").split(separator: " ").map(String.init)
        guard parts.count >= 5, let day = Int(parts[1]), let year = Int(parts[3]) else { return nil }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let month = months.firstIndex(of: parts[2].prefix(3).lowercased()) else { return nil }
        let time = parts[4].split(separator: ":").compactMap { Int($0) }
        guard time.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "GMT") ?? .gmt
        return calendar.date(from: DateComponents(year: year, month: month + 1, day: day, hour: time[0], minute: time[1], second: time[2]))
    }

    // MARK: REMOVE

    /// The statements that remove files and folders from a stage: a folder's everything under it
    /// (`REMOVE @RAW/2024/`), files by their exact names, those in one folder together
    /// (`REMOVE @RAW/2024/ PATTERN = '^(raw/2024/a[.]csv|…)$'`), so a file whose name starts with another's stays.
    public static func removeStatements(files: [SnowflakeStageFile], folders: [String], in stage: SnowflakeStageLocation.Stage) -> [String] {
        var statements = folders.map { folder in
            "REMOVE " + SnowflakeStageLocation(stage, path: folder.hasSuffix("/") ? folder : folder + "/").sql
        }
        let byFolder = Dictionary(grouping: files) { SnowflakeStageLocation(stage, path: $0.path).parent?.path ?? "" }
        for folder in byFolder.keys.sorted() {
            let names = (byFolder[folder] ?? []).map(\.listedName).sorted()
            for start in stride(from: 0, to: names.count, by: removeBatch) {
                let batch = names[start..<min(start + removeBatch, names.count)]
                let pattern = "^(" + batch.map(regexEscaped).joined(separator: "|") + ")$"
                statements.append("REMOVE " + SnowflakeStageLocation(stage, path: folder).sql + " PATTERN = " + SnowflakeNames.literal(pattern))
            }
        }
        return statements
    }

    /// Text a regular expression matches exactly: each character that means something to one in brackets (`[.]`), and
    /// a backslash or caret escaped.
    public static func regexEscaped(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case ".", "*", "+", "?", "(", ")", "{", "}", "|", "$", "[": result += "[" + String(character) + "]"
            case "]": result += "\\]"
            case "\\": result += "\\\\"
            case "^": result += "\\^"
            default: result.append(character)
            }
        }
        return result
    }

    /// How many files REMOVE's results say it removed (its rows whose `result` is "removed").
    public static func removedCount(columns: [String], rows: [RelationalRow]) -> Int {
        let columns = columns.map { $0.lowercased() }
        guard columns.contains("result") else { return rows.count }
        return rows.filter { SnowflakeShowRow(columns: columns, row: $0)["result"]?.lowercased() == "removed" }.count
    }

    // MARK: Directory tables

    /// `ALTER STAGE … REFRESH`: the directory table reads the stage's files again (under `subpath` only, when there's
    /// one).
    public static func refreshSQL(_ stage: RelationalObjectRef, subpath: String = "") -> String {
        var sql = "ALTER STAGE " + SnowflakeNames.qualified(stage) + " REFRESH"
        let path = SnowflakeStageLocation.normalized(subpath)
        if !path.isEmpty { sql += " SUBPATH = " + SnowflakeNames.literal(path) }
        return sql
    }

    /// What a refresh did, in a sentence: "2 files added, 1 updated and 1 removed." from its rows' `status`
    /// (REGISTERED_NEW, REGISTERED_UPDATE, UNREGISTERED).
    public static func refreshSummary(columns: [String], rows: [RelationalRow]) -> String {
        let columns = columns.map { $0.lowercased() }
        var added = 0, updated = 0, removed = 0
        for row in rows {
            let status = (SnowflakeShowRow(columns: columns, row: row)["status"] ?? "").uppercased()
            if status.contains("UNREGISTER") || status.contains("REMOVE") || status.contains("DELETE") {
                removed += 1
            } else if status.contains("UPDATE") {
                updated += 1
            } else if status.contains("NEW") || status.contains("REGISTER") {
                added += 1
            }
        }
        guard added + updated + removed > 0 else { return "The directory table already listed every file." }
        let parts = [(added, "added"), (updated, "updated"), (removed, "removed")].filter { $0.0 > 0 }
        let noun = parts[0].0 == 1 ? "file" : "files"
        var words = parts.enumerated().map { index, part in index == 0 ? "\(part.0.formatted()) \(noun) \(part.1)" : "\(part.0.formatted()) \(part.1)" }
        let last = words.removeLast()
        return (words.isEmpty ? last : words.joined(separator: ", ") + " and " + last) + "."
    }
}
