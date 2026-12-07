import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let copy = RedshiftStandInRule(
        "load.copy",
        sources: ["dg/r_COPY.html", "dg/copy-parameters-data-source-s3.html", "dg/copy-parameters-authorization.html",
                  "dg/copy-parameters-data-format.html", "dg/copy-parameters-file-compression.html", "dg/copy-parameters-data-conversion.html",
                  "dg/copy-parameters-data-load.html", "dg/loading-data-files-using-manifest.html", "dg/r_Load_Error_Reference.html",
                  "dg/r_STL_LOAD_ERRORS.html", "dg/SYS_LOAD_ERROR_DETAIL.html", "dg/PG_LAST_COPY_ID.html", "dg/PG_LAST_COPY_COUNT.html"],
        summary: "COPY from Amazon S3, alone in its text, runs in the stand-in's loader on the session's own connection and in its transaction, so a ROLLBACK undoes it. Its options are read as the reference spells them, and a word that isn't one is a syntax error at it; the loader checks what they mean, reads the objects, loads the rows it can and answers in Redshift's words.")

    static let unload = RedshiftStandInRule(
        "load.unload",
        sources: ["dg/r_UNLOAD.html", "dg/copy-parameters-authorization.html", "dg/PG_LAST_UNLOAD_ID.html", "dg/PG_LAST_UNLOAD_COUNT.html"],
        summary: "UNLOAD to Amazon S3, alone in its text, runs in the stand-in's loader: its query runs on the session's own connection, rewritten as any query is, and its rows go to objects named as Redshift names them. Its options are read as the reference spells them, and a word that isn't one is a syntax error at it.")

    static let copySource = RedshiftStandInRule(
        "command.copy-source",
        sources: ["dg/r_COPY.html", "dg/copy-parameters-data-source.html"],
        summary: "COPY loads only from Amazon S3, Amazon EMR, Amazon DynamoDB or remote hosts over SSH; STDIN and a file on the server are refused.",
        code: "XX000", message: "LOAD source is not supported. (Hint: only S3 or DynamoDB or EMR based load is allowed)")

    static let copyGap = RedshiftStandInRule(
        "command.copy-gap",
        sources: ["dg/r_COPY.html", "dg/copy-parameters-data-source.html"],
        summary: "COPY from Amazon EMR or Amazon DynamoDB, which the stand-in doesn't load, and a COPY that shares its text with other statements, which its loader doesn't run, are refused in its own words.",
        isGap: true)

    static let unloadGap = RedshiftStandInRule(
        "command.unload-gap",
        sources: ["dg/r_UNLOAD.html"],
        summary: "An UNLOAD that shares its text with other statements, which the stand-in's loader doesn't run, is refused in its own words.",
        isGap: true)

    /// The rules of the load area.
    static let loadRules: [RedshiftStandInRule] = [copy, unload, copySource, copyGap, unloadGap]
}

// MARK: The options' syntax

/// How an option of COPY or UNLOAD is written after its name, as Redshift's reference spells it (dg/r_COPY.html and
/// the COPY parameter pages, dg/r_UNLOAD.html).
struct RedshiftStandInLoadSyntax: Sendable {
    /// What follows the name.
    enum Argument: Sendable {
        /// Nothing: the option is a keyword alone.
        case none
        /// A string.
        case string
        /// A string, or nothing.
        case optionalString
        /// A number.
        case number
        /// A number, then MB or GB or neither.
        case size
        /// A keyword: ENCODING's.
        case word
        /// One of these keywords, or nothing.
        case optionalWord(Set<String>)
        /// IAM_ROLE's `default` or a string.
        case role
        /// PARTITION BY's `(column, …)`, then INCLUDE or nothing.
        case columns
        /// SHAPEFILE's `SIMPLIFY [AUTO] [tolerance]`, or nothing.
        case simplify
    }

    var argument: Argument
    /// Whether AS may come before the argument; for `NULL`, it must.
    var takesAs = false
    /// Whether the option is part of the authorization.
    var isAuthorization = false
    /// Whether the option names the files' format, which `FORMAT [AS]` may come before.
    var isFormat = false

