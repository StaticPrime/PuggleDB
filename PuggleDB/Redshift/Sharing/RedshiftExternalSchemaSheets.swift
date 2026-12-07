import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What can be done to external schemas and tables, each showing its SQL first with what every statement reads, makes,
/// moves or drops (`RedshiftSharingReview`), and each run on its own, outside a transaction: Redshift requires that of
/// external tables' DDL, and external schemas' runs the same way. New External Schema…, New External Table…, Add
/// Partitions… and the Set Location… forms go through a form; dropping goes straight to its review. `onDone` gets what
/// Redshift warned about.
///
/// Everything runs in the database the external schema is in.
@MainActor
enum RedshiftExternalForms {
    /// The session's dialect, which knows whether names keep their case.
    static func dialect(_ connection: RelationalOpenConnection) -> RedshiftDialect {
        connection.dialect as? RedshiftDialect ?? RedshiftDialect()
    }

    // MARK: External schemas

    /// New External Schema…: its name, where its tables come from and the IAM role Redshift reaches them with; `onDone`
    /// gets the warnings and the schema's name as Redshift keeps it.
    static func newSchema(in database: String, on connection: RelationalOpenConnection, over window: NSWindow?,
                          onDone: @escaping ([String], String) -> Void) {
        guard !connection.isReadOnly, let syntax = connection.dialect else { return }
        let form = RedshiftExternalSchemaForm(database: database, dialect: dialect(connection))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let draft = form.draft
            let name = draft.storedName(dialect: form.dialect)
            return RedshiftSharingReview.make(title: "New External Schema", message: "Make external schema \(name) in database \(database), reading \(draft.source.title).",
                                              action: "Create Schema", change: draft.createChange(dialect: form.dialect), database: database,
                                              on: connection) { warnings in
                onDone(warnings, name)
            }
        }
        RelationalFormFlow.present("New External Schema", over: window, flow: flow, form: form) {
            RedshiftExternalSchemaView(form: form, flow: flow, syntax: syntax)
        }
    }

    /// Drop External Schema…: DROP SCHEMA, with Drop External Database (AWS Glue Data Catalog schemas only) and Cascade as
    /// options. One schema's name is typed to drop it.
    static func dropSchemas(_ schemas: [RedshiftExternalSchemaInfo], in database: String, on connection: RelationalOpenConnection, over window: NSWindow?,
                            onDone: @escaping ([String]) -> Void) {
        guard !schemas.isEmpty else { return }
        let dialect = dialect(connection)
        var options = [RelationalChangeOption(id: "cascade", title: "Drop what’s made on their tables too (CASCADE)",
                                              help: "Views and materialized views on the schema’s tables. Without it, Redshift refuses to drop a schema with them.",
                                              isOn: false)]
        if RedshiftExternalSchemas.dropProblem(schemas, dropsExternalDatabase: true) == nil {
            options.insert(RelationalChangeOption(id: "database", title: "Drop the database in the data catalog too (DROP EXTERNAL DATABASE)",
                                                  help: "Drops the AWS Glue Data Catalog database and every table in it, for every schema that uses it. The files in Amazon S3 stay.",
                                                  isOn: false), at: 0)
        }
        let build: ([String: Bool]) -> RedshiftSharingChange = { chosen in
            var change = RedshiftExternalSchemas.dropChange(schemas, dropsExternalDatabase: chosen["database"] ?? false, cascade: chosen["cascade"] ?? false,
                                                            dialect: dialect)
            change.isDestructive = true
            return change
        }
        let names = schemas.map(\.name)
        RedshiftSharingReview.present(title: names.count == 1 ? "Drop External Schema" : "Drop External Schemas",
                                      message: names.count == 1 ? "Drop external schema \(names[0]) from database \(database). Type its name to drop it."
                                          : "Drop external schemas \(names.joined(separator: ", ")) from database \(database).",
                                      action: names.count == 1 ? "Drop Schema" : "Drop Schemas", change: build([:]), database: database,
                                      confirmName: names.count == 1 ? names[0] : nil, options: options, build: build, on: connection, over: window,
                                      onDone: onDone)
    }
}

