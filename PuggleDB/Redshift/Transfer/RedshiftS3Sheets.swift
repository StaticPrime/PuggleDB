import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// COPY from Amazon S3… (files in S3 into a table) and UNLOAD to Amazon S3… (a table's rows, or a query's, into files in
/// S3), as sheets that write Redshift's statement from their choices (`RedshiftCopyStatement`, `RedshiftUnloadStatement`),
/// show it on a Review SQL page, and run it there (`RedshiftS3Runner`), then open a tab with what it did. Both are
/// authorized by an IAM role only: the cluster's or workgroup's default role, or roles named by their ARNs, never access
/// keys or session tokens, which no field takes (`RedshiftS3Secrets`).
@MainActor
enum RedshiftS3Sheets {
    /// What the review says of how COPY and UNLOAD run.
    static let runsAloneNote = "It runs outside any transaction, on a connection nothing else uses meanwhile, so what it does is kept once it ends."

    /// COPY from Amazon S3…: files in S3 into `table` (typed into the sheet when nil), in `database`.
    static func copy(into table: RelationalObjectRef?, database: String, schema: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard connection.redshiftSession != nil else { return }
        let form = RedshiftCopyForm(database: table?.database ?? database, schema: table?.schema ?? schema, table: table,
                                    caseSensitive: (connection.dialect as? RedshiftDialect)?.isCaseSensitiveIdentifier ?? false)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil, let statement = form.statement, let sql = form.sql,
                  let runner = RedshiftS3Runner(connection, work: .copy(table: statement.table, noLoad: statement.noLoad, allowsErrors: statement.maxErrors > 0))
            else { return nil }
            let message = statement.noLoad
                ? "NOLOAD reads the files through as COPY would, and loads nothing: the rows it couldn’t load are listed after."
                : "COPY loads the files into \(statement.table.displayName) on every slice at once. A COPY that fails loads nothing; with MAXERROR, "
                    + "the rows it couldn’t load are left out and listed after."
            return RelationalChangeState(title: "COPY from Amazon S3", message: message, actionTitle: statement.noLoad ? "Check Files" : "Run COPY",
                                         connection: runner, change: RelationalChange(statements: [sql], mode: .eachOnItsOwn, database: statement.table.database),
                                         notes: [runsAloneNote, RedshiftS3Secrets.roleOnly])
        }
        RelationalFormFlow.present("COPY from Amazon S3", over: window, flow: flow, form: form) {
            RedshiftCopySheet(form: form, flow: flow, syntax: connection.dialect ?? RedshiftDialect())
        }
    }

    /// UNLOAD to Amazon S3…: `table`'s rows (or a query's, typed into the sheet) into files in S3, from `database`.
    static func unload(from table: RelationalObjectRef?, database: String, schema: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard connection.redshiftSession != nil, let dialect = connection.dialect as? RedshiftDialect else { return }
        let form = RedshiftUnloadForm(database: table?.database ?? database, schema: table?.schema ?? schema, table: table, dialect: dialect)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil, let statement = form.statement, let sql = form.sql,
                  let runner = RedshiftS3Runner(connection, work: .unload(destination: statement.destination))
            else { return nil }
            return RelationalChangeState(title: "UNLOAD to Amazon S3", message: "UNLOAD runs the query and writes its rows to files under "
                                             + statement.destination + ", from every slice at once unless it’s told to write in order.",
                                         actionTitle: "Run UNLOAD", connection: runner,
                                         change: RelationalChange(statements: [sql], mode: .eachOnItsOwn, database: form.database),
                                         notes: [runsAloneNote, RedshiftS3Secrets.roleOnly])
        }
        RelationalFormFlow.present("UNLOAD to Amazon S3", over: window, flow: flow, form: form) {
            RedshiftUnloadSheet(form: form, flow: flow, syntax: dialect)
        }
    }
}

/// How COPY or UNLOAD changes a choice Redshift otherwise makes itself: COMPUPDATE, STATUPDATE.
enum RedshiftS3Switch: Hashable {
    case redshift, on, off

    var value: Bool? {
        switch self {
        case .redshift: nil
        case .on: true
        case .off: false
        }
    }
}

// MARK: - COPY from Amazon S3

/// The COPY sheet's state, as a `RedshiftCopyStatement`.
@Observable
final class RedshiftCopyForm {
    /// The format's choice, before its details.
    enum Format: String, CaseIterable, Identifiable {
        case csv, delimited, fixedWidth, json, avro, parquet, orc