    /// The authorization both commands take (dg/copy-parameters-authorization.html).
    static let authorization: [String: RedshiftStandInLoadSyntax] = [
        "IAM_ROLE": .init(argument: .role, isAuthorization: true),
        "ACCESS_KEY_ID": .init(argument: .string, isAuthorization: true),
        "SECRET_ACCESS_KEY": .init(argument: .string, isAuthorization: true),
        "SESSION_TOKEN": .init(argument: .string, isAuthorization: true),
        "CREDENTIALS": .init(argument: .string, takesAs: true, isAuthorization: true),
    ]

    /// COPY's options from Amazon S3: its data source, format, compression, data conversion and data load parameters.
    static let copy: [String: RedshiftStandInLoadSyntax] = authorization.merging([
        "MANIFEST": .init(argument: .none),
        "ENCRYPTED": .init(argument: .none),
        "REGION": .init(argument: .string, takesAs: true),
        "MASTER_SYMMETRIC_KEY": .init(argument: .string),
        "SSH": .init(argument: .none),
        "READRATIO": .init(argument: .number),
        "CSV": .init(argument: .none, isFormat: true),
        "QUOTE": .init(argument: .string, takesAs: true),
        "DELIMITER": .init(argument: .string, takesAs: true, isFormat: true),
        "FIXEDWIDTH": .init(argument: .string, isFormat: true),
        "SHAPEFILE": .init(argument: .simplify, isFormat: true),
        "AVRO": .init(argument: .optionalString, takesAs: true, isFormat: true),
        "JSON": .init(argument: .optionalString, takesAs: true, isFormat: true),
        "PARQUET": .init(argument: .none, isFormat: true),
        "ORC": .init(argument: .none, isFormat: true),
        "SERIALIZETOJSON": .init(argument: .none),
        "BZIP2": .init(argument: .none),
        "GZIP": .init(argument: .none),
        "LZOP": .init(argument: .none),
        "ZSTD": .init(argument: .none),
        "ACCEPTANYDATE": .init(argument: .none),
        "ACCEPTINVCHARS": .init(argument: .optionalString, takesAs: true),
        "BLANKSASNULL": .init(argument: .none),
        "DATEFORMAT": .init(argument: .string, takesAs: true),
        "EMPTYASNULL": .init(argument: .none),
        "ENCODING": .init(argument: .word, takesAs: true),
        "ESCAPE": .init(argument: .none),
        "EXPLICIT_IDS": .init(argument: .none),
        "FILLRECORD": .init(argument: .none),
        "IGNOREBLANKLINES": .init(argument: .none),
        "IGNOREHEADER": .init(argument: .number, takesAs: true),
        "NULL": .init(argument: .string, takesAs: true),
        "REMOVEQUOTES": .init(argument: .none),
        "ROUNDEC": .init(argument: .none),
        "TIMEFORMAT": .init(argument: .string, takesAs: true),
        "TRIMBLANKS": .init(argument: .none),
        "TRUNCATECOLUMNS": .init(argument: .none),
        "COMPROWS": .init(argument: .number),
        "COMPUPDATE": .init(argument: .optionalWord(["PRESET", "ON", "TRUE", "OFF", "FALSE"])),
        "IGNOREALLERRORS": .init(argument: .none),
        "MAXERROR": .init(argument: .number, takesAs: true),
        "NOLOAD": .init(argument: .none),
        "STATUPDATE": .init(argument: .optionalWord(["ON", "TRUE", "OFF", "FALSE"])),
    ]) { first, _ in first }

