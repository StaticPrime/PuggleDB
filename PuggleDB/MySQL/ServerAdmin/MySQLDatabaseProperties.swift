import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Database Properties tab of one database: its default character set and collation (what new tables and
/// columns get), whether it's read-only (MySQL 8.0.22 and later) and encrypted by default, and how many tables, views
/// and routines it has and how big it is. Changing the character set, collation or read-only flag shows ALTER DATABASE
/// first.
@Observable
final class MySQLDatabasePropertiesModel: MySQLServerTool, RelationalDatabaseTabModel {
    /// What the server says about the database.
    struct Facts: Equatable {
        var characterSet = ""
        var collation = ""
        var encryption: String?
        var isReadOnly = false
        var tables = 0
        var views = 0
        var routines = 0
        var bytes: Int64 = 0
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var facts: Facts?
    /// Each character set's name, its default collation and description.
    private(set) var characterSets: [(name: String, collation: String, description: String)] = []
    /// Each collation's name and character set.
    private(set) var collations: [(name: String, characterSet: String)] = []
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?
    var characterSet = ""
    var collation = ""
    var readOnly = false

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabTitle: String { MySQLToolKind.databaseProperties.title }
    var tabSymbol: String { MySQLToolKind.databaseProperties.symbol }
    var tabIdentity: String? { MySQLToolKind.databaseProperties.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLDatabasePropertiesView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    /// Whether the server has READ ONLY for databases (MySQL 8.0.22 and later; MariaDB has none).
    var offersReadOnly: Bool { server?.isMariaDB != true && server?.isAtLeast(8, 0, 22) ?? false }

    var isLoading: Bool { reading.isReading }
    var problem: String? { reading.problem }

    /// Reads the database's facts, and the first time the server's character sets and collations; whether it did. What was
    /// chosen but not applied stays chosen.
    @discardableResult
    func load() async -> Bool {
        let options = offersReadOnly
            ? "(SELECT e.OPTIONS FROM information_schema.SCHEMATA_EXTENSIONS e WHERE e.SCHEMA_NAME = s.SCHEMA_NAME)" : "NULL"
        // MariaDB has no default encryption for a database, and its system-versioned tables are a type of their own.
        let isMariaDB = server?.isMariaDB == true
        let encryption = isMariaDB ? "NULL" : "s.DEFAULT_ENCRYPTION"
        let isTable = isMariaDB ? "IN ('BASE TABLE', 'SYSTEM VERSIONED')" : "= 'BASE TABLE'"
        let sql = """
            SELECT s.DEFAULT_CHARACTER_SET_NAME, s.DEFAULT_COLLATION_NAME, \(encryption), \(options),
            (SELECT COUNT(*) FROM information_schema.TABLES t WHERE t.TABLE_SCHEMA = s.SCHEMA_NAME AND t.TABLE_TYPE \(isTable)),
            (SELECT COUNT(*) FROM information_schema.TABLES t WHERE t.TABLE_SCHEMA = s.SCHEMA_NAME AND t.TABLE_TYPE = 'VIEW'),
            (SELECT COUNT(*) FROM information_schema.ROUTINES r WHERE r.ROUTINE_SCHEMA = s.SCHEMA_NAME),
            (SELECT COALESCE(SUM(t.DATA_LENGTH + t.INDEX_LENGTH), 0) FROM information_schema.TABLES t WHERE t.TABLE_SCHEMA = s.SCHEMA_NAME)
            FROM information_schema.SCHEMATA s WHERE s.SCHEMA_NAME = ?
            """
        guard let read = await reading.read(on: connection, { session in
            let rows = try await session.execute(sql, parameters: [RelationalParameter(value: database)], in: "").last(where: \.hasResultSet)?.rows ?? []
            guard let row = rows.first else { throw DatabaseError.configuration(message: "The server has no database called \(database) now.") }
            func text(_ index: Int) -> String { index < row.count ? row[index] ?? "" : "" }
            let read = Facts(characterSet: text(0), collation: text(1), encryption: row.count > 2 ? row[2] : nil,
                             isReadOnly: text(3).uppercased().contains("READ ONLY=1"), tables: Int(text(4)) ?? 0, views: Int(text(5)) ?? 0,
                             routines: Int(text(6)) ?? 0, bytes: Int64(text(7)) ?? 0)
            if characterSets.isEmpty {
                let sets = try await session.execute("SELECT CHARACTER_SET_NAME, DEFAULT_COLLATE_NAME, DESCRIPTION FROM information_schema.CHARACTER_SETS ORDER BY 1",
                                                     in: "").last(where: \.hasResultSet)?.rows ?? []
                let all = try await session.execute("SELECT COLLATION_NAME, CHARACTER_SET_NAME FROM information_schema.COLLATIONS ORDER BY 1",
                                                    in: "").last(where: \.hasResultSet)?.rows ?? []
                characterSets = sets.map { (name: $0[0] ?? "", collation: $0.count > 1 ? $0[1] ?? "" : "", description: $0.count > 2 ? $0[2] ?? "" : "") }
                collations = all.map { (name: $0[0] ?? "", characterSet: $0.count > 1 ? $0[1] ?? "" : "") }
            }
            return read
        }) else { return false }
        let before = facts
        facts = read
        if before.map({ $0.characterSet == characterSet && $0.collation == collation }) ?? true {
            characterSet = read.characterSet
            collation = read.collation
        }
        if before.map({ $0.isReadOnly == readOnly }) ?? true { readOnly = read.isReadOnly }
        return true
    }

    /// The collations of the chosen character set.
    var collationChoices: [String] { collations.filter { $0.characterSet == characterSet }.map(\.name) }

    /// A new character set brings its default collation.
    func chooseCharacterSet(_ name: String) {
        characterSet = name
        if !collationChoices.contains(collation) { collation = characterSets.first { $0.name == name }?.collation ?? collationChoices.first ?? "" }
    }

    /// ALTER DATABASE for what changed; empty when nothing did.
    var change: MySQLServerAdminChange {
        guard let facts else { return MySQLServerAdminChange() }
        var clauses: [String] = []
        if characterSet != facts.characterSet { clauses.append("CHARACTER SET \(characterSet)") }
        if collation != facts.collation || (characterSet != facts.characterSet && !collation.isEmpty) { clauses.append("COLLATE \(collation)") }
        if offersReadOnly, readOnly != facts.isReadOnly { clauses.append("READ ONLY = \(readOnly ? 1 : 0)") }
        guard !clauses.isEmpty else { return MySQLServerAdminChange() }
        let name = (connection.dialect ?? MySQLDialect(server: server)).quoteIdentifier(database)
        var notes: [String] = []
        if characterSet != facts.characterSet || collation != facts.collation {
            notes.append("Only new tables and columns get the new default; existing ones keep their character set and collation.")
        }
        if offersReadOnly, readOnly, !facts.isReadOnly {
            notes.append("While it’s read-only, nobody can change the database’s tables or objects, whatever their privileges, until it’s turned off.")
        }
        return MySQLServerAdminChange(statements: ["ALTER DATABASE \(name) " + clauses.joined(separator: " ")], notes: notes,
                                      privilegeAdvice: "Changing a database needs ALTER on it, which this account doesn’t have.")
    }

    var editRefusalText: String? { editRefusal(.databases) }

    /// Apply…: shows ALTER DATABASE, then runs it and reads the database again.
    func apply() {
        let change = change
        guard !change.isEmpty, editRefusalText == nil else { return }
        let review = MySQLServerChangeReview(title: "Change \(database)?", message: "", actionTitle: "Apply", risk: .edit, connection: connection,
                                             area: .databases, change: change)
        review.onDone = { [weak self] _ in
            guard let self else { return }
            Task {
                guard await self.load(), let facts = self.facts else {
                    self.notice = ("The server took the change to \(self.database).", false)
                    return
                }
                self.notice = ("\(self.database) now uses \(facts.characterSet) with \(facts.collation)\(facts.isReadOnly ? ", read-only" : "").", false)
            }
            windowController?.explorer.noteCatalogChange(on: connection, database: database)
        }
        review.present(over: hostWindow)
    }
}

// MARK: The view

/// The Database Properties tab: the facts, and the defaults to change.
struct MySQLDatabasePropertiesView: View {
    @Bindable var model: MySQLDatabasePropertiesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), database: model.database, tool: "Database Properties") {
                BarButton(symbol: "arrow.clockwise", help: "Read the database’s properties again") { model.refresh() }
            }
            Divider()
            if let refusal = model.editRefusalText {
                MySQLServerReadOnlyBar(text: refusal)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let facts = model.facts {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let problem = model.problem { MySQLServerProblemBox(text: problem) }
                        MySQLServerSection(title: "Contents") {
                            MySQLServerFactRow(label: "Tables", value: facts.tables.formatted())
                            MySQLServerFactRow(label: "Views", value: facts.views.formatted())
                            MySQLServerFactRow(label: "Routines", value: facts.routines.formatted())
                            MySQLServerFactRow(label: "Size with indexes", value: MySQLServerText.bytes(facts.bytes))
                            if let encryption = facts.encryption {
                                MySQLServerFactRow(label: "Encrypted by default", value: encryption.uppercased() == "YES" ? "Yes" : "No")
                            }
                        }
                        MySQLServerSection(title: "Defaults", subtitle: "for new tables and columns") {
                            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                                GridRow {
                                    Text("Character set").font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 180, alignment: .trailing)
                                    Picker("Character set", selection: Binding(get: { model.characterSet }, set: { model.chooseCharacterSet($0) })) {
                                        ForEach(model.characterSets, id: \.name) { set in Text("\(set.name) (\(set.description))").tag(set.name) }
                                    }
                                    .labelsHidden()
                                    .fixedSize()
                                }
                                GridRow {
                                    Text("Collation").font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 180, alignment: .trailing)
                                    Picker("Collation", selection: $model.collation) {
                                        ForEach(model.collationChoices, id: \.self) { name in Text(name).tag(name) }
                                    }
                                    .labelsHidden()
                                    .fixedSize()
                                }
                                if model.offersReadOnly {
                                    GridRow {
                                        Text("Read-only").font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 180, alignment: .trailing)
                                        Toggle("Nobody can change its tables or objects", isOn: $model.readOnly).toggleStyle(.checkbox)
                                    }
                                }
                            }
                            .disabled(model.editRefusalText != nil)
                            HStack {
                                Spacer()
                                Button("Revert") {
                                    model.characterSet = facts.characterSet
                                    model.collation = facts.collation
                                    model.readOnly = facts.isReadOnly
                                }
                                .disabled(model.change.isEmpty)
                                Button("Apply…") { model.apply() }
                                    .disabled(model.change.isEmpty || model.editRefusalText != nil)
                            }
                        }
                    }
                    .padding(12)
                }
                .background(Theme.canvas)
            } else {
                MySQLServerLoadOverlay(isLoading: model.reading.isPending, isEmpty: true, problem: model.problem, emptySymbol: "cylinder", emptyTitle: "", emptyMessage: "")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.canvas)
            }
        }
        .background(Theme.surface)
        .task { if model.facts == nil { await model.load() } }
    }
}