        var id: String { rawValue }

        var title: String {
            switch self {
            case .csv: "CSV"
            case .delimited: "Delimited text"
            case .fixedWidth: "Fixed-width text"
            case .json: "JSON"
            case .avro: "Avro"
            case .parquet: "Parquet"
            case .orc: "ORC"
            }
        }

        var isColumnar: Bool { self == .parquet || self == .orc }
        var isText: Bool { self == .csv || self == .delimited || self == .fixedWidth }
    }

    let database: String
    let schema: String
    let caseSensitive: Bool
    /// The table as typed: its name in the schema, or `schema.name`.
    var table: String
    /// The columns the files' fields go into, in order, separated by commas; empty for every column.
    var columns = ""
    var source = ""
    var usesManifest = false
    var region = ""
    /// `default`, or roles' ARNs separated by commas.
    var role = "default"
    var format = Format.csv
    var delimiter = ","
    var quote = "\""
    var pipeDelimiter = "|"
    var fixedWidthSpec = ""
    /// JSON's and Avro's paths: `auto`, `auto ignorecase`, `noshred`, or a JSONPaths file's S3 path.
    var paths = "auto"
    var compression = RedshiftCopyStatement.Compression.none
    var encoding = RedshiftCopyStatement.Encoding.utf8
    var skipsHeader = false
    var setsNull = false
    var nullAs = "\\N"
    var emptyAsNull = false
    var blanksAsNull = false
    var trimsBlanks = false
    var truncatesColumns = false
    var acceptsInvalidCharacters = false
    var replacement = "?"
    var acceptsAnyDate = false
    var roundsDecimals = false
    var fillRecord = false
    var ignoresBlankLines = false
    var removesQuotes = false
    var escape = false
    var explicitIDs = false
    var dateFormat = ""
    var timeFormat = ""
    /// How many rows may fail before the COPY does, as typed.
    var maxErrors = "0"
    var serializesToJSON = false
    var compressionUpdate = RedshiftS3Switch.redshift
    var statisticsUpdate = RedshiftS3Switch.redshift
    /// Only check the files (NOLOAD).
    var checksOnly = false

    init(database: String, schema: String, table: RelationalObjectRef?, caseSensitive: Bool) {
        self.database = database
        self.schema = schema
        self.caseSensitive = caseSensitive
        self.table = table.map { $0.schema == schema ? RedshiftDialect().quoteIdentifier($0.name) : RedshiftDialect().qualifiedName($0) } ?? ""
    }

    /// The table the rows go in; nil while its name won't do.
    var tableRef: RelationalObjectRef? {
        RedshiftS3Names.table(table, database: database, schema: schema, caseSensitive: caseSensitive)
    }

    var maxErrorCount: Int? {
        let text = maxErrors.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? 0 : Int(text)
    }

    /// The COPY the form makes; nil while the table, the columns or MAXERROR won't do.
    var statement: RedshiftCopyStatement? {
        guard let tableRef, let columnNames = RedshiftS3Names.columns(columns, caseSensitive: caseSensitive), let maxErrorCount else { return nil }
        var copy = RedshiftCopyStatement(table: tableRef)
        copy.columns = columnNames
        copy.source = source.trimmingCharacters(in: .whitespaces)
        copy.usesManifest = usesManifest
        copy.region = region.trimmingCharacters(in: .whitespaces)
        copy.role = RedshiftIAMRole(text: role)
        copy.format = switch format {
        case .csv: .csv(delimiter: delimiter, quote: quote)
        case .delimited: .delimited(pipeDelimiter)
        case .fixedWidth: .fixedWidth(fixedWidthSpec.trimmingCharacters(in: .whitespaces))
        case .json: .json(paths.trimmingCharacters(in: .whitespaces))
        case .avro: .avro(paths.trimmingCharacters(in: .whitespaces))
        case .parquet: .parquet
        case .orc: .orc
        }
        if !format.isColumnar { copy.compression = compression }
        if format.isText {
            copy.encoding = encoding
            copy.ignoreHeader = skipsHeader ? 1 : 0
        }
        copy.nullAs = setsNull ? nullAs : nil
        copy.emptyAsNull = emptyAsNull
        copy.blanksAsNull = blanksAsNull
        copy.trimsBlanks = trimsBlanks
        copy.truncatesColumns = truncatesColumns
        copy.invalidCharacterReplacement = acceptsInvalidCharacters ? replacement : nil
        copy.acceptsAnyDate = acceptsAnyDate
        copy.roundsDecimals = roundsDecimals
        copy.fillRecord = fillRecord
        copy.ignoresBlankLines = ignoresBlankLines
        copy.removesQuotes = removesQuotes
        copy.escape = escape
        copy.explicitIDs = explicitIDs
        copy.dateFormat = dateFormat.trimmingCharacters(in: .whitespaces)
        copy.timeFormat = timeFormat.trimmingCharacters(in: .whitespaces)
        copy.maxErrors = maxErrorCount
        copy.serializesToJSON = format.isColumnar && serializesToJSON
        copy.compressionUpdate = compressionUpdate.value
        copy.statisticsUpdate = statisticsUpdate.value
        copy.noLoad = checksOnly
        return copy
    }