    /// UNLOAD's options.
    static let unload: [String: RedshiftStandInLoadSyntax] = authorization.merging([
        "CSV": .init(argument: .none, isFormat: true),
        "PARQUET": .init(argument: .none, isFormat: true),
        "JSON": .init(argument: .none, isFormat: true),
        "PARTITION": .init(argument: .columns),
        "MANIFEST": .init(argument: .optionalWord(["VERBOSE"])),
        "HEADER": .init(argument: .none),
        "DELIMITER": .init(argument: .string, takesAs: true),
        "FIXEDWIDTH": .init(argument: .string, takesAs: true),
        "ENCRYPTED": .init(argument: .optionalWord(["AUTO"])),
        "KMS_KEY_ID": .init(argument: .string),
        "MASTER_SYMMETRIC_KEY": .init(argument: .string),
        "BZIP2": .init(argument: .none),
        "GZIP": .init(argument: .none),
        "ZSTD": .init(argument: .none),
        "ADDQUOTES": .init(argument: .none),
        "NULL": .init(argument: .string, takesAs: true),
        "ESCAPE": .init(argument: .none),
        "ALLOWOVERWRITE": .init(argument: .none),
        "CLEANPATH": .init(argument: .none),
        "PARALLEL": .init(argument: .optionalWord(["ON", "TRUE", "OFF", "FALSE"])),
        "MAXFILESIZE": .init(argument: .size, takesAs: true),
        "ROWGROUPSIZE": .init(argument: .size, takesAs: true),
        "REGION": .init(argument: .string, takesAs: true),
        "EXTENSION": .init(argument: .string),
    ]) { first, _ in first }
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// COPY and UNLOAD. One from or to Amazon S3, alone in its text, becomes the load the front's loader runs
    /// (`copy`, `unload`); COPY from the client or a file on the server is refused in Redshift's words, and from Amazon
    /// EMR or Amazon DynamoDB in the stand-in's. Returns whether the statement was a COPY or an UNLOAD.
    mutating func planLoad(context: inout RedshiftStandInRewriteContext) -> Bool {
        switch statement.keyword(0) {
        case "COPY":
            planCopy(context: context)
        case "UNLOAD":
            planUnload(context: context)
        default:
            return false
        }
        context.hasWorkInTransaction = true
        return true
    }

    /// `COPY table [(column, …)] FROM source authorization [options]`.
    private mutating func planCopy(context: RedshiftStandInRewriteContext) {
        guard let name = statement.qualifiedName(at: 1) else {
            refuseSyntax(at: 1)
            return
        }
        var index = name.end
        var list: ClosedRange<Int>?
        if statement.isPunctuation(index, "("), let close = statement.closing(index) {
            list = index...close
            index = close + 1
        }
        guard statement.isWord(index, "FROM") else {
            refuseSyntax(at: index)
            return
        }
        let source = index + 1
        guard let location = statement.stringValue(source) else {
            if statement.isWord(source, "STDIN") {
                refuse(Rules.copySource)
            } else {
                refuseSyntax(at: source)
            }
            return
        }
        let lower = location.lowercased()
        if lower.hasPrefix("dynamodb://") {
            gap("COPY from Amazon DynamoDB", rule: Rules.copyGap, at: 0)
            return
        }
        if lower.hasPrefix("emr://") {
            gap("COPY from Amazon EMR", rule: Rules.copyGap, at: 0)
            return
        }
        guard lower.hasPrefix("s3://") else {
            refuse(Rules.copySource)
            return
        }
        var load = RedshiftStandInLoadStatement(kind: .copy, location: location, logText: logText)
        guard copyTarget(name.parts, into: &load), list.map({ copyColumns($0, into: &load) }) ?? true,
              loadOptions(from: source + 1, syntax: RedshiftStandInLoadSyntax.copy, into: &load) else { return }
        planLoader(load, context: context)
    }

    /// `UNLOAD ('query') TO 's3://…' authorization [options]`.
    private mutating func planUnload(context: RedshiftStandInRewriteContext) {
        guard statement.isPunctuation(1, "("), statement.isString(2), statement.isPunctuation(3, ")") else {
            refuseSyntax(at: statement.isPunctuation(1, "(") ? (statement.isString(2) ? 3 : 2) : 1)
            return
        }
        guard statement.isWord(4, "TO"), let location = statement.stringValue(5) else {
            refuseSyntax(at: statement.isWord(4, "TO") ? 5 : 4)
            return
        }
        var load = RedshiftStandInLoadStatement(kind: .unload, query: statement.stringValue(2), location: location, logText: logText)
        guard loadOptions(from: 6, syntax: RedshiftStandInLoadSyntax.unload, into: &load) else { return }
        planLoader(load, context: context)
    }