// MARK: - New External Schema

/// How a form gives an IAM role: the cluster's default role, ARNs typed (a chain when there are several), the session's
/// own identity, none, or (for a data catalog's role) the same role as Redshift's.
enum RedshiftExternalRoleMode: String, CaseIterable, Identifiable {
    case clusterDefault, arns, session, none, sameAsIAMRole

    var id: String { rawValue }

    var title: String {
        switch self {
        case .clusterDefault: "Default IAM role"
        case .arns: "IAM role ARNs"
        case .session: "Session’s identity"
        case .none: "None"
        case .sameAsIAMRole: "Same as the IAM role"
        }
    }
}

/// The New External Schema form's state.
@Observable
final class RedshiftExternalSchemaForm {
    /// The Redshift database the schema is made in.
    let database: String
    let dialect: RedshiftDialect
    var name = ""
    var ifNotExists = false
    var source = RedshiftExternalSchemaSource.dataCatalog {
        didSet { if source != oldValue { sourceChanged() } }
    }
    var sourceDatabase = ""
    var sourceSchema = ""
    var region = ""
    var uri = ""
    var port = ""
    var roleMode = RedshiftExternalRoleMode.clusterDefault
    var roleARNs = ""
    var catalogRoleMode = RedshiftExternalRoleMode.sameAsIAMRole
    var catalogRoleARNs = ""
    var secretARN = ""
    var authentication = RedshiftExternalSchemaAuthentication.none
    var certificateARN = ""
    var clusterARN = ""
    var createsExternalDatabase = true
    var catalogID = ""

    init(database: String, dialect: RedshiftDialect) {
        self.database = database
        self.dialect = dialect
    }

    /// A new source starts with its own role choice: streams with none signed in, the rest with the default role.
    private func sourceChanged() {
        if !roleModes.contains(roleMode) { roleMode = source.isStream ? .none : .clusterDefault }
        if !source.fields.contains(.authentication) { authentication = .none }
        if source == .kafka, authentication == .iam { authentication = .none }
    }

    func has(_ field: RedshiftExternalSchemaField) -> Bool { source.fields.contains(field) }

    /// The IAM role choices the source takes.
    var roleModes: [RedshiftExternalRoleMode] {
        switch source {
        case .dataCatalog: [.clusterDefault, .arns, .session]
        case .msk, .kafka: [.none, .clusterDefault, .arns]
        default: [.clusterDefault, .arns]
        }
    }

    private static func role(_ mode: RedshiftExternalRoleMode, arns: String) -> RedshiftExternalSchemaRole? {
        switch mode {
        case .clusterDefault: .clusterDefault
        case .arns: RedshiftExternalSchemaRole.roles(arns)
        case .session: .session
        case .none, .sameAsIAMRole: nil
        }
    }

    /// What the port field says: nil when it's empty or isn't a number.
    private var portNumber: Int? { Int(port.trimmingCharacters(in: .whitespaces)) }

    /// The schema as the form describes it.
    var draft: RedshiftExternalSchemaDraft {
        var draft = RedshiftExternalSchemaDraft(name: name, source: source)
        draft.ifNotExists = ifNotExists
        if has(.database) { draft.database = sourceDatabase }
        if has(.schema) { draft.schema = sourceSchema }
        if has(.region) { draft.region = region }
        if has(.uri) { draft.uri = uri }
        if has(.port) { draft.port = portNumber }
        draft.iamRole = has(.iamRole) ? Self.role(roleMode, arns: roleARNs) : nil
        if has(.catalogRole) { draft.catalogRole = Self.role(catalogRoleMode, arns: catalogRoleARNs) }
        if has(.secretARN), source != .msk && source != .kafka || authentication == .mtls && certificateARN.trimmingCharacters(in: .whitespaces).isEmpty {
            draft.secretARN = secretARN
        }
        if has(.authentication) { draft.authentication = authentication }
        if has(.certificateARN), authentication == .mtls { draft.certificateARN = certificateARN }
        if has(.clusterARN) { draft.clusterARN = clusterARN }
        if has(.createExternalDatabase) { draft.createsExternalDatabase = createsExternalDatabase }
        if has(.catalogID) { draft.catalogID = catalogID }
        return draft
    }