    /// The statement as Redshift gets it; nil while it can't be written.
    var sql: String? {
        try? statement?.sql(dialect: RedshiftDialect(isCaseSensitiveIdentifier: caseSensitive))
    }

    var problem: String? {
        if tableRef == nil { return "Type the table the rows go in: its name, or schema.name." }
        if RedshiftS3Names.columns(columns, caseSensitive: caseSensitive) == nil {
            return "Type the columns the files’ fields go into, separated by commas, or leave them out for every column in order."
        }
        if maxErrorCount == nil { return "MAXERROR is a number of rows." }
        return statement?.problems().first
    }
}

struct RedshiftCopySheet: View {
    @Bindable var form: RedshiftCopyForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    private let labelWidth: CGFloat = 110

    var body: some View {
        RelationalFormSheet(title: "COPY from Amazon S3", subtitle: "COPY reads files in Amazon S3 into a table on every slice of the cluster at once: "
                                + "the fastest way to load many rows. The cluster reads them with an IAM role that can reach the bucket.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 700) {
            FieldRow("Table", width: labelWidth) {
                TextField("Table", text: $form.table, prompt: Text("orders, or schema.orders")).textFieldStyle(.roundedBorder).font(.code(12))
                    .frame(width: 300).accessibilityLabel("Table")
            }
            FieldRow("Columns", width: labelWidth) {
                TextField("Columns", text: $form.columns, prompt: Text("Every column, in order; or id, name, …")).textFieldStyle(.roundedBorder).font(.code(12))
                    .accessibilityLabel("Columns")
            }
            FieldRow("From", width: labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Amazon S3 path", text: $form.source, prompt: Text("s3://bucket/folder/ or s3://bucket/orders.csv")).textFieldStyle(.roundedBorder)
                        .font(.code(12)).accessibilityLabel("Amazon S3 path")
                    Toggle("The path is a manifest that lists the files (MANIFEST)", isOn: $form.usesManifest).toggleStyle(.checkbox)
                }
            }
            RedshiftS3RoleField(role: $form.role, labelWidth: labelWidth)
            FieldRow("Format", width: labelWidth) {
                Picker("Format", selection: $form.format) {
                    ForEach(RedshiftCopyForm.Format.allCases) { format in Text(format.title).tag(format) }
                }
                .labelsHidden()
                .fixedSize()
            }
            formatDetails
            DisclosureGroup("Values") { values }
                .font(.db(12))
            DisclosureGroup("More options") { more }
                .font(.db(12))
            FieldRow("Run", width: labelWidth) {
                Picker("Run", selection: $form.checksOnly) {
                    Text("Load the files").tag(false)
                    Text("Only check them: load nothing (NOLOAD)").tag(true)
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var formatDetails: some View {
        switch form.format {
        case .csv:
            FieldRow("", width: labelWidth) {
                HStack(spacing: 6) {
                    Text("Delimiter").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    TextField("Delimiter", text: $form.delimiter).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 40).accessibilityLabel("Delimiter")
                    Text("Quote").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    TextField("Quote", text: $form.quote).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 40).accessibilityLabel("Quote")
                }
            }
        case .delimited:
            FieldRow("", width: labelWidth) {
                HStack(spacing: 6) {
                    Text("Delimiter").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    TextField("Delimiter", text: $form.pipeDelimiter, prompt: Text("|")).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 40)
                        .accessibilityLabel("Delimiter")
                    Text("A tab is \\t.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
        case .fixedWidth:
            FieldRow("Widths", width: labelWidth) {
                TextField("Widths", text: $form.fixedWidthSpec, prompt: Text("id:8,name:30,placed_at:19")).textFieldStyle(.roundedBorder).font(.code(12))
                    .accessibilityLabel("Column widths")
            }
        case .json, .avro:
            FieldRow("Paths", width: labelWidth) {
                TextField("Paths", text: $form.paths, prompt: Text("auto, auto ignorecase, noshred, or a JSONPaths file’s s3:// path"))
                    .textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Paths")
            }
        case .parquet, .orc:
            FieldRow("", width: labelWidth) {
                Toggle("Nested values into SUPER columns as JSON (SERIALIZETOJSON)", isOn: $form.serializesToJSON).toggleStyle(.checkbox)
            }
        }
        if !form.format.isColumnar {
            FieldRow("Compression", width: labelWidth) {
                Picker("Compression", selection: $form.compression) {
                    ForEach(RedshiftCopyStatement.Compression.allCases, id: \.self) { compression in
                        Text(compression == .none ? "None" : compression.rawValue.uppercased()).tag(compression)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        if form.format.isText {
            FieldRow("", width: labelWidth) {
                HStack(spacing: 12) {
                    Toggle("Skip each file’s first line (IGNOREHEADER 1)", isOn: $form.skipsHeader).toggleStyle(.checkbox)
                    Picker("Encoding", selection: $form.encoding) {
                        ForEach(RedshiftCopyStatement.Encoding.allCases, id: \.self) { encoding in Text(encoding.rawValue).tag(encoding) }
                    }
                    .fixedSize()
                }
            }
        }
    }

    private var values: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Toggle("NULL is written as", isOn: $form.setsNull).toggleStyle(.checkbox)
                TextField("NULL text", text: $form.nullAs).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 80).disabled(!form.setsNull)
                    .accessibilityLabel("NULL text")
            }
            Toggle("Empty fields are NULL (EMPTYASNULL)", isOn: $form.emptyAsNull)
            Toggle("Fields of spaces are NULL (BLANKSASNULL)", isOn: $form.blanksAsNull)
            Toggle("Trim spaces at fields’ ends (TRIMBLANKS)", isOn: $form.trimsBlanks)
            Toggle("Cut text that’s too long to fit its column (TRUNCATECOLUMNS)", isOn: $form.truncatesColumns)
            HStack(spacing: 6) {
                Toggle("Replace characters that aren’t valid UTF-8 with", isOn: $form.acceptsInvalidCharacters)
                TextField("Replacement", text: $form.replacement).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 40)
                    .disabled(!form.acceptsInvalidCharacters).accessibilityLabel("Replacement character")
            }
            Toggle("Dates that can’t be read are NULL (ACCEPTANYDATE)", isOn: $form.acceptsAnyDate)
            Toggle("Round decimals with more digits than their column (ROUNDEC)", isOn: $form.roundsDecimals)
            HStack(spacing: 6) {
                Text("Date format").font(.db(12)).foregroundStyle(Theme.textSecondary)
                TextField("Date format", text: $form.dateFormat, prompt: Text("auto")).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 120)
                    .accessibilityLabel("Date format")
                Text("Time format").font(.db(12)).foregroundStyle(Theme.textSecondary)
                TextField("Time format", text: $form.timeFormat, prompt: Text("auto")).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                    .accessibilityLabel("Time format")
            }
        }
        .toggleStyle(.checkbox)
        .padding(.top, 4)
    }

    private var more: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Rows that may fail (MAXERROR)").font(.db(12)).foregroundStyle(Theme.textSecondary)
                TextField("MAXERROR", text: $form.maxErrors, prompt: Text("0")).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("MAXERROR")
                Text("They’re left out and listed after.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
            Toggle("Short lines get NULL in the columns they leave out (FILLRECORD)", isOn: $form.fillRecord)
            Toggle("Skip blank lines (IGNOREBLANKLINES)", isOn: $form.ignoresBlankLines)
            Toggle("Take the quotes off quoted fields (REMOVEQUOTES)", isOn: $form.removesQuotes)
            Toggle("A backslash makes the next character plain text (ESCAPE)", isOn: $form.escape)
            Toggle("The files hold IDENTITY columns’ values (EXPLICIT_IDS)", isOn: $form.explicitIDs)
            FieldRow("Bucket Region", width: 120) {
                TextField("Region", text: $form.region, prompt: Text("The cluster’s own, or us-east-1")).textFieldStyle(.roundedBorder).font(.code(12))
                    .frame(width: 220).accessibilityLabel("Bucket Region")
            }
            FieldRow("Compression encodings", width: 120) {
                RedshiftS3SwitchPicker(title: "COMPUPDATE", selection: $form.compressionUpdate)
            }
            FieldRow("Statistics", width: 120) {
                RedshiftS3SwitchPicker(title: "STATUPDATE", selection: $form.statisticsUpdate)
            }
        }
        .toggleStyle(.checkbox)
        .padding(.top, 4)
    }
}

