#if DEBUG
import Foundation
import PuggleDBKit

/// The made-up account's stages and file formats, with Snowflake's own columns: SHOP.PUBLIC's internal stage RAW (a
/// directory table, two files in 2024/ and a readme), its external stage EXPORTS (through a storage integration, a named
/// file format), the file formats CSV_FORMAT and JSON_LINES, the user's stage and ORDERS's table stage. SHOW, DESCRIBE,
/// LIST, REMOVE and a directory table's refresh need no warehouse; COPY and a SELECT of staged files get error 000606 in a
/// session without one. A load's second file fails on a value it can't read, so the results show both kinds of file.
extension SampleSnowflakeData {
    nonisolated static let stageColumns = ["created_on", "name", "database_name", "schema_name", "url", "has_credentials", "has_encryption_key", "owner",
                                           "comment", "region", "type", "cloud", "notification_channel", "storage_integration", "endpoint",
                                           "owner_role_type", "directory_enabled"]
    nonisolated static let describeStageColumns = ["parent_property", "property", "property_type", "property_value", "property_default"]
    nonisolated static let describeFormatColumns = ["property", "property_type", "property_value", "property_default"]
    nonisolated static let fileFormatColumns = ["created_on", "name", "database_name", "schema_name", "type", "owner", "comment", "format_options"]
    nonisolated static let loadColumns = ["file", "status", "rows_parsed", "rows_loaded", "error_limit", "errors_seen", "first_error", "first_error_line",
                                          "first_error_character", "first_error_column_name"]

    /// The stages' rows, by name.
    nonisolated static let stages: [String: [String: String]] = [
        "RAW": ["created_on": "2026-01-02 08:00:00.000 -0800", "name": "RAW", "database_name": "SHOP", "schema_name": "PUBLIC", "url": "",
                "has_credentials": "N", "has_encryption_key": "N", "owner": "SYSADMIN", "comment": "Files as they arrive", "type": "INTERNAL",
                "directory_enabled": "Y"],
        "EXPORTS": ["created_on": "2026-01-03 08:00:00.000 -0800", "name": "EXPORTS", "database_name": "SHOP", "schema_name": "PUBLIC",
                    "url": "s3://puggle-exports/out/", "has_credentials": "N", "has_encryption_key": "N", "owner": "SYSADMIN", "comment": "",
                    "type": "EXTERNAL", "storage_integration": "PUGGLE_EXPORTS", "directory_enabled": "N"],
    ]

    /// Each stage's files as LIST names them: a named internal stage's start with its name in lower case, an external
    /// one's with its URL, the user's and a table's are bare.
    nonisolated static let stagedFiles: [String: [(name: String, size: Int)]] = [
        "RAW": [("raw/2024/orders_1.csv", 2048), ("raw/2024/orders_2.csv", 1024), ("raw/readme.txt", 120)],
        "EXPORTS": [("s3://puggle-exports/out/part_0.parquet", 4096)],
        "~": [("notes.csv", 64)],
        "%ORDERS": [("orders_0.csv.gz", 512)],
    ]