    /// The plan for a COPY or UNLOAD that parsed: the `.load` the front hands its loader, alone in its text. With other
    /// statements, it's refused in the stand-in's words when it runs, after the statements before it.
    private mutating func planLoader(_ load: RedshiftStandInLoadStatement, context: RedshiftStandInRewriteContext) {
        let command = load.kind.rawValue
        if context.isMultiStatement {
            gap("\(command) with other statements in the same query", rule: load.kind == .copy ? Rules.copyGap : Rules.unloadGap, at: 0)
            return
        }
        plan.effects = [.load(load)]
        plan.apply(load.kind.rule)
        // What the server would run if a front sent the statement instead of handing it to its loader.
        plan.action = .replace(Rules.gap("\(command) outside its loader", rule: load.kind.rule, logText: logText).backendSQL)
    }

    /// COPY's table, `[database.][schema.]table`, its names folded as the session folds them; `#name` is the temporary
    /// table `pg_temp.name`. False after refusing a name of more parts.
    private mutating func copyTarget(_ parts: [Int], into load: inout RedshiftStandInLoadStatement) -> Bool {
        guard parts.count <= 3 else {
            refuseSyntax(at: parts[3] - 1)
            return false
        }
        let names = parts.map { statement.name($0, caseSensitive: caseSensitive) ?? statement.text($0) }
        if parts.count == 1, statement.token(parts[0])?.kind == .word, names[0].hasPrefix("#") {
            load.schema = "pg_temp"
            load.table = String(names[0].dropFirst())
            plan.apply(Rules.tempNames)
            return true
        }
        load.table = names[names.count - 1]
        if names.count >= 2 { load.schema = names[names.count - 2] }
        if names.count == 3 { load.database = names[0] }
        return true
    }

    /// COPY's column list: names between the brackets at `list`'s ends, separated by commas, folded as the session folds
    /// them. False after refusing what isn't one, as a syntax error at it.
    private mutating func copyColumns(_ list: ClosedRange<Int>, into load: inout RedshiftStandInLoadStatement) -> Bool {
        let pieces = statement.commaSeparated(from: list.lowerBound + 1, before: list.upperBound)
        guard !pieces.isEmpty else {
            refuseSyntax(at: list.upperBound)
            return false
        }
        var columns: [String] = []
        for piece in pieces {
            guard piece.count == 1, statement.isName(piece.lowerBound), let column = statement.name(piece.lowerBound, caseSensitive: caseSensitive) else {
                refuseSyntax(at: piece.isEmpty || !statement.isName(piece.lowerBound) ? piece.lowerBound : piece.lowerBound + 1)
                return false
            }
            columns.append(column)
        }
        load.columns = columns
        return true
    }

    /// Reads a COPY's or an UNLOAD's options from token `start` to the statement's end: the authorization into
    /// `load.authorization`, the rest into `load.options`, named as `RedshiftStandInLoadOption` says. `FORMAT [AS]` may
    /// come before a format (COPY's bare `AS` too), and `WITH` before CREDENTIALS. False after refusing a word that isn't
    /// one of the command's options, or an argument that isn't the option's, as a syntax error at it.
    private mutating func loadOptions(from start: Int, syntax table: [String: RedshiftStandInLoadSyntax],
                                      into load: inout RedshiftStandInLoadStatement) -> Bool {
        let isCopy = load.kind == .copy
        var index = start
        while index < statement.count {
            var name = statement.keyword(index)
            if name == "WITH", statement.isWord(index + 1, "CREDENTIALS") {
                index += 1
                name = "CREDENTIALS"
            } else if name == "FORMAT" || (isCopy && name == "AS") {
                if name == "FORMAT", statement.isWord(index + 1, "AS") { index += 1 }
                index += 1
                name = statement.keyword(index)
                guard table[name]?.isFormat == true else {
                    refuseSyntax(at: index)
                    return false
                }
            }
            guard let syntax = table[name] else {
                refuseSyntax(at: index)
                return false
            }
            guard let (value, next) = loadArgument(syntax, after: index) else { return false }
            let option = RedshiftStandInLoadOption(name == "NULL" ? "NULL AS" : name == "PARTITION" ? "PARTITION BY" : name, value)
            if syntax.isAuthorization {
                load.authorization.append(option)
            } else {
                load.options.append(option)
            }
            index = next
        }
        return true
    }