// MARK: - UNLOAD to Amazon S3

/// The UNLOAD sheet's state, as a `RedshiftUnloadStatement`.
@Observable
final class RedshiftUnloadForm {
    /// Where the rows come from.
    enum Source: Hashable {
        case table, query
    }

    /// How the files are encrypted, before a key is typed.
    enum Encryption: Hashable {
        case s3Managed, bucketKey, kmsKey
    }

    let database: String
    let schema: String
    let dialect: RedshiftDialect
    var source: Source
    /// The table or view as typed: its name in the schema, or `schema.name`.
    var table: String
    var query = ""
    var destination = ""
    var role = "default"
    var format = RedshiftUnloadStatement.Format.csv
    var header = true
    var delimiter = ""
    var compression = RedshiftUnloadStatement.Compression.none
    var overwrite = RedshiftUnloadStatement.Overwrite.refuse
    /// Writes one file at a time, in order (PARALLEL OFF).
    var inOrder = false
    /// The largest file, in MB, as typed; empty for Redshift's 6.2 GB.
    var maxFileSize = ""
    var manifest = RedshiftUnloadStatement.Manifest.none
    var setsNull = false
    var nullAs = ""
    var addsQuotes = false
    var escape = false
    var partitionColumns = ""
    var includesPartitionColumns = false
    var region = ""
    var encryption = Encryption.s3Managed
    var kmsKey = ""
    var fileExtension = ""

