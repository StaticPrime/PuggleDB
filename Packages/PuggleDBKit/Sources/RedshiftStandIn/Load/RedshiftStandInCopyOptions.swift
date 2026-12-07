import Foundation

/// A COPY's options, read and checked as Redshift's reference describes them (dg/copy-parameters-data-format.html,
/// dg/copy-parameters-data-conversion.html, dg/copy-parameters-data-load.html, dg/copy-parameters-file-compression.html,
/// dg/copy-parameters-data-source-s3.html).
struct RedshiftStandInCopyOptions: Sendable, Equatable {
    /// How the files' rows are written.
    enum Format: Sendable, Equatable {
        /// Fields separated by DELIMITER ('|' unless given), as Redshift's default text format.
        case text
        /// CSV: fields in QUOTE characters may hold the delimiter, quotes (doubled) and line breaks.
        case csv
        /// FIXEDWIDTH 'label:width,…': each field this many characters.
        case fixedWidth([Int])
        /// JSON 'auto' or 'auto ignorecase': one object a row, its names matched to the columns.
        case json(ignoresCase: Bool)

        /// The format's name in the load history ("Text", "CSV", "JSON").
        var historyName: String {
            switch self {
            case .text, .fixedWidth: "Text"
            case .csv: "CSV"
            case .json: "JSON"
            }
        }
    }

    var format: Format = .text
    /// DELIMITER's bytes: '|' for text, ',' for CSV unless given; it may be several characters.
    var delimiter: [UInt8] = Array("|".utf8)
    /// CSV's QUOTE character.
    var quote = UInt8(ascii: "\"")
    var escape = false
    var removeQuotes = false
    /// NULL AS's bytes: '\N' unless given.
    var nullAs: [UInt8] = Array("\\N".utf8)
    var nullAsGiven = false
    var emptyAsNull = false
    var blanksAsNull = false
    var fillRecord = false
    var ignoreBlankLines = false
    var ignoreHeader = 0
    var trimBlanks = false
    var truncateColumns = false
    /// ACCEPTINVCHARS's replacement character ('?' unless given); nil without ACCEPTINVCHARS.
    var invalidCharacterReplacement: UInt8?
    var dateFormat: RedshiftStandInDateTimeFormat = .standard
    var timeFormat: RedshiftStandInDateTimeFormat = .standard
    var acceptAnyDate = false
    var roundsDecimals = false
    var explicitIDs = false
    /// MAXERROR: the load fails once this many rows (at least one) can't be loaded.
    var maxErrors = 0
    var ignoresAllErrors = false
    var noLoad = false
    var gzip = false
    /// ENCODING ISO88591: the files are ISO-8859-1, read into UTF-8.
    var latin1 = false
    var manifest = false
    var region: String?

    /// MAXERROR's largest value: a larger one is taken as this (dg/copy-parameters-data-load.html).
    static let maxErrorLimit = 100_000

    init() {}

    /// How many rows that can't be loaded fail the load: MAXERROR, at least one ("Set this value to 0 or 1 if you want
    /// the load to fail as soon as the first error occurs"), or never with IGNOREALLERRORS.
    var failingErrorCount: Int {
        ignoresAllErrors ? Int.max : max(1, min(maxErrors, Self.maxErrorLimit))
    }