    /// The made-up account's answer to a stage or file format statement; nil for any other statement.
    nonisolated static func stageAnswer(to text: String, upper: String, context: SnowflakeSessionContext) -> [RelationalEvent]? {
        let readsStagedFiles = upper.hasPrefix("SELECT ") && upper.contains("FROM @")
        let needsWarehouse = upper.hasPrefix("COPY INTO ") || readsStagedFiles
        if needsWarehouse, context.warehouse.isEmpty {
            return [.message(SnowflakeError(.noWarehouse, code: 606, sqlState: "57P03",
                                            message: "No active warehouse selected in the current session.  Select an active warehouse with the 'use warehouse' command.")
                .serverMessage)]
        }
        if upper.hasPrefix("SHOW STAGES") {
            let like = quoted(after: " LIKE ", in: text)?.uppercased()
            let rows = upper.contains("IN SCHEMA SHOP.PUBLIC") ? stages.keys.sorted().filter { like == nil || $0 == like }.compactMap { stages[$0] } : []
            return show(stageColumns, rows)
        }
        if upper.hasPrefix("SHOW FILE FORMATS") {
            let like = quoted(after: " LIKE ", in: text)?.uppercased()
            let formats = [["name": "CSV_FORMAT", "type": "CSV", "comment": "Pipes, one header line"], ["name": "JSON_LINES", "type": "JSON", "comment": ""]]
            let rows = upper.contains("IN SCHEMA SHOP.PUBLIC") ? formats.filter { like == nil || $0["name"] == like } : []
            return show(fileFormatColumns, rows.map { $0.merging(["database_name": "SHOP", "schema_name": "PUBLIC", "owner": "SYSADMIN",
                                                                  "created_on": "2026-01-02 08:00:00.000 -0800"]) { old, _ in old } })
        }
        if upper.hasPrefix("DESCRIBE STAGE ") || upper.hasPrefix("DESC STAGE ") { return describeStage(upper) }
        if upper.hasPrefix("DESCRIBE FILE FORMAT ") || upper.hasPrefix("DESC FILE FORMAT ") { return describeFormat(upper) }
        if upper.hasPrefix("LIST ") || upper.hasPrefix("LS ") {
            return show(["name", "size", "md5", "last_modified"], staged(text).map { file in
                ["name": file.name, "size": String(file.size), "md5": String(format: "%032x", file.size), "last_modified": "Tue, 21 Jan 2025 08:57:06 GMT"]
            })
        }
        if upper.hasPrefix("REMOVE ") || upper.hasPrefix("RM ") {
            return show(["name", "result"], staged(text).map { ["name": $0.name, "result": "removed"] })
        }
        if upper.hasPrefix("ALTER STAGE "), upper.contains(" REFRESH") {
            return show(["file", "status", "description"], [["file": "2024/orders_3.csv", "status": "REGISTERED_NEW", "description": "File registered successfully."]])
        }
        if upper.hasPrefix("COPY INTO @") {
            return show(["FILE_NAME", "FILE_SIZE", "ROW_COUNT"], [["FILE_NAME": "exports/data_0_0_0.csv.gz", "FILE_SIZE": "1024", "ROW_COUNT": "3"]])
        }
        if upper.hasPrefix("COPY INTO ") {
            if upper.contains("VALIDATION_MODE = RETURN_ERRORS") || upper.contains("VALIDATION_MODE = RETURN_ALL_ERRORS") {
                return show(["ERROR", "FILE", "LINE", "CHARACTER", "BYTE_OFFSET", "CATEGORY", "CODE", "SQL_STATE", "COLUMN_NAME", "ROW_NUMBER",
                             "ROW_START_LINE", "REJECTED_RECORD"], [[
                    "ERROR": "Numeric value 'abc' is not recognized", "FILE": "raw/2024/orders_2.csv", "LINE": "2", "CHARACTER": "5", "BYTE_OFFSET": "30",
                    "CATEGORY": "conversion", "CODE": "100038", "SQL_STATE": "22018", "COLUMN_NAME": "\"ORDERS\"[\"TOTAL\":3]", "ROW_NUMBER": "1",
                    "ROW_START_LINE": "2", "REJECTED_RECORD": "7,2,abc",
                ]])
            }
            return show(loadColumns, [
                ["file": "raw/2024/orders_1.csv", "status": "LOADED", "rows_parsed": "3", "rows_loaded": "3", "error_limit": "1", "errors_seen": "0"],
                ["file": "raw/2024/orders_2.csv", "status": "LOAD_FAILED", "rows_parsed": "2", "rows_loaded": "0", "error_limit": "1", "errors_seen": "1",
                 "first_error": "Numeric value 'abc' is not recognized", "first_error_line": "2", "first_error_character": "5",
                 "first_error_column_name": "\"ORDERS\"[\"TOTAL\":3]"],
            ])
        }
        if readsStagedFiles {
            return show(["ROW_NUMBER", "$1", "$2"], [["ROW_NUMBER": "1", "$1": "id", "$2": "total"], ["ROW_NUMBER": "2", "$1": "1", "$2": "25.00"]])
        }
        return nil
    }

    /// The files a LIST or REMOVE names: those under its location, matching its PATTERN.
    private nonisolated static func staged(_ text: String) -> [(name: String, size: Int)] {
        let words = text.split(whereSeparator: \.isWhitespace).dropFirst()
        guard var location = words.first.map(String.init) else { return [] }
        if location.hasPrefix("'") { location = quoted(after: "", in: String(text.drop { $0 != "'" })) ?? location }
        let reference = location.prefix { $0 != "/" }
        let path = location.dropFirst(reference.count).drop { $0 == "/" }
        let stage: String
        var listedPrefix = ""
        switch reference.uppercased() {
        case "@~": stage = "~"
        case "@SHOP.PUBLIC.%ORDERS": stage = "%ORDERS"
        case "@SHOP.PUBLIC.RAW": stage = "RAW"; listedPrefix = "raw/"
        case "@SHOP.PUBLIC.EXPORTS": stage = "EXPORTS"; listedPrefix = "s3://puggle-exports/out/"
        default: return []
        }
        let pattern = quoted(after: "PATTERN = ", in: text).flatMap { try? NSRegularExpression(pattern: "^(?:" + $0 + ")$") }
        return (stagedFiles[stage] ?? []).filter { file in
            guard file.name.hasPrefix(listedPrefix + path) else { return false }
            guard let pattern else { return true }
            return pattern.firstMatch(in: file.name, range: NSRange(file.name.startIndex..., in: file.name)) != nil
        }
    }