    /// The argument of the option named at token `index`, written as `syntax` says, and the token after it; nil after
    /// refusing what's there as a syntax error.
    private mutating func loadArgument(_ syntax: RedshiftStandInLoadSyntax, after index: Int) -> (value: String?, next: Int)? {
        var index = index + 1
        if statement.isWord(index - 1, "NULL") {
            // NULL AS 'string', and UNLOAD's NULL 'string'.
            if statement.isWord(index, "AS") {
                index += 1
            } else if statement.isWord(0, "COPY") {
                refuseSyntax(at: index)
                return nil
            }
        } else if statement.isWord(index - 1, "PARTITION") {
            guard statement.isWord(index, "BY") else {
                refuseSyntax(at: index)
                return nil
            }
            index += 1
        }
        let hasAs = syntax.takesAs && statement.isWord(index, "AS")
        if hasAs { index += 1 }
        func refused(at position: Int) -> (value: String?, next: Int)? {
            refuseSyntax(at: position)
            return nil
        }
        switch syntax.argument {
        case .none:
            return (nil, index)
        case .string:
            guard statement.isString(index), let value = statement.stringValue(index) else { return refused(at: index) }
            return (value, index + 1)
        case .optionalString:
            if statement.isString(index), let value = statement.stringValue(index) { return (value, index + 1) }
            return hasAs ? refused(at: index) : (nil, index)
        case .number:
            guard statement.token(index)?.kind == .number else { return refused(at: index) }
            return (statement.text(index), index + 1)
        case .size:
            guard statement.token(index)?.kind == .number else { return refused(at: index) }
            if statement.isWord(index + 1, oneOf: ["MB", "GB"]) {
                return (statement.text(index) + " " + statement.keyword(index + 1), index + 2)
            }
            return (statement.text(index), index + 1)
        case .word:
            guard statement.token(index)?.kind == .word else { return refused(at: index) }
            return (statement.keyword(index), index + 1)
        case .optionalWord(let words):
            if statement.isWord(index, oneOf: words) { return (statement.keyword(index), index + 1) }
            return (nil, index)
        case .role:
            if statement.isWord(index, "DEFAULT") { return ("default", index + 1) }
            guard statement.isString(index), let value = statement.stringValue(index) else { return refused(at: index) }
            return (value, index + 1)
        case .columns:
            guard statement.isPunctuation(index, "("), let close = statement.closing(index) else { return refused(at: index) }
            let pieces = statement.commaSeparated(from: index + 1, before: close)
            guard !pieces.isEmpty else { return refused(at: close) }
            var columns: [String] = []
            for piece in pieces {
                guard piece.count == 1, let column = statement.name(piece.lowerBound, caseSensitive: caseSensitive) else {
                    return refused(at: piece.isEmpty || !statement.isName(piece.lowerBound) ? piece.lowerBound : piece.lowerBound + 1)
                }
                columns.append(column)
            }
            let includes = statement.isWord(close + 1, "INCLUDE")
            return (columns.joined(separator: ", ") + (includes ? " INCLUDE" : ""), close + (includes ? 2 : 1))
        case .simplify:
            guard statement.isWord(index, "SIMPLIFY") else { return (nil, index) }
            var words = ["SIMPLIFY"]
            index += 1
            if statement.isWord(index, "AUTO") {
                words.append("AUTO")
                index += 1
            }
            if statement.token(index)?.kind == .number {
                words.append(statement.text(index))
                index += 1
            } else if statement.isString(index), let tolerance = statement.stringValue(index) {
                words.append(tolerance)
                index += 1
            }
            return (words.joined(separator: " "), index)
        }
    }
}