    init(database: String, schema: String, table: RelationalObjectRef?, dialect: RedshiftDialect) {
        self.database = database
        self.schema = schema
        self.dialect = dialect
        source = .table
        self.table = table.map { $0.schema == schema ? dialect.quoteIdentifier($0.name) : dialect.qualifiedName($0) } ?? ""
    }

    var tableRef: RelationalObjectRef? {
        RedshiftS3Names.table(table, database: database, schema: schema, caseSensitive: dialect.isCaseSensitiveIdentifier)
    }

    /// The largest file in MB; nil for Redshift's default, or a size that isn't a whole number.
    var maxFileSizeMB: Int? {
        Int(maxFileSize.trimmingCharacters(in: .whitespaces))
    }

    /// The query whose rows are written: the one typed, or every column of the table.
    var unloadedQuery: String? {
        switch source {
        case .query: return query
        case .table: return tableRef.map { "SELECT * FROM " + dialect.qualifiedName($0) }
        }
    }

    /// The UNLOAD the form makes; nil while the table, the partition columns or the largest file won't do.
    var statement: RedshiftUnloadStatement? {
        guard let unloadedQuery, let partitions = RedshiftS3Names.columns(partitionColumns, caseSensitive: dialect.isCaseSensitiveIdentifier) else { return nil }
        let size = maxFileSize.trimmingCharacters(in: .whitespaces)
        guard size.isEmpty || maxFileSizeMB != nil else { return nil }
        var unload = RedshiftUnloadStatement(query: unloadedQuery)
        unload.destination = destination.trimmingCharacters(in: .whitespaces)
        unload.role = RedshiftIAMRole(text: role)
        unload.format = format
        unload.header = header && (format == .csv || format == .text)
        unload.delimiter = format == .csv || format == .text ? delimiter : ""
        unload.compression = compression
        unload.overwrite = overwrite
        unload.parallel = !inOrder
        unload.maxFileSizeMB = maxFileSizeMB
        unload.manifest = manifest
        unload.nullAs = setsNull ? nullAs : nil
        unload.addsQuotes = addsQuotes
        unload.escape = escape
        unload.partitionColumns = partitions
        unload.includesPartitionColumns = !partitions.isEmpty && includesPartitionColumns
        unload.region = region.trimmingCharacters(in: .whitespaces)
        unload.encryption = switch encryption {
        case .s3Managed: .s3Managed
        case .bucketKey: .bucketKey
        case .kmsKey: .kmsKey(kmsKey)
        }
        unload.fileExtension = fileExtension.trimmingCharacters(in: .whitespaces)
        return unload
    }

