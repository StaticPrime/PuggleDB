import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// External tables' forms and reviews: New External Table…, Set Location… for a table or one of its partitions, Set
/// Table Properties…, Set File Format…, Add Partitions…, and the reviews that drop partitions and tables. Each statement
/// runs on its own, as Redshift requires; `onPartlyApplied` hears of a run whose first statements stayed done after a
/// later one failed.
extension RedshiftExternalForms {
    // MARK: Tables

    /// New External Table…: in one of `schemas` (AWS Glue Data Catalog and Hive metastore ones), `schema` chosen first;
    /// `onDone` gets the warnings and the table made.
    static func newTable(in schema: String?, schemas: [String], database: String, on connection: RelationalOpenConnection, over window: NSWindow?,
                         onDone: @escaping ([String], RelationalObjectRef) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect, !schemas.isEmpty else { return }
        let form = RedshiftExternalTableForm(database: database, schemas: schemas, schema: schema.flatMap { schemas.contains($0) ? $0 : nil } ?? schemas[0],
                                             dialect: dialect(connection))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let draft = form.draft
            let ref = draft.ref(in: database, dialect: form.dialect)
            return RedshiftSharingReview.make(title: "New External Table", message: "Make external table \(ref.schema).\(ref.name) in database \(database).",
                                              action: "Create Table", change: draft.createChange(dialect: form.dialect), database: database,
                                              on: connection) { warnings in
                onDone(warnings, ref)
            }
        }
        RelationalFormFlow.present("New External Table", over: window, flow: flow, form: form, resizable: true) {
            RedshiftExternalTableView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Set Location… for a table: ALTER TABLE … SET LOCATION.
    static func setLocation(of table: RelationalObjectRef, current: String, on connection: RelationalOpenConnection, over window: NSWindow?,
                            onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect else { return }
        let form = RedshiftExternalLocationForm(table: table, partition: nil, current: current)
        let flow = RelationalFormFlow()
        let dialect = dialect(connection)
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "Set Location", message: "Read \(table.schema).\(table.name)’s files from another place.", action: "Set Location",
                                              change: RedshiftExternalTables.setLocation(form.location, of: table, dialect: dialect), database: table.database,
                                              on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("Set Location", over: window, flow: flow, form: form) {
            RedshiftExternalLocationView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Set Table Properties…: ALTER TABLE … SET TABLE PROPERTIES for the properties typed. `current` is the table's
    /// properties now, shown above them; the ones not typed stay as they are.
    static func setProperties(of table: RelationalObjectRef, current: [String: String], on connection: RelationalOpenConnection, over window: NSWindow?,
                              onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect else { return }
        let form = RedshiftExternalPropertiesForm(table: table, current: current)
        let flow = RelationalFormFlow()
        let dialect = dialect(connection)
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "Set Table Properties", message: "Set table properties of \(table.schema).\(table.name).",
                                              action: "Set Properties", change: RedshiftExternalTables.setProperties(form.properties, of: table, dialect: dialect),
                                              database: table.database, on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("Set Table Properties", over: window, flow: flow, form: form, resizable: true) {
            RedshiftExternalPropertiesView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Set File Format…: ALTER TABLE … SET FILE FORMAT, to one of the formats Redshift sets. `current` is how the table
    /// reads its files now.
    static func setFileFormat(of table: RelationalObjectRef, current: RedshiftExternalFileFormat, on connection: RelationalOpenConnection,
                              over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect else { return }
        let form = RedshiftExternalFileFormatForm(table: table, current: current)
        let flow = RelationalFormFlow()
        let dialect = dialect(connection)
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil, let change = RedshiftExternalTables.setFileFormat(form.format, of: table, dialect: dialect) else { return nil }
            return RedshiftSharingReview.make(title: "Set File Format", message: "Read \(table.schema).\(table.name)’s files as \(form.format.title).",
                                              action: "Set File Format", change: change, database: table.database, on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("Set File Format", over: window, flow: flow, form: form) {
            RedshiftExternalFileFormatView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// DROP TABLE for external tables. One table's name is typed to drop it.
    static func dropTables(_ tables: [RelationalObjectRef], on connection: RelationalOpenConnection, over window: NSWindow?,
                           onPartlyApplied: (([String]) -> Void)? = nil, onDone: @escaping ([String]) -> Void) {
        guard let first = tables.first else { return }
        let change = RedshiftExternalTables.drop(tables, dialect: dialect(connection))
        RedshiftSharingReview.present(title: tables.count == 1 ? "Drop External Table" : "Drop External Tables",
                                      message: tables.count == 1 ? "Drop external table \(first.schema).\(first.name). Type its name to drop it."
                                          : "Drop external tables " + tables.map { "\($0.schema).\($0.name)" }.joined(separator: ", ") + ".",
                                      action: tables.count == 1 ? "Drop Table" : "Drop Tables", change: change, database: first.database,
                                      confirmName: tables.count == 1 ? first.name : nil, on: connection, over: window, onPartlyApplied: onPartlyApplied,
                                      onDone: onDone)
    }

    // MARK: Partitions

    /// Add Partitions…: a row for each partition, its folder under the table's location named after its values unless
    /// another is typed.
    static func addPartitions(to table: RelationalObjectRef, keys: [String], tableLocation: String, on connection: RelationalOpenConnection,
                              over window: NSWindow?, onPartlyApplied: (([String]) -> Void)? = nil, onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect, !keys.isEmpty else { return }
        let form = RedshiftExternalPartitionsForm(table: table, keys: keys, tableLocation: tableLocation)
        let flow = RelationalFormFlow()
        let dialect = dialect(connection)
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "Add Partitions", message: "Add partitions to \(table.schema).\(table.name).", action: "Add Partitions",
                                              change: RedshiftExternalTables.addPartitions(form.specs, to: table, ifNotExists: form.ifNotExists, dialect: dialect),
                                              database: table.database, on: connection, onPartlyApplied: onPartlyApplied, onDone: onDone)
        }
        RelationalFormFlow.present("Add Partitions", over: window, flow: flow, form: form, resizable: true) {
            RedshiftExternalPartitionsView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// ALTER TABLE … DROP PARTITION, one statement for each.
    static func dropPartitions(_ partitions: [RedshiftExternalPartitionSpec], from table: RelationalObjectRef, on connection: RelationalOpenConnection,
                               over window: NSWindow?, onPartlyApplied: (([String]) -> Void)? = nil, onDone: @escaping ([String]) -> Void) {
        guard !partitions.isEmpty else { return }
        let change = RedshiftExternalTables.dropPartitions(partitions, from: table, dialect: dialect(connection))
        RedshiftSharingReview.present(title: partitions.count == 1 ? "Drop Partition" : "Drop Partitions",
                                      message: partitions.count == 1 ? "Drop partition \(partitions[0].displayName) of \(table.schema).\(table.name)."
                                          : "Drop \(partitions.count) partitions of \(table.schema).\(table.name).",
                                      action: partitions.count == 1 ? "Drop Partition" : "Drop Partitions", change: change, database: table.database,
                                      on: connection, over: window, onPartlyApplied: onPartlyApplied, onDone: onDone)
    }

    /// Set Location… for a partition: ALTER TABLE … PARTITION (…) SET LOCATION.
    static func setPartitionLocation(_ partition: RedshiftExternalPartitionSpec, of table: RelationalObjectRef, on connection: RelationalOpenConnection,
                                     over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect else { return }
        let form = RedshiftExternalLocationForm(table: table, partition: partition, current: partition.location)
        let flow = RelationalFormFlow()
        let dialect = dialect(connection)
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "Set Partition Location", message: "Read partition \(partition.displayName)’s files from another place.",
                                              action: "Set Location",
                                              change: RedshiftExternalTables.setPartitionLocation(partition, to: form.location, of: table, dialect: dialect),
                                              database: table.database, on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("Set Partition Location", over: window, flow: flow, form: form) {
            RedshiftExternalLocationView(form: form, flow: flow, syntax: syntax)
        }
    }
}

// MARK: - New External Table

/// How a new external table's rows are split: by the file format itself, by delimiters, or by a SerDe.
enum RedshiftExternalRowKind: String, CaseIterable, Identifiable {
    case none, delimited, serde

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: "As the file format stores them"
        case .delimited: "Delimited text"
        case .serde: "SerDe"
        }
    }
}

/// The file format a new external table's form offers: STORED AS's words, or classes of its own.
enum RedshiftExternalFileFormatChoice: String, CaseIterable, Identifiable {
    case parquet, orc, textFile, avro, rcFile, sequenceFile, classes

    var id: String { rawValue }

    init(_ format: RedshiftExternalFileFormat) {
        switch format {
        case .parquet: self = .parquet
        case .orc: self = .orc
        case .textFile: self = .textFile
        case .avro: self = .avro
        case .rcFile: self = .rcFile
        case .sequenceFile: self = .sequenceFile
        case .classes: self = .classes
        }
    }

    func format(input: String, output: String) -> RedshiftExternalFileFormat {
        switch self {
        case .parquet: .parquet
        case .orc: .orc
        case .textFile: .textFile
        case .avro: .avro
        case .rcFile: .rcFile
        case .sequenceFile: .sequenceFile
        case .classes: .classes(input: input, output: output)
        }
    }

    var title: String { format(input: "", output: "").title }
}

/// The New External Table form's state.
@Observable
final class RedshiftExternalTableForm {
    let database: String
    /// The external schemas tables can be made in.
    let schemas: [String]
    let dialect: RedshiftDialect
    var schema: String
    var name = ""
    /// The kind of files: it sets the row and file formats, which can be changed after.
    var preset = RedshiftExternalTablePreset.parquet {
        didSet { if preset != oldValue { apply(preset) } }
    }
    var columns = [RedshiftExternalColumnDraft()]
    var partitionColumns: [RedshiftExternalColumnDraft] = []
    var rowKind = RedshiftExternalRowKind.none
    var fieldDelimiter = ","
    var lineDelimiter = ""
    var serde = ""
    var serdeProperties: [RedshiftExternalProperty] = []
    var fileFormat = RedshiftExternalFileFormatChoice.parquet
    var inputClass = ""
    var outputClass = ""
    var location = ""
    var properties: [RedshiftExternalProperty] = []

    init(database: String, schemas: [String], schema: String, dialect: RedshiftDialect) {
        self.database = database
        self.schemas = schemas
        self.schema = schema
        self.dialect = dialect
    }

    private func apply(_ preset: RedshiftExternalTablePreset) {
        switch preset.rowFormat {
        case .none:
            rowKind = .none
        case .delimited(let fields, let lines):
            rowKind = .delimited
            fieldDelimiter = fields
            lineDelimiter = lines
        case .serde(let serde, let properties):
            rowKind = .serde
            self.serde = serde
            serdeProperties = properties
        }
        fileFormat = RedshiftExternalFileFormatChoice(preset.fileFormat)
    }

    var rowFormat: RedshiftExternalRowFormat {
        switch rowKind {
        case .none: .none
        case .delimited: .delimited(fields: fieldDelimiter, lines: lineDelimiter)
        case .serde: .serde(serde, properties: serdeProperties)
        }
    }

    /// The table as the form describes it.
    var draft: RedshiftExternalTableDraft {
        var draft = RedshiftExternalTableDraft(schema: schema, name: name, columns: columns, preset: preset)
        draft.partitionColumns = partitionColumns
        draft.rowFormat = rowFormat
        draft.fileFormat = fileFormat.format(input: inputClass, output: outputClass)
        draft.location = location
        draft.properties = properties
        return draft
    }

    var problem: String? { draft.problem(dialect: dialect) }
}

struct RedshiftExternalTableView: View {
    @Bindable var form: RedshiftExternalTableForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    private static let labelWidth: CGFloat = 120

    var body: some View {
        RelationalFormSheet(title: "New External Table",
                            subtitle: "In database \(form.database). Its rows are files in Amazon S3, which Redshift Spectrum reads as queries run; making it changes no file.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 700) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    FieldRow("Schema", width: Self.labelWidth) {
                        Picker("Schema", selection: $form.schema) {
                            ForEach(form.schemas, id: \.self) { schema in Text(schema).tag(schema) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    FieldRow("Name", width: Self.labelWidth) {
                        TextField("Table name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Table name")
                    }
                    FieldRow("Files", width: Self.labelWidth) {
                        Picker("Kind of files", selection: $form.preset) {
                            ForEach(RedshiftExternalTablePreset.allCases) { preset in Text(preset.title).tag(preset) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    FieldRow("Location", width: Self.labelWidth) {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("s3://bucket/folder/", text: $form.location).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Location")
                            Text("The Amazon S3 folder with the files, or a manifest file that lists them. The IAM role of the schema must be able to read it.")
                                .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                    RedshiftExternalColumnsEditor(title: "Columns", addTitle: "Add Column", columns: $form.columns, labelWidth: Self.labelWidth)
                    RedshiftExternalColumnsEditor(title: "Partitioned by", addTitle: "Add Partition Column", columns: $form.partitionColumns,
                                                  labelWidth: Self.labelWidth,
                                                  note: "Columns whose values are in the folder names, a folder for each partition: day=2026-03-01/. Add the partitions once the table is made.")
                    Divider()
                    rowFormatFields
                    FieldRow("Stored as", width: Self.labelWidth) {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("File format", selection: $form.fileFormat) {
                                ForEach(RedshiftExternalFileFormatChoice.allCases) { choice in Text(choice.title).tag(choice) }
                            }
                            .labelsHidden().fixedSize()
                            if form.fileFormat == .classes {
                                TextField("Input format class", text: $form.inputClass).textFieldStyle(.roundedBorder).font(.code(12))
                                    .accessibilityLabel("Input format class")
                                TextField("Output format class", text: $form.outputClass).textFieldStyle(.roundedBorder).font(.code(12))
                                    .accessibilityLabel("Output format class")
                            }
                        }
                    }
                    Divider()
                    RedshiftExternalPropertiesEditor(title: "Table properties", properties: $form.properties, hints: RedshiftExternalTables.propertyHints,
                                                     labelWidth: Self.labelWidth)
                }
                .padding(.trailing, 12)
            }
            .frame(minHeight: 360, idealHeight: 500)
        }
    }

    @ViewBuilder
    private var rowFormatFields: some View {
        FieldRow("Rows", width: Self.labelWidth) {
            Picker("Row format", selection: $form.rowKind) {
                ForEach(RedshiftExternalRowKind.allCases) { kind in Text(kind.title).tag(kind) }
            }
            .labelsHidden().fixedSize()
        }
        switch form.rowKind {
        case .none:
            EmptyView()
        case .delimited:
            FieldRow("Fields end at", width: Self.labelWidth) {
                HStack(spacing: 8) {
                    TextField("\\001", text: $form.fieldDelimiter).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                        .accessibilityLabel("Field delimiter")
                    Text("Lines end at").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    TextField("\\n", text: $form.lineDelimiter).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                        .accessibilityLabel("Line delimiter")
                }
            }
            FieldRow("", width: Self.labelWidth) {
                Text("One character, or an escape: \\t for a tab, or octal \\001 to \\177. Empty for Redshift’s own: \\001 and a line break.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        case .serde:
            FieldRow("SerDe", width: Self.labelWidth) {
                HStack(spacing: 4) {
                    TextField("Class name", text: $form.serde).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("SerDe class")
                    Menu {
                        ForEach(RedshiftExternalTables.serdes, id: \.self) { serde in Button(serde) { form.serde = serde } }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .menuStyle(.borderlessButton).fixedSize().help("The SerDes Redshift documents")
                }
            }
            RedshiftExternalPropertiesEditor(title: "SerDe properties", properties: $form.serdeProperties, hints: [], labelWidth: Self.labelWidth)
        }
    }
}

/// A list of columns to type: name and type, with the types external tables take offered.
struct RedshiftExternalColumnsEditor: View {
    let title: String
    let addTitle: String
    @Binding var columns: [RedshiftExternalColumnDraft]
    let labelWidth: CGFloat
    var note: String?

    var body: some View {
        FieldRow(title, width: labelWidth) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach($columns) { $column in
                    HStack(spacing: 6) {
                        TextField("Name", text: $column.name).textFieldStyle(.roundedBorder).font(.code(12)).frame(minWidth: 140)
                            .accessibilityLabel("Column name")
                        TextField("Type", text: $column.type).textFieldStyle(.roundedBorder).font(.code(12)).frame(minWidth: 150)
                            .accessibilityLabel("Column type")
                        Menu {
                            ForEach(RedshiftExternalTables.columnTypes, id: \.self) { type in Button(type) { column.type = type } }
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .menuStyle(.borderlessButton).fixedSize().help("Types an external table’s columns take")
                        IconButton(symbol: "minus.circle", help: "Remove the column", size: 22, iconSize: 11) {
                            columns.removeAll { $0.id == column.id }
                        }
                    }
                }
                Button(addTitle) { columns.append(RedshiftExternalColumnDraft()) }
                if let note {
                    Text(note).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A list of `'key'='value'` properties to type, with the documented ones offered; one the table has already starts at
/// its value in `current`.
struct RedshiftExternalPropertiesEditor: View {
    let title: String
    @Binding var properties: [RedshiftExternalProperty]
    let hints: [RedshiftExternalPropertyHint]
    let labelWidth: CGFloat
    var current: [String: String] = [:]

    var body: some View {
        FieldRow(title, width: labelWidth) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach($properties) { $property in
                    HStack(spacing: 6) {
                        TextField("Name", text: $property.key).textFieldStyle(.roundedBorder).font(.code(12)).frame(minWidth: 170)
                            .accessibilityLabel("Property name")
                        TextField("Value", text: $property.value).textFieldStyle(.roundedBorder).font(.code(12)).frame(minWidth: 120)
                            .accessibilityLabel("Property value")
                        if let hint = hints.first(where: { $0.key == property.key }) {
                            if !hint.choices.isEmpty {
                                Menu {
                                    ForEach(hint.choices, id: \.self) { choice in Button(choice) { property.value = choice } }
                                } label: {
                                    Image(systemName: "chevron.down")
                                }
                                .menuStyle(.borderlessButton).fixedSize()
                            }
                            Image(systemName: "info.circle").foregroundStyle(Theme.textTertiary).help(hint.help)
                        }
                        IconButton(symbol: "minus.circle", help: "Remove the property", size: 22, iconSize: 11) {
                            properties.removeAll { $0.id == property.id }
                        }
                    }
                }
                if hints.isEmpty {
                    Button("Add Property") { properties.append(RedshiftExternalProperty()) }
                } else {
                    Menu("Add Property") {
                        ForEach(hints.filter { hint in !properties.contains { $0.key == hint.key } }) { hint in
                            Button(hint.key) { properties.append(RedshiftExternalProperty(key: hint.key, value: current[hint.key] ?? hint.choices.first ?? "")) }
                                .help(hint.help)
                        }
                        Divider()
                        Button("Other") { properties.append(RedshiftExternalProperty()) }
                    }
                    .fixedSize()
                }
            }
        }
    }
}

// MARK: - Set Location

/// The Set Location form's state: a table's location, or one partition's.
@Observable
final class RedshiftExternalLocationForm {
    let table: RelationalObjectRef
    /// The partition whose location changes; nil for the table's.
    let partition: RedshiftExternalPartitionSpec?
    let current: String
    var location: String

    init(table: RelationalObjectRef, partition: RedshiftExternalPartitionSpec?, current: String) {
        self.table = table
        self.partition = partition
        self.current = current
        location = current
    }

    var problem: String? {
        if let problem = RedshiftExternalTables.locationProblem(location) { return problem }
        let place = location.trimmingCharacters(in: .whitespacesAndNewlines)
        return place == current ? "It reads from there already: type the new location." : nil
    }
}

struct RedshiftExternalLocationView: View {
    @Bindable var form: RedshiftExternalLocationForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: form.partition.map { "Set Location of \($0.displayName)" } ?? "Set Location of \(form.table.name)",
                            subtitle: form.partition == nil
                                ? "\(form.table.schema).\(form.table.name) reads its files from the new place from now on. Its partitions keep their own locations, and no file is moved."
                                : "The partition reads its files from the new place from now on. No file is moved.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 600) {
            FieldRow("Now", width: 70) {
                Text(form.current.isEmpty ? "No location" : form.current).font(.code(12)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            FieldRow("New", width: 70) {
                TextField("s3://bucket/folder/", text: $form.location).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("New location")
            }
        }
    }
}

// MARK: - Set Table Properties

/// The Set Table Properties form's state: the table's properties now, and the ones to set.
@Observable
final class RedshiftExternalPropertiesForm {
    let table: RelationalObjectRef
    /// The table's properties now, by name, as SVV_EXTERNAL_TABLES gives them.
    let current: [String: String]
    var properties: [RedshiftExternalProperty] = []

    init(table: RelationalObjectRef, current: [String: String]) {
        self.table = table
        self.current = current
    }

    /// The properties now, by name.
    var currentList: [(key: String, value: String)] {
        current.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) }
    }

    var problem: String? { RedshiftExternalTables.propertiesProblem(properties, current: current) }
}

struct RedshiftExternalPropertiesView: View {
    @Bindable var form: RedshiftExternalPropertiesForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Set Table Properties of \(form.table.name)",
                            subtitle: "Each property added is set on \(form.table.schema).\(form.table.name), and its other properties stay as they are. Names are case-sensitive.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 640) {
            FieldRow("Now", width: 110) {
                if form.current.isEmpty {
                    Text("No table properties").foregroundStyle(Theme.textSecondary)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(form.currentList, id: \.key) { property in
                            Text(property.key + " = " + property.value).font(.code(12)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            RedshiftExternalPropertiesEditor(title: "Set", properties: $form.properties, hints: RedshiftExternalTables.propertyHints, labelWidth: 110,
                                             current: form.current)
        }
    }
}

// MARK: - Set File Format

/// The Set File Format form's state: how the table reads its files now, and the format chosen, one Redshift sets.
@Observable
final class RedshiftExternalFileFormatForm {
    let table: RelationalObjectRef
    let current: RedshiftExternalFileFormat
    var format: RedshiftExternalFileFormat

    init(table: RelationalObjectRef, current: RedshiftExternalFileFormat) {
        self.table = table
        self.current = current
        format = RedshiftExternalFileFormat.settable.contains(current) ? current : RedshiftExternalFileFormat.settable[0]
    }

    var problem: String? { RedshiftExternalTables.fileFormatProblem(format, current: current) }
}

struct RedshiftExternalFileFormatView: View {
    @Bindable var form: RedshiftExternalFileFormatForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Set File Format of \(form.table.name)",
                            subtitle: "\(form.table.schema).\(form.table.name) reads its files as the new format from now on. No file is converted, so choose the format the files are in.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 560) {
            FieldRow("Now", width: 70) {
                Text(currentText).font(.code(12)).foregroundStyle(Theme.textSecondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            FieldRow("New", width: 70) {
                Picker("New file format", selection: $form.format) {
                    ForEach(RedshiftExternalFileFormat.settable, id: \.self) { format in Text(format.title).tag(format) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    /// The format now: its name, or the input class a table of classes of its own reads with.
    private var currentText: String {
        if case .classes(let input, _) = form.current { return input.isEmpty ? form.current.title : input }
        return form.current.title
    }
}

// MARK: - Add Partitions

/// The Add Partitions form's state: a row for each partition.
@Observable
final class RedshiftExternalPartitionsForm {
    /// A partition to add: a value for each partition column, and its folder; empty for the folder named after its values
    /// under the table's location.
    struct Row: Identifiable {
        let id = UUID()
        var values: [String]
        var location = ""
    }

    let table: RelationalObjectRef
    let keys: [String]
    let tableLocation: String
    var rows: [Row]
    var ifNotExists = true

    init(table: RelationalObjectRef, keys: [String], tableLocation: String) {
        self.table = table
        self.keys = keys
        self.tableLocation = tableLocation
        rows = [Row(values: Array(repeating: "", count: keys.count))]
    }

    /// The folder named after a partition's values under the table's location, as Hive names them: `day=2026-03-01/`.
    func suggestedLocation(for values: [String]) -> String {
        guard !tableLocation.isEmpty, !values.contains(where: \.isEmpty) else { return "" }
        let base = tableLocation.hasSuffix("/") ? tableLocation : tableLocation + "/"
        return base + zip(keys, values).map { "\($0)=\($1)/" }.joined()
    }

    func addRow() {
        rows.append(Row(values: Array(repeating: "", count: keys.count)))
    }

    var specs: [RedshiftExternalPartitionSpec] {
        rows.map { row in
            RedshiftExternalPartitionSpec(values: zip(keys, row.values).map { RedshiftExternalPartitionValue(column: $0, value: $1) },
                                          location: row.location.trimmingCharacters(in: .whitespaces).isEmpty ? suggestedLocation(for: row.values) : row.location)
        }
    }

    var problem: String? {
        if rows.contains(where: { $0.values.contains { $0.isEmpty } }) {
            return keys.count == 1 ? "Give each partition a value for \(keys[0])." : "Give each partition a value for each of \(keys.joined(separator: ", "))."
        }
        return RedshiftExternalTables.partitionProblem(specs, keys: keys)
    }
}

struct RedshiftExternalPartitionsView: View {
    @Bindable var form: RedshiftExternalPartitionsForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Add Partitions to \(form.table.name)",
                            subtitle: "Each partition is a folder of files for one value of \(form.keys.joined(separator: ", ")). An empty location is the folder named after its values under the table’s.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 720) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(form.keys, id: \.self) { key in Text(key).font(.code(11.5, .semibold)).frame(width: 120, alignment: .leading) }
                        Text("Location").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    }
                    ForEach($form.rows) { $row in
                        HStack(spacing: 6) {
                            ForEach(form.keys.indices, id: \.self) { index in
                                TextField(form.keys[index], text: $row.values[index]).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 120)
                                    .accessibilityLabel("Value of \(form.keys[index])")
                            }
                            TextField(form.suggestedLocation(for: row.values).isEmpty ? "s3://bucket/folder/" : form.suggestedLocation(for: row.values),
                                      text: $row.location)
                                .textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Partition location")
                            IconButton(symbol: "minus.circle", help: "Remove the partition", size: 22, iconSize: 11, isDisabled: form.rows.count == 1) {
                                form.rows.removeAll { $0.id == row.id }
                            }
                        }
                    }
                    Button("Add Partition") { form.addRow() }
                }
                .padding(.trailing, 12)
            }
            .frame(minHeight: 120, idealHeight: 220)
            Toggle("Skip a partition the table has already (IF NOT EXISTS)", isOn: $form.ifNotExists).toggleStyle(.checkbox)
        }
    }
}
