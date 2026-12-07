import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What can be done to datashares, each showing its SQL first with what every statement shares and with whom
/// (`RedshiftSharingReview`): New Datashare…, Add Objects…, Grant Usage…, Create Database… and Grant Usage on a
/// database made from a datashare go through a form; removing objects, new objects in a schema, public access,
/// revoking and dropping go straight to their review. `onDone` gets what Redshift warned about.
///
/// A datashare's changes run in the database it shares from, the connection's own for a new one unless another is
/// chosen; a database made from a datashare, and grants on it, run in the connection's own database.
@MainActor
enum RedshiftDatashareForms {
    /// The session's dialect, which knows whether names keep their case.
    static func dialect(_ connection: RelationalOpenConnection) -> RedshiftDialect {
        connection.dialect as? RedshiftDialect ?? RedshiftDialect()
    }

    /// The connection's own database.
    static func ownDatabase(_ connection: RelationalOpenConnection) -> String {
        connection.redshiftSession?.defaultDatabase ?? connection.redshiftProfile?.effectiveDatabase ?? ""
    }

    /// The database a datashare's changes run in: the one it shares from, else the connection's own.
    static func database(of share: RedshiftDatashareInfo, on connection: RelationalOpenConnection) -> String {
        share.sourceDatabase.isEmpty ? ownDatabase(connection) : share.sourceDatabase
    }

    /// What every change to a datashare AWS Data Exchange manages warns.
    private static func warning(for share: RedshiftDatashareInfo) -> String? {
        share.isManagedByDataExchange ? RedshiftDatashares.dataExchangeNote : nil
    }

    // MARK: Forms

