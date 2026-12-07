import Foundation

/// An UNLOAD that writes a query's rows to files in Amazon S3, as the UNLOAD sheet sets it up: the query, where the
/// files go, the IAM role Redshift writes them as, their format, and how they're split, compressed and encrypted. `sql`
/// writes it a clause a line, the query a string literal of `RedshiftLiterals` (its quotes and backslashes doubled), the
/// authorization only ever `IAM_ROLE` (`RedshiftS3Secrets`).
public struct RedshiftUnloadStatement: Hashable, Sendable, Codable {
    public enum Format: String, Hashable, Sendable, Codable, CaseIterable {
        /// Text with fields between a delimiter, `|` unless another is given.
        case text
        case csv
        case parquet
        case json

        /// What it's called: "CSV", "Parquet".
        public var name: String {
            switch self {
            case .text: "delimited text"
            case .csv: "CSV"
            case .parquet: "Parquet"
            case .json: "JSON"
            }
        }
    }

    public enum Compression: String, Hashable, Sendable, Codable, CaseIterable {
        case none, gzip, bzip2, zstd

        var keyword: String? { self == .none ? nil : rawValue.uppercased() }
    }

    /// What happens to files already where the new ones go.
    public enum Overwrite: String, Hashable, Sendable, Codable, CaseIterable {
        /// Redshift refuses to write over them.
        case refuse
        /// `ALLOWOVERWRITE`: files of the same names are replaced.
        case allowOverwrite
        /// `CLEANPATH`: every file under the path is removed first.
        case cleanPath
    }

    /// How the files are encrypted in S3.
    public enum Encryption: Hashable, Sendable, Codable {
        /// S3's own server-side encryption.
        case s3Managed
        /// `ENCRYPTED AUTO`: the bucket's own AWS KMS key.
        case bucketKey
        /// `KMS_KEY_ID '…' ENCRYPTED`: an AWS KMS key's ID or ARN, never key material.
        case kmsKey(String)
    }

    public enum Manifest: String, Hashable, Sendable, Codable, CaseIterable {
        case none, plain, verbose
    }

    /// The SELECT whose rows are written.
    public var query: String
    /// `s3://bucket/prefix`: the files are named from it.
    public var destination = ""
    public var role = RedshiftIAMRole.default
    public var format = Format.csv
    /// Columns that split the files into folders by their values (`PARTITION BY`); `includesPartitionColumns` keeps
    /// them in the files as well.
    public var partitionColumns: [String] = []
    public var includesPartitionColumns = false
    public var manifest = Manifest.none
    /// A first line of column names (text and CSV).
    public var header = false
    /// The text and CSV delimiter; empty for the format's own.
    public var delimiter = ""
    public var compression = Compression.none
    /// Text: every field in quotes.
    public var addsQuotes = false
    /// Text and CSV: what NULL is written as; nil for the format's own.
    public var nullAs: String?
    /// Text: a backslash before delimiters, quotes and line breaks in values.
    public var escape = false
    public var overwrite = Overwrite.refuse
    /// Writes a file for each slice at once (`PARALLEL ON`, Redshift's default) rather than in order, one at a time.
    public var parallel = true
    /// The most megabytes a file holds, from 5 to 6,200; nil for Redshift's 6.2 GB.
    public var maxFileSizeMB: Int?
    /// The bucket's AWS Region when it isn't the cluster's.
    public var region = ""
    public var encryption = Encryption.s3Managed
    /// What the files' names end with, without the dot: `csv`, `csv.gz`.
    public var fileExtension = ""

    public static let fileSizeRangeMB = 5...6200

    public init(query: String) {
        self.query = query
    }

    /// The query as UNLOAD takes it: without the semicolons and blank space at its end.
    public var trimmedQuery: String {
        var text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return text
    }

