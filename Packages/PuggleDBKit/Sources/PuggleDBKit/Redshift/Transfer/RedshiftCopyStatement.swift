import Foundation

/// A COPY that loads a table from files in Amazon S3, as the COPY sheet sets it up: the table and its columns, where the
/// files are (a prefix, or a manifest listing them), the IAM role Redshift reads them as, their format and compression,
/// and the options that say how their values go in. `sql` writes it a clause a line, every text a literal of
/// `RedshiftLiterals`, the authorization only ever `IAM_ROLE` (`RedshiftS3Secrets`).
public struct RedshiftCopyStatement: Hashable, Sendable, Codable {
    /// How the files hold their rows.
    public enum Format: Hashable, Sendable, Codable {
        /// CSV, with its delimiter and quote character.
        case csv(delimiter: String = ",", quote: String = "\"")
        /// Text with fields between a delimiter, `|` unless another is given.
        case delimited(String)
        /// Fields of fixed widths: `id:8,name:20`.
        case fixedWidth(String)
        /// JSON: `auto`, `auto ignorecase`, `noshred` or a JSONPaths file in S3.
        case json(String)
        /// Avro: `auto`, `auto ignorecase` or a JSONPaths file in S3.
        case avro(String)
        case parquet
        case orc

        /// Parquet and ORC: columnar files, which carry their own types and compression.
        public var isColumnar: Bool { self == .parquet || self == .orc }

        /// What it's called: "CSV", "Parquet".
        public var name: String {
            switch self {
            case .csv: "CSV"
            case .delimited: "delimited text"
            case .fixedWidth: "fixed-width text"
            case .json: "JSON"
            case .avro: "Avro"
            case .parquet: "Parquet"
            case .orc: "ORC"
            }
        }

        var isText: Bool {
            switch self {
            case .csv, .delimited, .fixedWidth: true
            default: false
            }
        }

        var isJSONLike: Bool {
            switch self {
            case .json, .avro: true
            default: false
            }
        }

        var isCSV: Bool {
            if case .csv = self { return true }
            return false
        }
    }

    /// How the files are compressed.
    public enum Compression: String, Hashable, Sendable, Codable, CaseIterable {
        case none, gzip, bzip2, lzop, zstd

        var keyword: String? { self == .none ? nil : rawValue.uppercased() }
    }

    /// The text files' encoding.
    public enum Encoding: String, Hashable, Sendable, Codable, CaseIterable {
        case utf8 = "UTF8", utf16 = "UTF16", utf16LE = "UTF16LE", utf16BE = "UTF16BE"
    }

    public var table: RelationalObjectRef
    /// The table's columns the files fill, in the files' order; empty for every column, in the table's order.
    public var columns: [String] = []
    /// `s3://bucket/prefix`: every file whose name starts so, or with `usesManifest` the manifest that lists the files.
    public var source = ""
    public var usesManifest = false
    public var role = RedshiftIAMRole.default
    public var format = Format.csv()
    public var compression = Compression.none
    /// The bucket's AWS Region when it isn't the cluster's; empty when it is.
    public var region = ""
    /// Lines at the top of each file to skip.
    public var ignoreHeader = 0
    /// `DATEFORMAT`, `TIMEFORMAT`: `auto`, or a format such as `YYYY-MM-DD`; empty for Redshift's default.
    public var dateFormat = ""
    public var timeFormat = ""
    /// The text that stands for NULL; nil for the format's own.
    public var nullAs: String?
    public var emptyAsNull = false
    public var blanksAsNull = false
    /// Characters that aren't valid UTF-8 are replaced, by this one character, or by `?` when it's empty; nil refuses them.
    public var invalidCharacterReplacement: String?
    public var truncatesColumns = false
    /// Rows that can fail before the COPY fails; the rest load, and the failed ones are listed.
    public var maxErrors = 0
    /// Values from the files go into IDENTITY columns rather than Redshift numbering the rows.
    public var explicitIDs = false
    public var fillRecord = false
    public var ignoresBlankLines = false
    public var trimsBlanks = false
    public var removesQuotes = false
    public var escape = false
    public var roundsDecimals = false
    public var acceptsAnyDate = false
    public var encoding = Encoding.utf8
    /// `COMPUPDATE` and `STATUPDATE` ON or OFF; nil for Redshift's choice.
    public var compressionUpdate: Bool?
    public var statisticsUpdate: Bool?
    /// Parquet and ORC: nested values go into SUPER columns as JSON.
    public var serializesToJSON = false
    /// Checks the files without loading them.
    public var noLoad = false