    /// New Datashare…: its name, the database it shares from, public access, and, if wanted, a schema with every table and
    /// view in it and a consumer to grant it to.
    static func newDatashare(on connection: RelationalOpenConnection, database: String? = nil, over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect else { return }
        let form = RedshiftDatashareCreateForm(database: database ?? ownDatabase(connection), databases: connection.databases?.map(\.name) ?? [],
                                            dialect: dialect(connection))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "New Datashare", message: "Make datashare \(form.storedName), sharing from database \(form.database).",
                                              action: "Create Datashare", change: form.change, database: form.database, on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("New Datashare", over: window, flow: flow, form: form) {
            RedshiftDatashareCreateView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Add Objects…: a schema, tables and views, a function, a procedure, or every table or function in a schema, its
    /// schema shared first when the datashare doesn't share it yet.
    static func addObjects(to share: RedshiftDatashareInfo, shared: [RedshiftDatashareObjectInfo], consumers: [RedshiftDatashareConsumerInfo],
                           on connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, share.direction == .outbound, let syntax = connection.dialect else { return }
        let sharedSchemas = Set(shared.filter { $0.kind == .schema }.map(\.name))
        let form = RedshiftDatashareObjectsForm(share: share, schema: sharedSchemas.sorted().first ?? "public", sharedSchemas: sharedSchemas,
                                                consumers: consumers.map { $0.consumer(producerAccount: share.producerAccount) }, dialect: dialect(connection))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "Add to Datashare", message: "Share more of database \(database(of: share, on: connection)) through \(share.name).",
                                              action: "Add to Datashare", change: form.change, database: database(of: share, on: connection),
                                              warning: warning(for: share), on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("Add to Datashare", over: window, flow: flow, form: form) {
            RedshiftDatashareObjectsView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Grant Usage…: a namespace of this account, or another AWS account, directly or through the AWS Glue Data Catalog.
    static func grantUsage(on share: RedshiftDatashareInfo, on connection: RelationalOpenConnection, over window: NSWindow?,
                           onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, share.direction == .outbound, let syntax = connection.dialect else { return }
        let form = RedshiftDatashareConsumerForm(share: share, dialect: dialect(connection))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "Grant Datashare", message: "Grant \(share.name) to \(form.consumer.description).", action: "Grant Usage",
                                              change: form.change, database: database(of: share, on: connection), warning: warning(for: share),
                                              on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("Grant Datashare", over: window, flow: flow, form: form) {
            RedshiftDatashareConsumerView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Create Database…: a database that reads an inbound datashare, made on its own; `onDone` gets the warnings and the
    /// database's name.
    static func createDatabase(from share: RedshiftDatashareInfo, on connection: RelationalOpenConnection, over window: NSWindow?,
                               onDone: @escaping ([String], String) -> Void) {
        guard !connection.isReadOnly, share.direction == .inbound, let syntax = connection.dialect else { return }
        let form = RedshiftDatashareDatabaseForm(share: share, dialect: dialect(connection))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let name = form.storedName
            return RedshiftSharingReview.make(title: "Create Database from Datashare", message: "Make database \(name) from \(share.name).",
                                              action: "Create Database", change: form.change, database: ownDatabase(connection), on: connection) { warnings in
                onDone(warnings, name)
            }
        }
        RelationalFormFlow.present("Create Database from Datashare", over: window, flow: flow, form: form) {
            RedshiftDatashareDatabaseView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Grant Usage on a database made from a datashare: to a user, a role, a group or everyone, with Access's GRANT.
    static func grantDatabaseUsage(_ database: String, on connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect else { return }
        let form = RedshiftDatashareDatabaseGrantForm(database: database)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            return RedshiftSharingReview.make(title: "Grant Usage on Database", message: "Let \(form.granteeDescription) read database \(database).",
                                              action: "Grant Usage", change: form.change, database: form.statementDatabase(default: ownDatabase(connection)),
                                              on: connection, onDone: onDone)
        }
        RelationalFormFlow.present("Grant Usage on Database", over: window, flow: flow, form: form) {
            RedshiftDatashareDatabaseGrantView(form: form, flow: flow, syntax: syntax)
        }
    }

    // MARK: Reviews

    static func remove(_ objects: [RedshiftDatashareObject], from share: RedshiftDatashareInfo, shared: [RedshiftDatashareObjectInfo],
                       on connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        guard !objects.isEmpty else { return }
        let change = RedshiftDatashares.remove(objects, from: share.name, shared: shared, dialect: dialect(connection))
        RedshiftSharingReview.present(title: "Remove from Datashare", message: "Stop sharing " + objects.map(\.description).joined(separator: ", ") + " through \(share.name).",
                                      action: "Remove", change: change, database: database(of: share, on: connection), warning: warning(for: share),
                                      on: connection, over: window, onDone: onDone)
    }

    static func setIncludeNew(_ isOn: Bool, schema: String, share: RedshiftDatashareInfo, on connection: RelationalOpenConnection, over window: NSWindow?,
                              onDone: @escaping ([String]) -> Void) {
        let change = RedshiftDatashares.setIncludeNew(isOn, schema: schema, share: share.name, dialect: dialect(connection))
        RedshiftSharingReview.present(title: isOn ? "Share New Objects" : "Stop Sharing New Objects",
                                      message: isOn ? "Share what’s made in schema \(schema) from now on through \(share.name)."
                                          : "Stop sharing what’s made in schema \(schema) from now on.",
                                      action: isOn ? "Share New Objects" : "Stop Sharing New Objects", change: change, database: database(of: share, on: connection),
                                      warning: warning(for: share), on: connection, over: window, onDone: onDone)
    }

    static func setPubliclyAccessible(_ isOn: Bool, share: RedshiftDatashareInfo, on connection: RelationalOpenConnection, over window: NSWindow?,
                                      onDone: @escaping ([String]) -> Void) {
        let change = RedshiftDatashares.setPubliclyAccessible(isOn, share: share.name, dialect: dialect(connection))
        RedshiftSharingReview.present(title: isOn ? "Turn On Public Access" : "Turn Off Public Access",
                                      message: isOn ? "Let clusters that are publicly accessible use \(share.name)."
                                          : "Stop clusters that are publicly accessible from using \(share.name).",
                                      action: isOn ? "Turn On" : "Turn Off", change: change, database: database(of: share, on: connection), warning: warning(for: share),
                                      on: connection, over: window, onDone: onDone)
    }

    static func revokeUsage(on share: RedshiftDatashareInfo, from consumers: [RedshiftDatashareConsumer], on connection: RelationalOpenConnection,
                            over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        guard !consumers.isEmpty else { return }
        let change = RedshiftDatashares.revokeUsage(on: share.name, from: consumers, dialect: dialect(connection))
        RedshiftSharingReview.present(title: "Revoke Datashare", message: "Take \(share.name) back from " + consumers.map(\.description).joined(separator: ", ") + ".",
                                      action: "Revoke", change: change, database: database(of: share, on: connection), warning: warning(for: share),
                                      on: connection, over: window, onDone: onDone)
    }

    static func drop(_ share: RedshiftDatashareInfo, on connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping ([String]) -> Void) {
        let change = RedshiftDatashares.drop(share.name, dialect: dialect(connection))
        RedshiftSharingReview.present(title: "Drop Datashare", message: "Drop \(share.name). Type its name to drop it.", action: "Drop Datashare", change: change,
                                      database: database(of: share, on: connection), confirmName: share.name, warning: warning(for: share),
                                      on: connection, over: window, onDone: onDone)
    }
}

// MARK: - New Datashare

/// A consumer as a form takes it: a namespace's GUID or an AWS account's number.
enum RedshiftDatashareConsumerKind: String, CaseIterable, Identifiable {
    case namespace, account

    var id: String { rawValue }

    var title: String {
        switch self {
        case .namespace: "Namespace"
        case .account: "AWS account"
        }
    }
}

/// The New Datashare form's state.
@Observable
final class RedshiftDatashareCreateForm {
    let databases: [String]
    let dialect: RedshiftDialect
    var name = ""
    var database: String
    var publiclyAccessible = false
    /// A schema to share with every table and view in it now; "" for none.
    var schema = ""
    /// Share what's made in the schema from now on too (a superuser's change).
    var includeNew = false
    var grants = false
    var consumerKind = RedshiftDatashareConsumerKind.namespace
    var consumerValue = ""
    var viaDataCatalog = false

    init(database: String, databases: [String], dialect: RedshiftDialect) {
        self.database = database
        self.databases = databases.contains(database) || database.isEmpty ? databases : [database] + databases
        self.dialect = dialect
    }

    var storedName: String { RedshiftSharingNames.newName(name, dialect: dialect) }

    private var schemaName: String { RedshiftSharingNames.newName(schema, dialect: dialect) }

    var consumer: RedshiftDatashareConsumer {
        consumerKind == .namespace ? .namespace(consumerValue) : .account(consumerValue, viaDataCatalog: viaDataCatalog)
    }

    var change: RedshiftSharingChange {
        let objects: [RedshiftDatashareObject] = schemaName.isEmpty ? [] : [.schema(schemaName), .allTables(schema: schemaName)]
        var change = RedshiftDatashares.create(name, publiclyAccessible: publiclyAccessible, objects: objects, consumers: grants ? [consumer] : [],
                                               database: database, dialect: dialect)
        if includeNew, !schemaName.isEmpty {
            let more = RedshiftDatashares.setIncludeNew(true, schema: schemaName, share: storedName, dialect: dialect)
            change.statements += more.statements
            change.notes += more.notes
        }
        return change
    }

    var problem: String? {
        if let problem = RedshiftDatashares.nameProblem(name) { return problem }
        if database.isEmpty { return "Choose the database it shares from." }
        if !schemaName.isEmpty, let problem = RedshiftSharingNames.problem(schemaName, naming: "the schema") { return problem }
        if grants, let problem = consumer.problem { return problem }
        return nil
    }
}

struct RedshiftDatashareCreateView: View {
    @Bindable var form: RedshiftDatashareCreateForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    private static let labelWidth: CGFloat = 110

    var body: some View {
        RelationalFormSheet(title: "New Datashare",
                            subtitle: "A datashare lets other namespaces and AWS accounts read this database’s data as it is now, without copying it. "
                                + "Review SQL… shows what each statement shares and with whom.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 600) {
            FieldRow("Name", width: Self.labelWidth) {
                TextField("Datashare name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Datashare name")
            }
            FieldRow("Shares from", width: Self.labelWidth) {
                Picker("Database", selection: $form.database) {
                    ForEach(form.databases, id: \.self) { database in Text(database).tag(database) }
                }
                .labelsHidden().fixedSize()
                .help("The database whose schemas, tables, views and functions it shares")
            }
            FieldRow("", width: Self.labelWidth) {
                Toggle("Publicly accessible clusters can use it too", isOn: $form.publiclyAccessible).toggleStyle(.checkbox)
            }
            FieldRow("Schema", width: Self.labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Schema", text: $form.schema, prompt: Text("None yet")).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Schema to share")
                    Text("A schema shares every table and view in it now. Add more later with Add Objects….").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    Toggle("Share what’s made in it from now on too (a superuser’s change)", isOn: $form.includeNew).toggleStyle(.checkbox)
                        .disabled(form.schema.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            FieldRow("", width: Self.labelWidth) {
                Toggle("Grant it now", isOn: $form.grants).toggleStyle(.checkbox)
            }
            if form.grants {
                RedshiftDatashareConsumerFields(kind: $form.consumerKind, value: $form.consumerValue, viaDataCatalog: $form.viaDataCatalog, labelWidth: Self.labelWidth)
            }
        }
    }
}

/// A consumer's fields: a namespace's GUID, or an AWS account's number with the data catalog choice.
struct RedshiftDatashareConsumerFields: View {
    @Binding var kind: RedshiftDatashareConsumerKind
    @Binding var value: String
    @Binding var viaDataCatalog: Bool
    let labelWidth: CGFloat

    var body: some View {
        FieldRow("Grant to", width: labelWidth) {
            Picker("Consumer", selection: $kind) {
                ForEach(RedshiftDatashareConsumerKind.allCases) { kind in Text(kind.title).tag(kind) }
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
        }
        FieldRow(kind == .namespace ? "Namespace" : "Account", width: labelWidth) {
            VStack(alignment: .leading, spacing: 4) {
                TextField(kind == .namespace ? "Namespace GUID" : "12-digit account number", text: $value).textFieldStyle(.roundedBorder).font(.code(12))
                    .accessibilityLabel(kind == .namespace ? "Consumer namespace" : "Consumer account")
                Text(kind == .namespace ? "The consumer runs SELECT current_namespace to find it."
                     : "An administrator of this account authorizes it in the AWS console before the other account can use it.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                if kind == .account {
                    Toggle("Share it through the AWS Glue Data Catalog", isOn: $viaDataCatalog).toggleStyle(.checkbox)
                }
            }
        }
    }
}

// MARK: - Add Objects

/// What Add Objects… shares.
enum RedshiftDatashareObjectKind: String, CaseIterable, Identifiable {
    case schema, tables, function, procedure, allTables, allFunctions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .schema: "Schema"
        case .tables: "Tables and views"
        case .function: "Function"
        case .procedure: "Stored procedure"
        case .allTables: "Every table and view in the schema"
        case .allFunctions: "Every function in the schema"
        }
    }
}

/// The Add Objects form's state.
@Observable
final class RedshiftDatashareObjectsForm {
    let share: RedshiftDatashareInfo
    let sharedSchemas: Set<String>
    let consumers: [RedshiftDatashareConsumer]
    let dialect: RedshiftDialect
    var kind = RedshiftDatashareObjectKind.tables
    var schema: String
    /// Tables' and views' names, separated by commas or lines; a routine's name.
    var names = ""
    /// A routine's arguments' types: `integer, varchar`.
    var arguments = ""

    init(share: RedshiftDatashareInfo, schema: String, sharedSchemas: Set<String>, consumers: [RedshiftDatashareConsumer], dialect: RedshiftDialect) {
        self.share = share
        self.schema = schema
        self.sharedSchemas = sharedSchemas
        self.consumers = consumers
        self.dialect = dialect
    }

    private func folded(_ text: String) -> String { RedshiftSharingNames.newName(text, dialect: dialect) }

    var objects: [RedshiftDatashareObject] {
        let schema = folded(schema)
        switch kind {
        case .schema:
            return [.schema(schema)]
        case .tables:
            return names.split(whereSeparator: { $0 == "," || $0.isNewline }).map { folded(String($0)) }.filter { !$0.isEmpty }
                .map { .table(schema: schema, name: $0) }
        case .function:
            return [.function(schema: schema, name: folded(names), arguments: arguments)]
        case .procedure:
            return [.procedure(schema: schema, name: folded(names), arguments: arguments)]
        case .allTables:
            return [.allTables(schema: schema)]
        case .allFunctions:
            return [.allFunctions(schema: schema)]
        }
    }

    var change: RedshiftSharingChange {
        RedshiftDatashares.add(objects, to: share.name, sharedSchemas: sharedSchemas, consumers: consumers, dialect: dialect)
    }

    var problem: String? {
        if objects.isEmpty { return kind == .tables ? "Type the names of the tables and views to share." : "Choose what to share." }
        if kind == .schema, sharedSchemas.contains(folded(schema)) { return "\(share.name) shares schema \(folded(schema)) already." }
        return objects.lazy.compactMap(\.problem).first
    }
}

struct RedshiftDatashareObjectsView: View {
    @Bindable var form: RedshiftDatashareObjectsForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    private static let labelWidth: CGFloat = 100

    var body: some View {
        RelationalFormSheet(title: "Add to \(form.share.name)",
                            subtitle: "What’s added is shared with \(form.consumers.isEmpty ? "no one yet: grant the datashare to a consumer too" : "its consumers at once"). "
                                + "A schema is shared before what’s in it.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 580) {
            FieldRow("Share", width: Self.labelWidth) {
                Picker("Kind", selection: $form.kind) {
                    ForEach(RedshiftDatashareObjectKind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                .labelsHidden().fixedSize()
            }
            FieldRow("Schema", width: Self.labelWidth) {
                TextField("Schema", text: $form.schema).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Schema")
            }
            switch form.kind {
            case .tables:
                FieldRow("Names", width: Self.labelWidth) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("orders, customers", text: $form.names, axis: .vertical).textFieldStyle(.roundedBorder).font(.code(12)).lineLimit(2...5)
                            .accessibilityLabel("Table and view names")
                        Text("Separate names with commas or lines. Views, late-binding views and materialized views are shared as tables are.")
                            .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            case .function, .procedure:
                FieldRow("Name", width: Self.labelWidth) {
                    TextField(form.kind == .function ? "Function name" : "Procedure name", text: $form.names).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel(form.kind == .function ? "Function name" : "Procedure name")
                }
                FieldRow("Arguments", width: Self.labelWidth) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("integer, varchar", text: $form.arguments).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Argument types")
                        Text(form.kind == .function ? "Its arguments’ types, which tell overloads apart; empty for none. Only SQL functions can be shared."
                             : "Its arguments’ types; empty for none. A procedure is granted to the datashare rather than added.")
                            .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            case .schema:
                FieldRow("", width: Self.labelWidth) {
                    Text("Sharing a schema shares nothing in it by itself: add its tables, views and functions too.")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            case .allTables, .allFunctions:
                FieldRow("", width: Self.labelWidth) {
                    Text("Those there now. To share what’s made later too, turn on New Objects for the schema.")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Grant Usage

/// The Grant Datashare form's state.
@Observable
final class RedshiftDatashareConsumerForm {
    let share: RedshiftDatashareInfo
    let dialect: RedshiftDialect
    var kind = RedshiftDatashareConsumerKind.namespace
    var value = ""
    var viaDataCatalog = false

    init(share: RedshiftDatashareInfo, dialect: RedshiftDialect) {
        self.share = share
        self.dialect = dialect
    }

    var consumer: RedshiftDatashareConsumer {
        kind == .namespace ? .namespace(value) : .account(value, viaDataCatalog: viaDataCatalog)
    }

    var change: RedshiftSharingChange { RedshiftDatashares.grantUsage(on: share.name, to: consumer, dialect: dialect) }

    var problem: String? { consumer.problem }
}

struct RedshiftDatashareConsumerView: View {
    @Bindable var form: RedshiftDatashareConsumerForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Grant \(form.share.name)",
                            subtitle: "A consumer reads everything the datashare shares once it makes a database from it. Each GRANT names one consumer.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 560) {
            RedshiftDatashareConsumerFields(kind: $form.kind, value: $form.value, viaDataCatalog: $form.viaDataCatalog, labelWidth: 90)
        }
    }
}

// MARK: - Create Database

/// The Create Database from Datashare form's state.
@Observable
final class RedshiftDatashareDatabaseForm {
    let share: RedshiftDatashareInfo
    let dialect: RedshiftDialect
    var name: String
    var producerNamespace: String
    var producerAccount: String
    var withPermissions = false

    init(share: RedshiftDatashareInfo, dialect: RedshiftDialect) {
        self.share = share
        self.dialect = dialect
        let base = share.name.hasSuffix("_share") ? String(share.name.dropLast("_share".count)) : share.name
        name = base.isEmpty || base == share.name ? share.name + "_db" : base
        producerNamespace = share.producerNamespace
        producerAccount = share.producerAccount
    }

    var storedName: String { RedshiftSharingNames.newName(name, dialect: dialect) }

    var change: RedshiftSharingChange {
        RedshiftDatashares.createDatabase(name, from: share.name, producerNamespace: producerNamespace, producerAccount: producerAccount,
                                          withPermissions: withPermissions, dialect: dialect)
    }

    var problem: String? {
        RedshiftDatashares.databaseProblem(name, producerNamespace: producerNamespace, producerAccount: producerAccount)
    }
}

struct RedshiftDatashareDatabaseView: View {
    @Bindable var form: RedshiftDatashareDatabaseForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    private static let labelWidth: CGFloat = 130

    var body: some View {
        RelationalFormSheet(title: "Create Database from \(form.share.name)",
                            subtitle: "The database reads what the producer shares, as it is now, and can’t change it. It’s made on its own, outside a transaction.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 600) {
            FieldRow("Database name", width: Self.labelWidth) {
                TextField("Database name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Database name")
            }
            FieldRow("Producer namespace", width: Self.labelWidth) {
                TextField("Namespace GUID", text: $form.producerNamespace).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Producer namespace")
            }
            FieldRow("Producer account", width: Self.labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("12-digit account number", text: $form.producerAccount).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Producer account")
                    Text("Leave it empty for a datashare from this AWS account.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            FieldRow("", width: Self.labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("With permissions", isOn: $form.withPermissions).toggleStyle(.checkbox)
                    Text(form.withPermissions ? "Users need USAGE on the database and permission on each object in it."
                         : "Anyone granted USAGE on the database reads everything in it.")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Grant Usage on a database

/// The Grant Usage on Database form's state: who reads a database made from a datashare.
@Observable
final class RedshiftDatashareDatabaseGrantForm {
    /// Who can be granted to here.
    static let kinds: [RedshiftGrantee.Kind] = [.user, .role, .group, .public]

    let database: String
    var kind = RedshiftGrantee.Kind.user
    var name = ""

    init(database: String) {
        self.database = database
    }

    var grantee: RedshiftGrantee {
        kind == .public ? .everyone : RedshiftGrantee(kind: kind, name: name.trimmingCharacters(in: .whitespaces))
    }

    var granteeDescription: String {
        switch kind {
        case .public: "everyone"
        case .user: "user \(grantee.name)"
        case .role: "role \(grantee.name)"
        case .group: "group \(grantee.name)"
        default: grantee.name
        }
    }

    private var object: RedshiftGrantObject { .database(database, isShared: true) }

    var change: RedshiftSharingChange {
        RedshiftSharingChange(statements: [RedshiftGrantSQL.grant(["USAGE"], on: object, to: grantee)],
                              notes: ["Lets \(granteeDescription) read database \(database), made from a datashare.",
                                      "Without permissions on the datashare’s objects, USAGE on the database reads everything in it."])
    }

    /// Where the GRANT runs: the connection's own database.
    func statementDatabase(default own: String) -> String { object.statementDatabase(default: own) }

    var problem: String? {
        guard kind != .public else { return nil }
        let typed = name.trimmingCharacters(in: .whitespaces)
        if typed.isEmpty { return "Type the name of the \(kind.title.lowercased()) to grant to." }
        return RedshiftSharingNames.problem(typed, naming: "the \(kind.title.lowercased())")
    }
}

struct RedshiftDatashareDatabaseGrantView: View {
    @Bindable var form: RedshiftDatashareDatabaseGrantForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Grant Usage on \(form.database)",
                            subtitle: "Who may read the database made from the datashare. Users, Groups and Roles shows and changes every grant.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 520) {
            FieldRow("Grant to", width: 80) {
                Picker("Grantee", selection: $form.kind) {
                    ForEach(RedshiftDatashareDatabaseGrantForm.kinds, id: \.self) { kind in Text(kind.title).tag(kind) }
                }
                .labelsHidden().fixedSize()
            }
            if form.kind != .public {
                FieldRow("Name", width: 80) {
                    TextField("Name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Grantee name")
                }
            }
        }
    }
}