    /// Reads a COPY's options, throwing a problem in Redshift's words for options that don't go together and the
    /// stand-in's own sentence for those it can't play.
    static func read(_ options: [RedshiftStandInLoadOption]) throws -> RedshiftStandInCopyOptions {
        var result = RedshiftStandInCopyOptions()
        var seen: [String] = []
        var formatName: String?
        var delimiter: [UInt8]?
        var quote: UInt8?
        func setFormat(_ format: Format, named name: String) throws {
            if let formatName { throw RedshiftStandInLoadSentences.incompatible(formatName, name) }
            formatName = name
            result.format = format
        }
        for option in options {
            let name = option.name.uppercased()
            guard !seen.contains(name) else { throw RedshiftStandInLoadSentences.redundantOptions }
            seen.append(name)
            let value = option.value
            switch name {
            case "CSV":
                try setFormat(.csv, named: "CSV")
                if let value { quote = try quoteCharacter(value) }
            case "QUOTE":
                quote = try quoteCharacter(value ?? "")
            case "JSON":
                let argument = value ?? "auto"
                switch argument.lowercased() {
                case "auto": try setFormat(.json(ignoresCase: false), named: "JSON")
                case "auto ignorecase": try setFormat(.json(ignoresCase: true), named: "JSON")
                case "noshred": throw RedshiftStandInLoadProblem.gap("COPY FORMAT AS JSON 'noshred'")
                case let path where path.hasPrefix("s3://"): throw RedshiftStandInLoadProblem.gap("COPY with a JSONPaths file")
                default: throw RedshiftStandInLoadSentences.invalidArgument("JSON", argument, "it's 'auto', 'auto ignorecase', 'noshred' or an Amazon S3 path")
                }
            case "FIXEDWIDTH":
                try setFormat(.fixedWidth(try widths(value ?? "")), named: "FIXEDWIDTH")
            case "AVRO", "PARQUET", "ORC", "SHAPEFILE":
                throw RedshiftStandInLoadProblem.gap("COPY FORMAT AS \(name)")
            case "DELIMITER":
                let bytes = delimiterBytes(value ?? "")
                guard !bytes.isEmpty, !bytes.contains(0x0A) else {
                    throw RedshiftStandInLoadSentences.invalidArgument("DELIMITER", value ?? "", "it's one or more characters other than a line feed")
                }
                delimiter = bytes
            case "ESCAPE": result.escape = true
            case "REMOVEQUOTES": result.removeQuotes = true
            case "NULL AS":
                // NULL AS '\\0' and NULL AS '\\000' stand for a field holding only NUL, however the SQL decoded them.
                result.nullAs = ["\\0", "\\000", "\0"].contains(value ?? "") ? [0] : Array((value ?? "").utf8)
                result.nullAsGiven = true
            case "EMPTYASNULL": result.emptyAsNull = true
            case "BLANKSASNULL": result.blanksAsNull = true
            case "FILLRECORD": result.fillRecord = true
            case "IGNOREBLANKLINES": result.ignoreBlankLines = true
            case "IGNOREHEADER":
                guard let count = Int(value ?? ""), count >= 0 else {
                    throw RedshiftStandInLoadSentences.invalidArgument("IGNOREHEADER", value ?? "", "it's a number of rows, 0 or more")
                }
                result.ignoreHeader = count
            case "TRIMBLANKS": result.trimBlanks = true
            case "TRUNCATECOLUMNS": result.truncateColumns = true
            case "ACCEPTINVCHARS":
                let replacement = Array((value ?? "?").utf8)
                guard replacement.count == 1, replacement[0] != 0, replacement[0] < 0x80 else {
                    throw RedshiftStandInLoadSentences.invalidArgument("ACCEPTINVCHARS", value ?? "", "it's one ASCII character other than NUL")
                }
                result.invalidCharacterReplacement = replacement[0]
            case "DATEFORMAT":
                result.dateFormat = try RedshiftStandInDateTimeFormat(value ?? "", option: "DATEFORMAT")
            case "TIMEFORMAT":
                result.timeFormat = try RedshiftStandInDateTimeFormat(value ?? "", option: "TIMEFORMAT")
            case "ACCEPTANYDATE": result.acceptAnyDate = true
            case "ROUNDEC": result.roundsDecimals = true
            case "EXPLICIT_IDS": result.explicitIDs = true
            case "MAXERROR":
                guard let count = Int(value ?? ""), count >= 0 else {
                    throw RedshiftStandInLoadSentences.invalidArgument("MAXERROR", value ?? "", "it's a number of errors, 0 or more")
                }
                result.maxErrors = min(count, maxErrorLimit)
            case "IGNOREALLERRORS": result.ignoresAllErrors = true
            case "NOLOAD": result.noLoad = true
            case "COMPUPDATE":
                guard value == nil || ["PRESET", "ON", "TRUE", "OFF", "FALSE"].contains(value?.uppercased() ?? "") else {
                    throw RedshiftStandInLoadSentences.invalidArgument("COMPUPDATE", value ?? "", "it's PRESET, ON, TRUE, OFF or FALSE")
                }
            case "STATUPDATE":
                guard value == nil || ["ON", "TRUE", "OFF", "FALSE"].contains(value?.uppercased() ?? "") else {
                    throw RedshiftStandInLoadSentences.invalidArgument("STATUPDATE", value ?? "", "it's ON, TRUE, OFF or FALSE")
                }
            case "COMPROWS":
                guard let rows = Int(value ?? ""), (1000...2_147_483_647).contains(rows) else {
                    throw RedshiftStandInLoadSentences.invalidArgument("COMPROWS", value ?? "", "it's from 1000 to 2147483647")
                }
            case "GZIP": result.gzip = true
            case "BZIP2", "LZOP", "ZSTD":
                throw RedshiftStandInLoadProblem.gap("COPY of \(name) files")
            case "MANIFEST": result.manifest = true
            case "REGION": result.region = value
            case "ENCODING":
                switch (value ?? "").uppercased() {
                case "UTF8", "UTF-8": break
                case "ISO88591": result.latin1 = true
                case "UTF16", "UTF16LE", "UTF16BE": throw RedshiftStandInLoadProblem.gap("COPY with ENCODING \(value ?? "")")
                default: throw RedshiftStandInLoadSentences.invalidArgument("ENCODING", value ?? "", "it's UTF8, UTF16, UTF16LE, UTF16BE or ISO88591")
                }
            default:
                throw RedshiftStandInLoadProblem.gap("COPY with \(name)")
            }
        }
        try result.check(formatName: formatName, seen: seen, delimiter: delimiter, quote: quote)
        return result
    }