    /// The most rows MAXERROR lets fail.
    public static let maxErrorLimit = 100_000

    public init(table: RelationalObjectRef) {
        self.table = table
    }

    /// Why the COPY can't be written as it is, a sentence each; empty when it can.
    public func problems() -> [String] {
        var problems: [String] = []
        if table.name.isEmpty { problems.append("Choose the table to load.") }
        let texts = [source, region, dateFormat, timeFormat, nullAs ?? "", invalidCharacterReplacement ?? ""] + columns + formatTexts
        if let secret = texts.lazy.compactMap({ RedshiftS3Secrets.problem(in: $0) }).first {
            problems.append(secret)
        } else if let role = role.problem {
            problems.append(role)
        }
        if !RedshiftS3Secrets.isS3Path(source) {
            problems.append(usesManifest ? "Give the manifest’s Amazon S3 path, starting s3://." : "Give the files’ Amazon S3 path, starting s3://: a folder, a file, or the start of several files’ names.")
        }
        if !region.isEmpty, !RedshiftS3Secrets.isRegion(region) { problems.append("“\(region)” isn’t an AWS Region’s name, such as us-east-1.") }
        if let problem = formatProblem { problems.append(problem) }
        if format.isColumnar {
            if compression != .none { problems.append("\(format.name) files are compressed inside, so COPY takes no compression for them.") }
            let refused = options.filter { !Self.columnarOptions.contains($0) }
            if !refused.isEmpty { problems.append("COPY from \(format.name) takes none of these: \(refused.joined(separator: ", ")).") }
        } else {
            if serializesToJSON { problems.append("SERIALIZETOJSON is for Parquet and ORC files.") }
            let notTaken = format.isJSONLike ? Self.notWithJSON : format.isCSV ? Self.notWithCSV : []
            let refused = options.filter { notTaken.contains($0) }
            if !refused.isEmpty { problems.append("COPY from \(format.name) takes none of these: \(refused.joined(separator: ", ")).") }
        }
        if encoding != .utf8, !format.isText { problems.append("Only text files take an encoding: \(format.name) files are UTF-8.") }
        if !(0...Self.maxErrorLimit).contains(maxErrors) { problems.append("MAXERROR is from 0 to \(TransferText.number(Self.maxErrorLimit)).") }
        if ignoreHeader < 0 { problems.append("IGNOREHEADER can’t be less than 0.") }
        if let replacement = invalidCharacterReplacement, !replacement.isEmpty, !Self.isOneASCIICharacter(replacement) || replacement == "\0" {
            problems.append("ACCEPTINVCHARS replaces with one ASCII character, such as ?.")
        }
        return problems
    }