    var sql: String? {
        try? statement?.sql(dialect: dialect)
    }

    var problem: String? {
        if source == .table, tableRef == nil { return "Type the table or view whose rows go to Amazon S3: its name, or schema.name." }
        if RedshiftS3Names.columns(partitionColumns, caseSensitive: dialect.isCaseSensitiveIdentifier) == nil {
            return "Type the partition columns separated by commas, or leave them out."
        }
        if !maxFileSize.trimmingCharacters(in: .whitespaces).isEmpty, maxFileSizeMB == nil { return "The largest file is a whole number of MB." }
        return statement?.problems().first
    }
}

struct RedshiftUnloadSheet: View {
    @Bindable var form: RedshiftUnloadForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax
    private let labelWidth: CGFloat = 110

    var body: some View {
        RelationalFormSheet(title: "UNLOAD to Amazon S3", subtitle: "UNLOAD writes a query’s rows to files in Amazon S3, from every slice of the "
                                + "cluster at once: to keep, share or load elsewhere. The cluster writes them with an IAM role that can reach the bucket.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 700) {
            FieldRow("Rows of", width: labelWidth) {
                Picker("Rows of", selection: $form.source) {
                    Text("A table or view").tag(RedshiftUnloadForm.Source.table)
                    Text("A query").tag(RedshiftUnloadForm.Source.query)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            if form.source == .table {
                FieldRow("Table", width: labelWidth) {
                    TextField("Table", text: $form.table, prompt: Text("orders, or schema.orders")).textFieldStyle(.roundedBorder).font(.code(12))
                        .frame(width: 300).accessibilityLabel("Table")
                }
            } else {
                FieldRow("Query", width: labelWidth) {
                    TextEditor(text: $form.query)
                        .font(.code(12))
                        .frame(height: 64)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                        .accessibilityLabel("Query")
                }
            }
            FieldRow("To", width: labelWidth) {
                TextField("Amazon S3 path", text: $form.destination, prompt: Text("s3://bucket/exports/orders_")).textFieldStyle(.roundedBorder)
                    .font(.code(12)).accessibilityLabel("Amazon S3 path")
            }
            RedshiftS3RoleField(role: $form.role, labelWidth: labelWidth)
            FieldRow("Format", width: labelWidth) {
                HStack(spacing: 12) {
                    Picker("Format", selection: $form.format) {
                        ForEach(RedshiftUnloadStatement.Format.allCases, id: \.self) { format in
                            Text(format == .text ? "Delimited text" : format.name).tag(format)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Picker("Compression", selection: $form.compression) {
                        ForEach(RedshiftUnloadStatement.Compression.allCases, id: \.self) { compression in
                            Text(compression == .none ? "Not compressed" : compression.rawValue.uppercased()).tag(compression)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(form.format == .parquet)
                }
            }
            if form.format == .csv || form.format == .text {
                FieldRow("", width: labelWidth) {
                    HStack(spacing: 12) {
                        Toggle("A header line naming the columns", isOn: $form.header).toggleStyle(.checkbox)
                        Text("Delimiter").font(.db(12)).foregroundStyle(Theme.textSecondary)
                        TextField("Delimiter", text: $form.delimiter, prompt: Text(form.format == .csv ? "," : "|")).textFieldStyle(.roundedBorder)
                            .font(.code(12)).frame(width: 40).accessibilityLabel("Delimiter")
                    }
                }
            }
            FieldRow("Files there", width: labelWidth) {
                Picker("Files there", selection: $form.overwrite) {
                    Text("Stop: leave them as they are").tag(RedshiftUnloadStatement.Overwrite.refuse)
                    Text("Replace those of the same names (ALLOWOVERWRITE)").tag(RedshiftUnloadStatement.Overwrite.allowOverwrite)
                    Text("Remove every file under the path first (CLEANPATH)").tag(RedshiftUnloadStatement.Overwrite.cleanPath)
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("Files", width: labelWidth) {
                HStack(spacing: 12) {
                    Toggle("One at a time, in order (PARALLEL OFF)", isOn: $form.inOrder).toggleStyle(.checkbox)
                    Text("Largest").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    TextField("Largest file", text: $form.maxFileSize, prompt: Text("6200")).textFieldStyle(.roundedBorder).frame(width: 64)
                        .accessibilityLabel("Largest file in MB")
                    Text("MB").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            DisclosureGroup("More options") { more }
                .font(.db(12))
        }
    }

    private var more: some View {
        VStack(alignment: .leading, spacing: 6) {
            FieldRow("Manifest", width: 120) {
                Picker("Manifest", selection: $form.manifest) {
                    Text("None").tag(RedshiftUnloadStatement.Manifest.none)
                    Text("A list of the files (MANIFEST)").tag(RedshiftUnloadStatement.Manifest.plain)
                    Text("With their columns and sizes (MANIFEST VERBOSE)").tag(RedshiftUnloadStatement.Manifest.verbose)
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("Partition by", width: 120) {
                HStack(spacing: 12) {
                    TextField("Partition by", text: $form.partitionColumns, prompt: Text("region, day: a folder for each value")).textFieldStyle(.roundedBorder)
                        .font(.code(12)).accessibilityLabel("Partition by")
                    Toggle("Keep them in the files too", isOn: $form.includesPartitionColumns).toggleStyle(.checkbox)
                        .disabled(form.partitionColumns.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            HStack(spacing: 6) {
                Toggle("NULL is written as", isOn: $form.setsNull).toggleStyle(.checkbox)
                TextField("NULL text", text: $form.nullAs).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 80).disabled(!form.setsNull)
                    .accessibilityLabel("NULL text")
            }
            Toggle("Every field in quotes (ADDQUOTES)", isOn: $form.addsQuotes).toggleStyle(.checkbox)
            Toggle("A backslash before delimiters, quotes and line breaks in values (ESCAPE)", isOn: $form.escape).toggleStyle(.checkbox)
            FieldRow("Encryption", width: 120) {
                HStack(spacing: 6) {
                    Picker("Encryption", selection: $form.encryption) {
                        Text("Amazon S3’s own").tag(RedshiftUnloadForm.Encryption.s3Managed)
                        Text("The bucket’s AWS KMS key (ENCRYPTED AUTO)").tag(RedshiftUnloadForm.Encryption.bucketKey)
                        Text("An AWS KMS key").tag(RedshiftUnloadForm.Encryption.kmsKey)
                    }
                    .labelsHidden()
                    .fixedSize()
                    if form.encryption == .kmsKey {
                        TextField("KMS key", text: $form.kmsKey, prompt: Text("The key’s ID or ARN")).textFieldStyle(.roundedBorder).font(.code(12))
                            .accessibilityLabel("AWS KMS key")
                    }
                }
            }
            FieldRow("Bucket Region", width: 120) {
                TextField("Region", text: $form.region, prompt: Text("The cluster’s own, or us-east-1")).textFieldStyle(.roundedBorder).font(.code(12))
                    .frame(width: 220).accessibilityLabel("Bucket Region")
            }
            FieldRow("Extension", width: 120) {
                TextField("Extension", text: $form.fileExtension, prompt: Text("csv, csv.gz")).textFieldStyle(.roundedBorder).font(.code(12))
                    .frame(width: 120).accessibilityLabel("File extension")
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - Parts

/// The IAM role a COPY or UNLOAD works as, with the sentence that says it's the only way the sheet authorizes one.
struct RedshiftS3RoleField: View {
    @Binding var role: String
    let labelWidth: CGFloat

    var body: some View {
        FieldRow("IAM role", width: labelWidth) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("IAM role", text: $role, prompt: Text("default, or arn:aws:iam::123456789012:role/name (several, chained, with commas)"))
                    .textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("IAM role")
                Text("“default” is the role set as the cluster’s or workgroup’s default. " + RedshiftS3Secrets.roleOnly)
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Redshift's choice, on or off.
struct RedshiftS3SwitchPicker: View {
    let title: String
    @Binding var selection: RedshiftS3Switch

    var body: some View {
        Picker(title, selection: $selection) {
            Text("Redshift’s choice").tag(RedshiftS3Switch.redshift)
            Text(title + " ON").tag(RedshiftS3Switch.on)
            Text(title + " OFF").tag(RedshiftS3Switch.off)
        }
        .labelsHidden()
        .fixedSize()
    }
}
