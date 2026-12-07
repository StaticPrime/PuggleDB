#if DEBUG
import Foundation
import os
import PuggleDBKit

/// What the made-up Snowflake account answers for PUT and GET: the result PuggleDB's client gives once the files have
/// moved, for the files Upload Files… and Download… hand it (`SnowflakeFileTransferJob`), each file's progress reported.
/// It keeps what was uploaded (a file uploaded again without OVERWRITE is skipped); GET downloads the files the stages
/// list (`stagedFiles`), which aren't written anywhere. A console's PUT or GET, which has no job, is refused: the
/// made-up account has nobody to ask for files.
nonisolated extension SampleSnowflakeData {
    /// The files uploaded since the app started: each one's stage folder and name ("@~/in/|orders.csv.gz").
    private static let uploaded = OSAllocatedUnfairLock(initialState: Set<String>())

    /// The answer to PUT or GET; nil for any other statement.
    static func filesAnswer(to text: String, upper: String) -> [RelationalEvent]? {
        if upper.hasPrefix("PUT ") { return putAnswer(text, upper: upper) }
        if upper.hasPrefix("GET ") { return getAnswer(text) }
        return nil
    }

    private static func putAnswer(_ text: String, upper: String) -> [RelationalEvent] {
        guard let job = SnowflakeFileTransferJob.current, !job.uploads.isEmpty else { return [nobodyToAsk("PUT uploads files")] }
        var rest = Substring(text.dropFirst(4))
        _ = literal(&rest)
        let folder = token(&rest) ?? "@~"
        let gzips = !upper.contains("AUTO_COMPRESS = FALSE")
        let overwrites = upper.contains("OVERWRITE = TRUE")
        var rows: [RelationalRow] = []
        for file in job.uploads {
            let name = file.lastPathComponent
            let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let compressed = name.lowercased().hasSuffix(".gz")
            let target = compressed || !gzips ? name : name + ".gz"
            let targetSize = compressed || !gzips ? size : max(20, size / 3)
            let compression = compressed || gzips ? "GZIP" : "NONE"
            let isNew = uploaded.withLock { $0.insert(folder + "|" + target).inserted }
            job.progress?(SnowflakeFileTransferProgress(file: file.path, phase: .sending, bytesDone: targetSize / 2, bytesTotal: targetSize))
            if isNew || overwrites {
                job.progress?(SnowflakeFileTransferProgress(file: file.path, phase: .finished, bytesDone: targetSize, bytesTotal: targetSize,
                                                            status: SnowflakeFileResults.uploaded, message: ""))
                rows.append([name, target, String(size), String(targetSize), compressed ? "GZIP" : "NONE", compression, SnowflakeFileResults.uploaded, ""])
            } else {
                let message = "Skipped: the stage already has a file named “\(target)”. PUT with OVERWRITE = TRUE replaces it."
                job.progress?(SnowflakeFileTransferProgress(file: file.path, phase: .finished, status: SnowflakeFileResults.skipped, message: message))
                rows.append([name, target, String(size), "0", compressed ? "GZIP" : "NONE", compression, SnowflakeFileResults.skipped, message])
            }
        }
        return fileResult(SnowflakeFileResults.uploadColumns, rows)
    }

    private static func getAnswer(_ text: String) -> [RelationalEvent] {
        guard let job = SnowflakeFileTransferJob.current, job.downloadFolder != nil else { return [nobodyToAsk("GET downloads into a folder")] }
        var rest = Substring(text.dropFirst(4))
        let location = token(&rest) ?? "@~"
        _ = literal(&rest)
        // The stage ("@SHOP.PUBLIC.RAW/2024/" is RAW) and the path in it ("2024/"); a named stage's files are listed with
        // its name in front ("raw/2024/orders_1.csv").
        let parts = location.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let stage = String(parts[0].dropFirst().split(separator: ".").last ?? "~").uppercased()
        let path = parts.count > 1 ? String(parts[1]) : ""
        let prefix = stage == "~" || stage.hasPrefix("%") ? "" : stage.lowercased() + "/"
        var pattern: NSRegularExpression?
        if let range = rest.range(of: "PATTERN = ", options: .caseInsensitive) {
            var tail = rest[range.upperBound...]
            // Snowflake matches PATTERN against the whole name, as LIST gives it.
            pattern = literal(&tail).flatMap { try? NSRegularExpression(pattern: "^(?:" + $0 + ")$") }
        }
        let below = job.keepsFoldersBelow?.path
        var rows: [RelationalRow] = []
        for file in stagedFiles[stage] ?? [] where file.name.hasPrefix(prefix) {
            let inStage = String(file.name.dropFirst(prefix.count))
            guard inStage.hasPrefix(path) else { continue }
            if let pattern, pattern.firstMatch(in: file.name, range: NSRange(file.name.startIndex..., in: file.name)) == nil { continue }
            let saved = below.map { String(inStage.dropFirst(inStage.hasPrefix($0) ? $0.count : 0)) } ?? String(inStage.split(separator: "/").last ?? "")
            let size = Int64(file.size)
            job.progress?(SnowflakeFileTransferProgress(file: saved, phase: .receiving, bytesDone: size / 2, bytesTotal: size))
            job.progress?(SnowflakeFileTransferProgress(file: saved, phase: .finished, bytesDone: size, bytesTotal: size,
                                                        status: SnowflakeFileResults.downloaded, message: ""))
            rows.append([saved, String(size), SnowflakeFileResults.downloaded, ""])
        }
        return fileResult(SnowflakeFileResults.downloadColumns, rows)
    }

    private static func nobodyToAsk(_ what: String) -> RelationalEvent {
        .message(RelationalMessage(severity: .error, message: "\(what) the person using PuggleDB chooses, and the made-up account has nobody to ask."))
    }

    /// A quoted literal at the start of `text` (after spaces), its quotes doubled inside; nil when there's none.
    private static func literal(_ text: inout Substring) -> String? {
        text = text.drop(while: \.isWhitespace)
        guard text.first == "'" else { return nil }
        var value = ""
        var index = text.index(after: text.startIndex)
        while index < text.endIndex {
            let character = text[index]
            index = text.index(after: index)
            if character == "'" {
                guard index < text.endIndex, text[index] == "'" else {
                    text = text[index...]
                    return value
                }
                index = text.index(after: index)
            }
            value.append(character)
        }
        text = text[text.endIndex...]
        return value
    }

    /// The location at the start of `text` (after spaces): a word, or a quoted literal.
    private static func token(_ text: inout Substring) -> String? {
        text = text.drop(while: \.isWhitespace)
        if text.first == "'" { return literal(&text) }
        let word = text.prefix { !$0.isWhitespace }
        text = text.dropFirst(word.count)
        return word.isEmpty ? nil : String(word)
    }

    private static func fileResult(_ names: [String], _ rows: [RelationalRow]) -> [RelationalEvent] {
        let columns = names.map { name in
            RelationalColumn(name: name, type: ["source_size", "target_size", "size"].contains(name) ? RelationalColumnType(name: "NUMBER(38,0)", category: .integer)
                : RelationalColumnType(name: "VARCHAR", category: .text))
        }
        return [.columns(columns), .rows(RelationalRowBatch(rows: rows)), .resultEnded(rowCount: rows.count, summary: rows.count == 1 ? "1 row" : "\(rows.count) rows")]
    }
}
#endif