    /// The text of the string literal after `marker` (its quotes doubled back to one); nil when there's none.
    private nonisolated static func quoted(after marker: String, in text: String) -> String? {
        let start: String.Index
        if marker.isEmpty {
            start = text.startIndex
        } else {
            guard let range = text.range(of: marker, options: .caseInsensitive) else { return nil }
            start = range.upperBound
        }
        let rest = text[start...].drop { $0 == " " }
        guard rest.first == "'" else { return nil }
        var value = ""
        var index = rest.index(after: rest.startIndex)
        while index < rest.endIndex {
            let character = rest[index]
            index = rest.index(after: index)
            if character == "'" {
                if index < rest.endIndex, rest[index] == "'" {
                    value.append("'")
                    index = rest.index(after: index)
                    continue
                }
                return value
            }
            value.append(character)
        }
        return value
    }

    private nonisolated static func describeStage(_ upper: String) -> [RelationalEvent] {
        let name = upper.split(separator: ".").last.map(String.init) ?? ""
        func property(_ group: String, _ name: String, _ type: String, _ value: String, _ defaultValue: String) -> [String: String] {
            ["parent_property": group, "property": name, "property_type": type, "property_value": value, "property_default": defaultValue]
        }
        let common = [property("STAGE_COPY_OPTIONS", "ON_ERROR", "String", "ABORT_STATEMENT", "ABORT_STATEMENT"),
                      property("STAGE_COPY_OPTIONS", "PURGE", "Boolean", "false", "false"),
                      property("STAGE_COPY_OPTIONS", "FORCE", "Boolean", "false", "false")]
        switch name {
        case "RAW":
            return show(describeStageColumns, [
                property("STAGE_FILE_FORMAT", "TYPE", "String", "CSV", "CSV"),
                property("STAGE_FILE_FORMAT", "RECORD_DELIMITER", "String", "\\n", "\\n"),
                property("STAGE_FILE_FORMAT", "FIELD_DELIMITER", "String", ",", ","),
                property("STAGE_FILE_FORMAT", "SKIP_HEADER", "Integer", "1", "0"),
                property("STAGE_FILE_FORMAT", "NULL_IF", "List", "[\\\\N]", "[\\\\N]"),
                property("STAGE_FILE_FORMAT", "TRIM_SPACE", "Boolean", "false", "false"),
            ] + common + [
                property("STAGE_LOCATION", "URL", "String", "", ""),
                property("DIRECTORY", "ENABLE", "Boolean", "true", "false"),
                property("DIRECTORY", "AUTO_REFRESH", "Boolean", "false", "false"),
            ])
        case "EXPORTS":
            return show(describeStageColumns, [
                property("STAGE_FILE_FORMAT", "FORMAT_NAME", "String", "SHOP.PUBLIC.CSV_FORMAT", ""),
            ] + common + [
                property("STAGE_LOCATION", "URL", "String", "[\"s3://puggle-exports/out/\"]", ""),
                property("STAGE_INTEGRATION", "STORAGE_INTEGRATION", "String", "PUGGLE_EXPORTS", ""),
                property("DIRECTORY", "ENABLE", "Boolean", "false", "false"),
            ])
        default:
            return [.message(SnowflakeError(.other, code: 2003, sqlState: "02000",
                                            message: "SQL compilation error:\nStage 'SHOP.PUBLIC.\(name)' does not exist or not authorized.").serverMessage)]
        }
    }

    private nonisolated static func describeFormat(_ upper: String) -> [RelationalEvent] {
        let name = upper.split(separator: ".").last.map(String.init) ?? ""
        func property(_ name: String, _ type: String, _ value: String, _ defaultValue: String) -> [String: String] {
            ["property": name, "property_type": type, "property_value": value, "property_default": defaultValue]
        }
        switch name {
        case "CSV_FORMAT":
            return show(describeFormatColumns, [
                property("TYPE", "String", "CSV", "CSV"), property("RECORD_DELIMITER", "String", "\\n", "\\n"), property("FIELD_DELIMITER", "String", "|", ","),
                property("SKIP_HEADER", "Integer", "1", "0"), property("NULL_IF", "List", "[\\\\N]", "[\\\\N]"), property("TRIM_SPACE", "Boolean", "false", "false"),
                property("COMPRESSION", "String", "AUTO", "AUTO"),
            ])
        case "JSON_LINES":
            return show(describeFormatColumns, [
                property("TYPE", "String", "JSON", "CSV"), property("COMPRESSION", "String", "AUTO", "AUTO"),
                property("STRIP_OUTER_ARRAY", "Boolean", "true", "false"), property("NULL_IF", "List", "[]", "[]"),
            ])
        default:
            return [.message(SnowflakeError(.other, code: 2003, sqlState: "02000",
                                            message: "SQL compilation error:\nFile format 'SHOP.PUBLIC.\(name)' does not exist or not authorized.").serverMessage)]
        }
    }
}
#endif