    /// Applies DELIMITER and QUOTE, and refuses the combinations Redshift's reference rules out.
    private mutating func check(formatName: String?, seen: [String], delimiter: [UInt8]?, quote: UInt8?) throws {
        func refuse(_ first: String, with others: [String]) throws {
            if let other = others.first(where: { seen.contains($0) }) { throw RedshiftStandInLoadSentences.incompatible(first, other) }
        }
        switch format {
        case .csv:
            try refuse("CSV", with: ["REMOVEQUOTES", "ESCAPE"])
        case .fixedWidth:
            try refuse("FIXEDWIDTH", with: ["DELIMITER", "ESCAPE"])
        case .json:
            try refuse("JSON", with: ["DELIMITER", "ESCAPE", "FILLRECORD", "IGNOREBLANKLINES", "NULL AS", "REMOVEQUOTES"])
        case .text:
            break
        }
        if quote != nil, format != .csv { throw RedshiftStandInLoadSentences.needs("QUOTE", "CSV") }
        if ignoresAllErrors, seen.contains("MAXERROR") { throw RedshiftStandInLoadSentences.incompatible("IGNOREALLERRORS", "MAXERROR") }
        if let quote { self.quote = quote }
        if let delimiter {
            self.delimiter = delimiter
        } else if format == .csv {
            self.delimiter = Array(",".utf8)
        }
        if format == .csv, self.delimiter.contains(self.quote) {
            throw RedshiftStandInLoadSentences.incompatible("DELIMITER", "a QUOTE character it holds")
        }
    }

    /// CSV's quote character: one ASCII character, not a line break.
    private static func quoteCharacter(_ value: String) throws -> UInt8 {
        let bytes = Array(value.utf8)
        guard bytes.count == 1, bytes[0] < 0x80, bytes[0] != 0x0A, bytes[0] != 0x0D else {
            throw RedshiftStandInLoadSentences.invalidArgument("QUOTE", value, "it's one ASCII character")
        }
        return bytes[0]
    }

    /// DELIMITER's bytes: the text's, or the byte an octal `\ddd` names.
    static func delimiterBytes(_ value: String) -> [UInt8] {
        let bytes = Array(value.utf8)
        if bytes.count == 4, bytes[0] == UInt8(ascii: "\\"), bytes[1...].allSatisfy({ (0x30...0x37).contains($0) }) {
            let number = bytes[1...].reduce(0) { $0 * 8 + Int($1 - 0x30) }
            if number < 256 { return [UInt8(number)] }
        }
        return bytes
    }

    /// FIXEDWIDTH's widths: 'label:width,label:width,…' in the columns' order.
    static func widths(_ spec: String) throws -> [Int] {
        let pairs = spec.split(separator: ",", omittingEmptySubsequences: false)
        var widths: [Int] = []
        for pair in pairs {
            let parts = pair.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].trimmingCharacters(in: .whitespaces).isEmpty,
                  let width = Int(parts[1].trimmingCharacters(in: .whitespaces)), width > 0 else {
                throw RedshiftStandInLoadSentences.invalidArgument("FIXEDWIDTH", spec, "it's 'label:width,label:width,…'")
            }
            widths.append(width)
        }
        return widths
    }
}