    /// The statement, a clause a line. Throws a `TransferError` with the problems when it can't be written.
    public func sql(dialect: RedshiftDialect) throws -> String {
        let problems = problems()
        guard problems.isEmpty else { throw TransferError(problems.joined(separator: " ")) }
        var lines = ["COPY " + dialect.qualifiedName(table) + (columns.isEmpty ? "" : " (" + columns.map(dialect.quoteIdentifier).joined(separator: ", ") + ")")]
        lines.append("FROM " + RedshiftLiterals.string(source))
        lines.append(role.clause)
        lines += formatLines
        if let keyword = compression.keyword { lines.append(keyword) }
        if usesManifest { lines.append("MANIFEST") }
        if !region.isEmpty { lines.append("REGION " + RedshiftLiterals.string(region)) }
        if ignoreHeader > 0 { lines.append("IGNOREHEADER \(ignoreHeader)") }
        if !dateFormat.isEmpty { lines.append("DATEFORMAT " + RedshiftLiterals.string(dateFormat)) }
        if !timeFormat.isEmpty { lines.append("TIMEFORMAT " + RedshiftLiterals.string(timeFormat)) }
        if let nullAs { lines.append("NULL AS " + RedshiftLiterals.string(nullAs)) }
        if emptyAsNull { lines.append("EMPTYASNULL") }
        if blanksAsNull { lines.append("BLANKSASNULL") }
        if let replacement = invalidCharacterReplacement {
            lines.append(replacement.isEmpty ? "ACCEPTINVCHARS" : "ACCEPTINVCHARS AS " + RedshiftLiterals.string(replacement))
        }
        if truncatesColumns { lines.append("TRUNCATECOLUMNS") }
        if maxErrors > 0 { lines.append("MAXERROR \(maxErrors)") }
        if explicitIDs { lines.append("EXPLICIT_IDS") }
        if fillRecord { lines.append("FILLRECORD") }
        if ignoresBlankLines { lines.append("IGNOREBLANKLINES") }
        if trimsBlanks { lines.append("TRIMBLANKS") }
        if removesQuotes { lines.append("REMOVEQUOTES") }
        if escape { lines.append("ESCAPE") }
        if roundsDecimals { lines.append("ROUNDEC") }
        if acceptsAnyDate { lines.append("ACCEPTANYDATE") }
        if encoding != .utf8 { lines.append("ENCODING " + encoding.rawValue) }
        if let compressionUpdate { lines.append("COMPUPDATE " + (compressionUpdate ? "ON" : "OFF")) }
        if let statisticsUpdate { lines.append("STATUPDATE " + (statisticsUpdate ? "ON" : "OFF")) }
        if serializesToJSON { lines.append("SERIALIZETOJSON") }
        if noLoad { lines.append("NOLOAD") }
        return lines.joined(separator: "\n")
    }

    // MARK: Format

    /// The format's clause: `FORMAT AS CSV`, with a QUOTE when it isn't `"` and a DELIMITER when it isn't a comma;
    /// `DELIMITER '|'`; `FIXEDWIDTH '…'`; `FORMAT AS JSON 'auto'`; `FORMAT AS PARQUET`.
    private var formatLines: [String] {
        switch format {
        case .csv(let delimiter, let quote):
            var lines = ["FORMAT AS CSV" + (quote == "\"" ? "" : " QUOTE AS " + RedshiftLiterals.string(quote))]
            if delimiter != "," { lines.append("DELIMITER " + Self.delimiterLiteral(delimiter)) }
            return lines
        case .delimited(let delimiter): return ["DELIMITER " + Self.delimiterLiteral(delimiter.isEmpty ? "|" : delimiter)]
        case .fixedWidth(let spec): return ["FIXEDWIDTH " + RedshiftLiterals.string(spec)]
        case .json(let paths): return ["FORMAT AS JSON " + RedshiftLiterals.string(paths)]
        case .avro(let paths): return ["FORMAT AS AVRO " + RedshiftLiterals.string(paths)]
        case .parquet: return ["FORMAT AS PARQUET"]
        case .orc: return ["FORMAT AS ORC"]
        }
    }

    /// A tab as `'\t'`, as Redshift's own examples write it; any other character as its literal.
    static func delimiterLiteral(_ delimiter: String) -> String {
        delimiter == "\t" ? #"'\t'"# : RedshiftLiterals.string(delimiter)
    }

    private var formatTexts: [String] {
        switch format {
        case .csv(let delimiter, let quote): [delimiter, quote]
        case .delimited(let text), .fixedWidth(let text), .json(let text), .avro(let text): [text]
        case .parquet, .orc: []
        }
    }