    /// Why the UNLOAD can't be written as it is, a sentence each; empty when it can.
    public func problems() -> [String] {
        var problems: [String] = []
        let query = trimmedQuery
        if query.isEmpty { problems.append("Write the query whose rows go to Amazon S3.") }
        if RedshiftUnloadQuery.hasOuterLimit(query) {
            problems.append("UNLOAD takes no LIMIT on its outer SELECT: put the query in a subquery, as in SELECT * FROM (SELECT … LIMIT 10).")
        }
        var texts = [destination, region, delimiter, nullAs ?? "", fileExtension] + partitionColumns
        if case .kmsKey(let key) = encryption { texts.append(key) }
        if let secret = texts.lazy.compactMap({ RedshiftS3Secrets.problem(in: $0) }).first {
            problems.append(secret)
        } else if let role = role.problem {
            problems.append(role)
        }
        if !RedshiftS3Secrets.isS3Path(destination) { problems.append("Give the Amazon S3 path the files go to, starting s3://: a folder, or the start of the files’ names.") }
        if !region.isEmpty, !RedshiftS3Secrets.isRegion(region) { problems.append("“\(region)” isn’t an AWS Region’s name, such as us-east-1.") }
        let refused = options.filter { (Self.notWith[format] ?? []).contains($0) }
        if !refused.isEmpty { problems.append("UNLOAD to \(format.name) takes none of these: \(refused.joined(separator: ", ")).") }
        if !delimiter.isEmpty, !RedshiftCopyStatement.isOneASCIICharacter(delimiter) { problems.append("The delimiter is one character, such as | or a tab.") }
        if let size = maxFileSizeMB, !Self.fileSizeRangeMB.contains(size) {
            problems.append("MAXFILESIZE is from \(Self.fileSizeRangeMB.lowerBound) MB to \(TransferText.number(Self.fileSizeRangeMB.upperBound)) MB.")
        }
        if case .kmsKey(let key) = encryption, key.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("Give the AWS KMS key’s ID or ARN.") }
        if partitionColumns.contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) { problems.append("Name every partition column.") }
        if fileExtension.hasPrefix(".") || fileExtension.contains("/") { problems.append("Give the files’ extension without a dot or a slash: csv, csv.gz.") }
        return problems
    }

    /// The statement, a clause a line. Throws a `TransferError` with the problems when it can't be written.
    public func sql(dialect: RedshiftDialect) throws -> String {
        let problems = problems()
        guard problems.isEmpty else { throw TransferError(problems.joined(separator: " ")) }
        var lines = ["UNLOAD (" + RedshiftLiterals.string(trimmedQuery) + ")"]
        lines.append("TO " + RedshiftLiterals.string(destination))
        lines.append(role.clause)
        switch format {
        case .text: break
        case .csv: lines.append("FORMAT AS CSV")
        case .parquet: lines.append("FORMAT AS PARQUET")
        case .json: lines.append("FORMAT AS JSON")
        }
        if !partitionColumns.isEmpty {
            lines.append("PARTITION BY (" + partitionColumns.map(dialect.quoteIdentifier).joined(separator: ", ") + ")" + (includesPartitionColumns ? " INCLUDE" : ""))
        }
        switch manifest {
        case .none: break
        case .plain: lines.append("MANIFEST")
        case .verbose: lines.append("MANIFEST VERBOSE")
        }
        if header { lines.append("HEADER") }
        if !delimiter.isEmpty { lines.append("DELIMITER AS " + RedshiftCopyStatement.delimiterLiteral(delimiter)) }
        if addsQuotes { lines.append("ADDQUOTES") }
        if let nullAs { lines.append("NULL AS " + RedshiftLiterals.string(nullAs)) }
        if escape { lines.append("ESCAPE") }
        switch encryption {
        case .s3Managed: break
        case .bucketKey: lines.append("ENCRYPTED AUTO")
        case .kmsKey(let key): lines.append("KMS_KEY_ID " + RedshiftLiterals.string(key.trimmingCharacters(in: .whitespaces)) + " ENCRYPTED")
        }
        if let keyword = compression.keyword { lines.append(keyword) }
        switch overwrite {
        case .refuse: break
        case .allowOverwrite: lines.append("ALLOWOVERWRITE")
        case .cleanPath: lines.append("CLEANPATH")
        }
        if !parallel { lines.append("PARALLEL OFF") }
        if let size = maxFileSizeMB { lines.append("MAXFILESIZE \(size) MB") }
        if !region.isEmpty { lines.append("REGION " + RedshiftLiterals.string(region)) }
        if !fileExtension.isEmpty { lines.append("EXTENSION " + RedshiftLiterals.string(fileExtension)) }
        return lines.joined(separator: "\n")
    }

    /// The options set that only some formats take, by their keywords.
    private var options: [String] {
        var options: [String] = []
        if header { options.append("HEADER") }
        if !delimiter.isEmpty { options.append("DELIMITER") }
        if addsQuotes { options.append("ADDQUOTES") }
        if nullAs != nil { options.append("NULL AS") }
        if escape { options.append("ESCAPE") }
        if let keyword = compression.keyword { options.append(keyword) }
        return options
    }

    /// What each format doesn't take.
    static let notWith: [Format: Set<String>] = [
        .csv: ["ADDQUOTES", "ESCAPE"],
        .parquet: ["HEADER", "DELIMITER", "ADDQUOTES", "NULL AS", "ESCAPE", "GZIP", "BZIP2", "ZSTD"],
        .json: ["HEADER", "DELIMITER", "ADDQUOTES", "NULL AS", "ESCAPE"],
    ]
}

/// What UNLOAD needs to know of its query's text.
enum RedshiftUnloadQuery {
    /// Whether the outermost SELECT ends in a LIMIT, which UNLOAD refuses: a LIMIT inside parentheses, a quoted string,
    /// a quoted name or a comment doesn't count.
    static func hasOuterLimit(_ query: String) -> Bool {
        let scalars = Array(query.unicodeScalars)
        var depth = 0
        var index = 0
        var word = ""
        var words: [(word: String, depth: Int)] = []
        func endWord() {
            if !word.isEmpty { words.append((word.uppercased(), depth)) }
            word = ""
        }
        while index < scalars.count {
            let scalar = scalars[index]
            let next: Unicode.Scalar? = index + 1 < scalars.count ? scalars[index + 1] : nil
            switch scalar {
            case "'", "\"":
                endWord()
                index += 1
                while index < scalars.count {
                    if scalar == "'", scalars[index] == "\\" { index += 2; continue }
                    if scalars[index] == scalar {
                        if index + 1 < scalars.count, scalars[index + 1] == scalar { index += 2; continue }
                        break
                    }
                    index += 1
                }
            case "-" where next == "-":
                endWord()
                while index < scalars.count, scalars[index] != "\n" { index += 1 }
            case "/" where next == "*":
                endWord()
                index += 2
                while index + 1 < scalars.count, !(scalars[index] == "*" && scalars[index + 1] == "/") { index += 1 }
                index += 1
            case "(":
                endWord()
                depth += 1
            case ")":
                endWord()
                depth = max(depth - 1, 0)
            default:
                if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" {
                    word.unicodeScalars.append(scalar)
                } else {
                    endWord()
                }
            }
            index += 1
        }
        endWord()
        return words.contains { $0.word == "LIMIT" && $0.depth == 0 }
    }
}