    var problem: String? {
        if has(.port), !port.trimmingCharacters(in: .whitespaces).isEmpty, portNumber == nil { return "The port is a number from 1 to 65535." }
        return draft.problem()
    }
}

struct RedshiftExternalSchemaView: View {
    @Bindable var form: RedshiftExternalSchemaForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    private static let labelWidth: CGFloat = 120

    private var hint: String {
        switch form.source {
        case .dataCatalog: "Its tables are those of a database in the AWS Glue Data Catalog; Redshift Spectrum reads their files in Amazon S3."
        case .hiveMetastore: "Its tables are those of a database in a Hive metastore; Redshift Spectrum reads their files in Amazon S3."
        case .postgres, .mysql: "Queries on it read the database as they run. The secret in AWS Secrets Manager holds its user name and password."
        case .kinesis: "Its streams can be loaded into Redshift with a materialized view on each."
        case .msk, .kafka: "Its topics can be loaded into Redshift with a materialized view on each."
        case .redshift: "It refers to a schema of another database on this cluster or namespace, or one made from a datashare."
        }
    }

    var body: some View {
        RelationalFormSheet(title: "New External Schema", subtitle: "In database \(form.database). \(hint)", flow: flow, syntax: syntax,
                            problem: form.problem, width: 640) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    FieldRow("Name", width: Self.labelWidth) {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("Schema name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Schema name")
                            Toggle("Skip it if a schema of that name is there (IF NOT EXISTS)", isOn: $form.ifNotExists).toggleStyle(.checkbox)
                        }
                    }
                    FieldRow("Reads", width: Self.labelWidth) {
                        Picker("Source", selection: $form.source) {
                            ForEach(RedshiftExternalSchemaSource.allCases) { source in Text(source.title).tag(source) }
                        }
                        .labelsHidden().fixedSize()
                    }
                    Divider()
                    sourceFields
                    if form.has(.iamRole) {
                        Divider()
                        roleFields
                    }
                }
                .padding(.trailing, 12)
            }
            .frame(height: 430)
        }
    }

    @ViewBuilder
    private var sourceFields: some View {
        if form.has(.database) {
            FieldRow(databaseLabel, width: Self.labelWidth) {
                TextField(databaseLabel, text: $form.sourceDatabase).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel(databaseLabel)
            }
        }
        if form.has(.createExternalDatabase) {
            FieldRow("", width: Self.labelWidth) {
                Toggle("Make the database in the data catalog if it isn’t there", isOn: $form.createsExternalDatabase).toggleStyle(.checkbox)
            }
        }
        if form.has(.schema) {
            FieldRow("Schema", width: Self.labelWidth) {
                TextField("Schema", text: $form.sourceSchema, prompt: Text("public")).textFieldStyle(.roundedBorder).font(.code(12))
                    .accessibilityLabel("Schema in the source")
            }
        }
        if form.has(.region) {
            FieldRow("Region", width: Self.labelWidth) {
                TextField("Region", text: $form.region, prompt: Text("This cluster’s Region")).textFieldStyle(.roundedBorder).font(.code(12))
                    .accessibilityLabel("AWS Region")
            }
        }
        if form.has(.uri) {
            FieldRow(form.source.isStream ? "Brokers" : "Host", width: Self.labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField(form.source.isStream ? "host:port, host:port" : "Host name", text: $form.uri).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel(form.source.isStream ? "Bootstrap brokers" : "Host name")
                    if form.source == .msk {
                        Text("Or leave it empty and give the cluster’s ARN.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        }
        if form.has(.port) {
            FieldRow("Port", width: Self.labelWidth) {
                TextField("Port", text: $form.port, prompt: Text(form.source.defaultPort.map(String.init) ?? "")).textFieldStyle(.roundedBorder)
                    .font(.code(12)).frame(width: 90).accessibilityLabel("Port")
            }
        }
        if form.has(.clusterARN) {
            FieldRow("Cluster ARN", width: Self.labelWidth) {
                TextField("arn:aws:kafka:…", text: $form.clusterARN).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Cluster ARN")
            }
        }
        if form.has(.authentication) {
            FieldRow("Sign-in", width: Self.labelWidth) {
                Picker("Authentication", selection: $form.authentication) {
                    ForEach(RedshiftExternalSchemaAuthentication.allCases.filter { form.source == .msk || $0 != .iam }) { kind in Text(kind.title).tag(kind) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if form.authentication == .mtls {
                FieldRow("Certificate", width: Self.labelWidth) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("arn:aws:acm:…", text: $form.certificateARN).textFieldStyle(.roundedBorder).font(.code(12))
                            .accessibilityLabel("Certificate ARN in AWS Certificate Manager")
                        TextField("arn:aws:secretsmanager:…", text: $form.secretARN).textFieldStyle(.roundedBorder).font(.code(12))
                            .accessibilityLabel("Certificate secret ARN in AWS Secrets Manager")
                        Text("Its ARN in AWS Certificate Manager, or the AWS Secrets Manager secret that holds it: one of the two.")
                            .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else if form.has(.secretARN) {
            FieldRow("Secret ARN", width: Self.labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("arn:aws:secretsmanager:…", text: $form.secretARN).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Secret ARN")
                    Text("The AWS Secrets Manager secret with the database’s user name and password. The IAM role must be able to read it.")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var databaseLabel: String {
        switch form.source {
        case .dataCatalog: "Catalog database"
        case .hiveMetastore: "Metastore database"
        default: "Database"
        }
    }

    @ViewBuilder
    private var roleFields: some View {
        FieldRow("IAM role", width: Self.labelWidth) {
            VStack(alignment: .leading, spacing: 4) {
                Picker("IAM role", selection: $form.roleMode) {
                    ForEach(form.roleModes) { mode in Text(mode.title).tag(mode) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                if form.roleMode == .arns {
                    TextField("arn:aws:iam::123456789012:role/name", text: $form.roleARNs, axis: .vertical).textFieldStyle(.roundedBorder).font(.code(12))
                        .lineLimit(1...4).accessibilityLabel("IAM role ARNs")
                    Text("Several ARNs, separated by commas, are chained: each role takes on the next, up to \(RedshiftExternalSchemaRole.maxChainedRoles).")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                } else if form.roleMode == .clusterDefault {
                    Text("The role set as the cluster’s or namespace’s default.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                } else if form.roleMode == .session {
                    Text("The identity the session signed in with through IAM Identity Center or federation.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
        }
        if form.has(.catalogRole) {
            FieldRow("Catalog role", width: Self.labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Catalog role", selection: $form.catalogRoleMode) {
                        ForEach([RedshiftExternalRoleMode.sameAsIAMRole, .arns, .session]) { mode in Text(mode.title).tag(mode) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    if form.catalogRoleMode == .arns {
                        TextField("arn:aws:iam::123456789012:role/name", text: $form.catalogRoleARNs).textFieldStyle(.roundedBorder).font(.code(12))
                            .accessibilityLabel("Catalog role ARNs")
                    }
                }
            }
            if form.has(.catalogID) {
                FieldRow("Catalog account", width: Self.labelWidth) {
                    TextField("Catalog account", text: $form.catalogID, prompt: Text("This account")).textFieldStyle(.roundedBorder).font(.code(12))
                        .frame(width: 160).accessibilityLabel("Catalog account")
                }
            }
        }
    }
}