    private var formatProblem: String? {
        switch format {
        case .csv(let delimiter, let quote):
            if !Self.isOneASCIICharacter(delimiter) { return "A CSV file’s delimiter is one character, such as a comma or a tab." }
            if !Self.isOneASCIICharacter(quote) { return "A CSV file’s quote is one character, such as \"." }
            if quote == delimiter { return "A CSV file’s quote and delimiter can’t be the same character." }
        case .delimited(let delimiter):
            if !delimiter.isEmpty, !Self.isOneASCIICharacter(delimiter) { return "The delimiter is one character, such as | or a tab." }
        case .fixedWidth(let spec):
            if !Self.isFixedWidthSpec(spec) { return "Give each column’s width as name:width, separated by commas: id:8,name:20." }
        case .json(let paths):
            if !["auto", "auto ignorecase", "noshred"].contains(paths.lowercased()), !RedshiftS3Secrets.isS3Path(paths) {
                return "JSON loads with auto, auto ignorecase, noshred, or a JSONPaths file’s Amazon S3 path."
            }
        case .avro(let paths):
            if !["auto", "auto ignorecase"].contains(paths.lowercased()), !RedshiftS3Secrets.isS3Path(paths) {
                return "Avro loads with auto, auto ignorecase, or a JSONPaths file’s Amazon S3 path."
            }
        case .parquet, .orc:
            break
        }
        return nil
    }

    // MARK: Options

    /// The data options set, by their keywords.
    private var options: [String] {
        var options: [String] = []
        if ignoreHeader > 0 { options.append("IGNOREHEADER") }
        if !region.isEmpty { options.append("REGION") }
        if !dateFormat.isEmpty { options.append("DATEFORMAT") }
        if !timeFormat.isEmpty { options.append("TIMEFORMAT") }
        if nullAs != nil { options.append("NULL AS") }
        if emptyAsNull { options.append("EMPTYASNULL") }
        if blanksAsNull { options.append("BLANKSASNULL") }
        if invalidCharacterReplacement != nil { options.append("ACCEPTINVCHARS") }
        if truncatesColumns { options.append("TRUNCATECOLUMNS") }
        if maxErrors > 0 { options.append("MAXERROR") }
        if explicitIDs { options.append("EXPLICIT_IDS") }
        if fillRecord { options.append("FILLRECORD") }
        if ignoresBlankLines { options.append("IGNOREBLANKLINES") }
        if trimsBlanks { options.append("TRIMBLANKS") }
        if removesQuotes { options.append("REMOVEQUOTES") }
        if escape { options.append("ESCAPE") }
        if roundsDecimals { options.append("ROUNDEC") }
        if acceptsAnyDate { options.append("ACCEPTANYDATE") }
        if compressionUpdate != nil { options.append("COMPUPDATE") }
        if statisticsUpdate != nil { options.append("STATUPDATE") }
        if noLoad { options.append("NOLOAD") }
        return options
    }

    /// What COPY from Parquet and ORC takes besides the role and MANIFEST.
    static let columnarOptions: Set<String> = ["ACCEPTINVCHARS", "FILLRECORD", "STATUPDATE", "EXPLICIT_IDS"]
    /// What JSON and Avro don't take.
    static let notWithJSON: Set<String> = ["ESCAPE", "FILLRECORD", "IGNOREBLANKLINES", "NULL AS", "REMOVEQUOTES"]
    /// What CSV doesn't take.
    static let notWithCSV: Set<String> = ["REMOVEQUOTES", "ESCAPE"]

    static func isOneASCIICharacter(_ text: String) -> Bool {
        text.unicodeScalars.count == 1 && text.unicodeScalars.first?.isASCII == true
    }

    /// `name:width` pairs separated by commas, each width a whole number.
    static func isFixedWidthSpec(_ spec: String) -> Bool {
        let pairs = spec.split(separator: ",", omittingEmptySubsequences: false)
        return !spec.isEmpty && pairs.allSatisfy { pair in
            let parts = pair.split(separator: ":", omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[0].trimmingCharacters(in: .whitespaces).isEmpty && Int(parts[1].trimmingCharacters(in: .whitespaces)).map { $0 > 0 } == true
        }
    }
}
