import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// MySQL's New Table…, New View… and New Event… sheets: each a form whose SQL shows under it, written from the catalog's
/// drafts (`MySQLTableDraft`, `MySQLViewDraft`, `MySQLEventDraft`; views and events are made for whoever runs them,
/// `DEFINER = CURRENT_USER`), and made with its action button. MySQL has no schemas inside a database, so the forms ask
/// for a name in the selected database only. Once an object is made the explorer reads its folder again, and a new
/// table's structure opens.
@MainActor
enum MySQLObjectSheets {
    static func newTable(in database: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = MySQLNewTableForm(database: database, types: dialect.ddlOptions.columnTypes, isAurora: connection.isAurora)
        form.server = dialect.server
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let ref = form.draft.table
            let change = dialect.structureChange(dialect.createTable(form.draft), together: false, database: database)
            let state = RelationalChangeState(title: "New Table", message: "", actionTitle: "Create Table", connection: runner, change: change)
            state.onDone = {
                RelationalStructureRefresh.objectsChanged(in: database, on: connection)
                connection.workspace?.openStructure(ref, in: connection)
            }
            return state
        }
        RelationalFormFlow.present("New Table", over: window, flow: flow, form: form) {
            MySQLNewTableView(form: form, flow: flow, dialect: dialect)
        }
    }

    static func newView(in database: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = MySQLNewViewForm(database: database)
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let change = dialect.structureChange(dialect.createView(form.draft), together: false, database: database)
            let state = RelationalChangeState(title: "New View", message: "", actionTitle: "Create View", connection: runner, change: change)
            state.onDone = { RelationalStructureRefresh.objectsChanged(in: database, on: connection) }
            return state
        }
        RelationalFormFlow.present("New View", over: window, flow: flow, form: form) {
            MySQLNewViewView(form: form, flow: flow, dialect: dialect)
        }
    }

    static func newEvent(in database: String, on connection: RelationalOpenConnection, over window: NSWindow?) {
        guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalConnectionChangeRunner(connection) else { return }
        let form = MySQLNewEventForm(database: database)
        form.server = dialect.server
        Task { await form.readClock(on: connection) }
        let flow = RelationalFormFlow()
        flow.makeChange = {
            guard form.problem == nil else { return nil }
            let change = dialect.structureChange(dialect.createEvent(form.draft), together: false, database: database)
            let state = RelationalChangeState(title: "New Event", message: "", actionTitle: "Create Event", connection: runner, change: change)
            state.onDone = { RelationalStructureRefresh.objectsChanged(in: database, on: connection) }
            return state
        }
        RelationalFormFlow.present("New Event", over: window, flow: flow, form: form) {
            MySQLNewEventView(form: form, flow: flow, dialect: dialect, isAurora: connection.isAurora)
        }
    }
}

// MARK: - New Table

/// The New Table sheet's state: the table's name, its columns (the ones marked as its key become its primary key; one
/// may number itself with AUTO_INCREMENT), its engine, collation and comment, as a `MySQLTableDraft`.
@Observable
final class MySQLNewTableForm {
    /// The server, so MariaDB's sentences name it.
    var server: MySQLServerInfo?

    struct Column: Identifiable, Hashable {
        let id = UUID()
        var name: String
        var type: String
        var isNullable: Bool
        var isPrimaryKey: Bool
        var isAutoIncrement: Bool
        var defaultValue: String
    }

    let database: String
    let types: [String]
    /// The engines offered: InnoDB alone on Aurora, which keeps every table in InnoDB.
    let engines: [String]
    var name = ""
    var columns: [Column] = [
        Column(name: "id", type: "BIGINT UNSIGNED", isNullable: false, isPrimaryKey: true, isAutoIncrement: true, defaultValue: ""),
        Column(name: "name", type: "VARCHAR(100)", isNullable: false, isPrimaryKey: false, isAutoIncrement: false, defaultValue: ""),
        Column(name: "created_at", type: "DATETIME(6)", isNullable: false, isPrimaryKey: false, isAutoIncrement: false, defaultValue: "CURRENT_TIMESTAMP(6)"),
    ]
    var engine = "InnoDB"
    /// Empty for the database's own.
    var collation = ""
    var comment = ""

    init(database: String, types: [String], isAurora: Bool) {
        self.database = database
        self.types = types
        engines = isAurora ? ["InnoDB"] : ["InnoDB", "MyISAM", "MEMORY", "ARCHIVE", "CSV"]
    }

    /// The table as the catalog's draft: a key column can't be NULL.
    var draft: MySQLTableDraft {
        let ref = RelationalObjectRef(database: database, schema: "", name: name.trimmingCharacters(in: .whitespaces))
        let drafts = columns.map { column in
            RelationalColumnDraft(name: column.name.trimmingCharacters(in: .whitespaces), type: column.type.trimmingCharacters(in: .whitespaces),
                                  isNullable: column.isNullable && !column.isPrimaryKey,
                                  defaultExpression: column.defaultValue.trimmingCharacters(in: .whitespaces).isEmpty ? nil : column.defaultValue,
                                  identity: column.isAutoIncrement ? RelationalColumnDraft.Identity() : nil)
        }
        let options = MySQLTableOptions(engine: engine, collation: collation.trimmingCharacters(in: .whitespaces).isEmpty ? nil : collation,
                                        comment: comment.trimmingCharacters(in: .whitespacesAndNewlines))
        let key = columns.filter(\.isPrimaryKey).map { $0.name.trimmingCharacters(in: .whitespaces) }
        return MySQLTableDraft(table: ref, columns: drafts, primaryKey: key, options: options)
    }

    var problem: String? { server?.isMariaDB == true ? draft.problem(server: server) : draft.problem }

    func addColumn() {
        columns.append(Column(name: "", type: "VARCHAR(100)", isNullable: true, isPrimaryKey: false, isAutoIncrement: false, defaultValue: ""))
    }
}

struct MySQLNewTableView: View {
    @Bindable var form: MySQLNewTableForm
    let flow: RelationalFormFlow
    let dialect: MySQLDialect

    var body: some View {
        RelationalFormSheet(title: "New Table", subtitle: "A table in \(form.database), made at once.", flow: flow, syntax: dialect, problem: form.problem,
                            preview: (sql: form.problem == nil ? script : "", action: "Create Table"), width: 720) {
            FieldRow("Name", width: 90) {
                TextField("Table name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Table name")
            }
            columnsGrid
            HStack(spacing: 18) {
                if form.engines.count > 1 {
                    FieldRow("Engine", width: 90) {
                        Picker("Engine", selection: $form.engine) {
                            ForEach(form.engines, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                FieldRow("Collation", width: form.engines.count > 1 ? 70 : 90) {
                    TextField("Collation", text: $form.collation, prompt: Text("The database’s own")).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Collation")
                }
            }
            FieldRow("Comment", width: 90) {
                TextField("Comment", text: $form.comment, prompt: Text("What the table holds")).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Comment")
            }
        }
    }

    private var script: String {
        dialect.structureChange(dialect.createTable(form.draft), together: false, database: form.database).script
    }

    /// The columns, a row each: name, type (typed, or chosen from MySQL's types), NOT NULL, key, AUTO_INCREMENT and
    /// default.
    private var columnsGrid: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("Column")
                    Text("Type")
                    Text("Not NULL").gridColumnAlignment(.center)
                    Text("Key").gridColumnAlignment(.center)
                    Text("Auto").gridColumnAlignment(.center)
                    Text("Default")
                    Color.clear.frame(width: 16, height: 1)
                }
                .font(.db(11, .semibold))
                .foregroundStyle(Theme.textSecondary)
                ForEach($form.columns) { $column in
                    GridRow {
                        TextField("Name", text: $column.name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 140)
                            .accessibilityLabel("Column name")
                        HStack(spacing: 2) {
                            TextField("Type", text: $column.type).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Column type")
                            Menu {
                                ForEach(form.types, id: \.self) { type in Button(type) { column.type = type.uppercased() } }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .accessibilityLabel("Choose the type")
                            .help("Choose one of MySQL’s types")
                        }
                        .frame(width: 170)
                        Toggle("Not NULL", isOn: Binding(get: { !column.isNullable || column.isPrimaryKey }, set: { column.isNullable = !$0 }))
                            .labelsHidden().toggleStyle(.checkbox).disabled(column.isPrimaryKey)
                        Toggle("Key", isOn: $column.isPrimaryKey).labelsHidden().toggleStyle(.checkbox)
                            .help("Part of the table’s primary key")
                        Toggle("AUTO_INCREMENT", isOn: $column.isAutoIncrement).labelsHidden().toggleStyle(.checkbox)
                            .help("MySQL numbers new rows itself (AUTO_INCREMENT)")
                        TextField("Default", text: $column.defaultValue, prompt: Text("None")).textFieldStyle(.roundedBorder).font(.code(12))
                            .frame(minWidth: 110).accessibilityLabel("Default")
                        Button {
                            form.columns.removeAll { $0.id == column.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .disabled(form.columns.count == 1)
                        .accessibilityLabel("Remove the column")
                        .help("Remove the column")
                    }
                }
            }
            Button {
                form.addColumn()
            } label: {
                Label("Add Column", systemImage: "plus")
            }
            .buttonStyle(.borderless)
        }
    }
}

// MARK: - New View

/// The New View sheet's state: its name, its SELECT, and MySQL's view options (algorithm, whose privileges it runs
/// with, the check option), as a `MySQLViewDraft`.
@Observable
final class MySQLNewViewForm {
    let database: String
    var name = ""
    var query = "SELECT *\nFROM "
    var algorithm = "UNDEFINED"
    var securityType = "DEFINER"
    var checkOption = "NONE"

    init(database: String) {
        self.database = database
    }

    var draft: MySQLViewDraft {
        var text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return MySQLViewDraft(view: RelationalObjectRef(database: database, schema: "", name: name.trimmingCharacters(in: .whitespaces)), algorithm: algorithm,
                              securityType: securityType, query: text, checkOption: checkOption)
    }

    var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter the view’s name." }
        if trimmed.count > 64 { return "MySQL names are at most 64 characters long." }
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard ["SELECT", "WITH", "TABLE", "VALUES", "("].contains(where: { words.hasPrefix($0) }), words.count > 12 else {
            return "Enter the SELECT that gives the view’s rows."
        }
        return nil
    }
}

struct MySQLNewViewView: View {
    @Bindable var form: MySQLNewViewForm
    let flow: RelationalFormFlow
    let dialect: MySQLDialect

    var body: some View {
        RelationalFormSheet(title: "New View", subtitle: "A view in \(form.database) shows the rows its SELECT returns, as if it were a table.", flow: flow,
                            syntax: dialect, problem: form.problem,
                            preview: (sql: form.problem == nil ? dialect.structureChange(dialect.createView(form.draft), together: false, database: form.database).script
                                : "", action: "Create View"), width: 640) {
            FieldRow("Name", width: 100) {
                TextField("View name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("View name")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Its rows").font(.db(12)).foregroundStyle(Theme.textSecondary)
                TextEditor(text: $form.query)
                    .font(.code(12))
                    .frame(height: 110)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                    .accessibilityLabel("The view’s SELECT")
            }
            FieldRow("Algorithm", width: 100) {
                Picker("Algorithm", selection: $form.algorithm) {
                    Text("MySQL’s choice").tag("UNDEFINED")
                    Text("Merge into the query").tag("MERGE")
                    Text("Temporary table").tag("TEMPTABLE")
                }
                .labelsHidden().fixedSize()
            }
            FieldRow("Runs with", width: 100) {
                Picker("Runs with", selection: $form.securityType) {
                    Text("Its definer’s privileges").tag("DEFINER")
                    Text("The privileges of whoever uses it").tag("INVOKER")
                }
                .labelsHidden().fixedSize()
            }
            FieldRow("Check option", width: 100) {
                Picker("Check option", selection: $form.checkOption) {
                    Text("None").tag("NONE")
                    Text("Rows written through it must show in it (local)").tag("LOCAL")
                    Text("… and in the views it reads (cascaded)").tag("CASCADED")
                }
                .labelsHidden().fixedSize()
            }
        }
    }
}

// MARK: - New Event

/// What time it is on a server, as its sessions read it: an event's moments are in the time zone of the session that
/// makes it, which may not be this Mac's.
struct MySQLServerClock: Equatable {
    /// The session's time zone (`time_zone`): “SYSTEM”, “+02:00”, “Europe/Paris”.
    let timeZone: String
    /// The time zone SYSTEM stands for (`system_time_zone`): “UTC”.
    let systemTimeZone: String
    /// How far the server's time, read as GMT, is ahead of this Mac's GMT.
    private let offset: TimeInterval

    /// The clock that says `now` (“2026-12-02 17:44:25”) at a moment; nil when `now` isn't a time.
    init?(now: String, timeZone: String, systemTimeZone: String, at date: Date = Date()) {
        guard let time = Self.formatter("yyyy-MM-dd HH:mm:ss").date(from: String(now.prefix(19))) else { return nil }
        self.timeZone = timeZone
        self.systemTimeZone = systemTimeZone
        offset = time.timeIntervalSince(date)
    }

    /// The clock a session reads.
    static func read(session: any RelationalSession) async throws -> MySQLServerClock? {
        let row = try await session.query("SELECT NOW(), @@SESSION.time_zone, @@GLOBAL.system_time_zone", in: "").rows.first ?? []
        guard row.count >= 3, let now = row[0] else { return nil }
        return MySQLServerClock(now: now, timeZone: row[1] ?? "", systemTimeZone: row[2] ?? "")
    }

    /// The next full hour there, as the server reads a moment.
    func nextHour(after date: Date = Date()) -> String {
        Self.formatter("yyyy-MM-dd HH:00:00").string(from: date.addingTimeInterval(offset + 3_600))
    }

    /// Which time zone moments are read in, and what time it is there.
    func sentence(at date: Date = Date()) -> String {
        let zone = timeZone.uppercased() == "SYSTEM" ? "SYSTEM (the server’s own, \(systemTimeZone))" : timeZone
        return "Read in the session’s time zone, \(zone), where it’s \(Self.formatter("yyyy-MM-dd HH:mm").string(from: date.addingTimeInterval(offset))) now."
    }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = format
        return formatter
    }
}

/// The New Event sheet's state: its name, when it runs (once at a moment, or every so often between optional moments),
/// what happens after its last run, whether it's on, its comment and its body, as a `MySQLEventDraft`. Moments are
/// written as the server reads them (“2026-12-24 03:00:00”), in the session's time zone, and start from its clock.
@Observable
final class MySQLNewEventForm {
    let database: String
    /// The server, so MariaDB's sentences name it.
    var server: MySQLServerInfo?
    var name = ""
    var isRecurring = true
    var moment = ""
    var every = "1"
    var unit = "DAY"
    var starts = ""
    var ends = ""
    var preservesOnCompletion = true
    var isEnabled = true
    var comment = ""
    var body = "DELETE FROM table_name WHERE created_at < CURRENT_TIMESTAMP - INTERVAL 30 DAY"

    /// The server's clock, once it's read.
    private(set) var clock: MySQLServerClock?
    /// Why the server's clock couldn't be read.
    private(set) var clockProblem: String?

    static let units = ["SECOND", "MINUTE", "HOUR", "DAY", "WEEK", "MONTH", "QUARTER", "YEAR"]

    init(database: String) {
        self.database = database
    }

    /// Reads the server's clock, and starts the moments left empty so far at its next full hour.
    func readClock(on connection: RelationalOpenConnection) async {
        guard let session = connection.session else { return }
        do {
            guard let clock = try await MySQLServerClock.read(session: session) else { return }
            self.clock = clock
            if moment.isEmpty { moment = clock.nextHour() }
            if starts.isEmpty { starts = clock.nextHour() }
        } catch {
            connection.noteFailure(error)
            clockProblem = OpenConnection.message(error)
        }
    }

    var draft: MySQLEventDraft {
        let schedule: MySQLEventSchedule = isRecurring
            ? .every(value: every.trimmingCharacters(in: .whitespaces), field: unit, starts: Self.optional(starts), ends: Self.optional(ends))
            : .at(moment.trimmingCharacters(in: .whitespaces))
        return MySQLEventDraft(database: database, name: name.trimmingCharacters(in: .whitespaces), schedule: schedule,
                               preservesOnCompletion: preservesOnCompletion, isEnabled: isEnabled,
                               comment: comment.trimmingCharacters(in: .whitespacesAndNewlines), body: body.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var problem: String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Enter the event’s name." }
        if trimmed.count > 64 { return "MySQL names are at most 64 characters long." }
        if isRecurring {
            guard let count = Int(every.trimmingCharacters(in: .whitespaces)), count > 0 else { return "Enter how often it runs, as a whole number above 0." }
            if let starts = Self.optional(starts), !Self.isMoment(starts) { return "Write when it starts as “2026-12-24 03:00:00”." }
            if let ends = Self.optional(ends), !Self.isMoment(ends) { return "Write when it ends as “2026-12-24 03:00:00”." }
        } else if !Self.isMoment(moment.trimmingCharacters(in: .whitespaces)) {
            return "Write when it runs as “2026-12-24 03:00:00”."
        }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Enter what it does: one statement, or a BEGIN … END block." }
        return server?.isMariaDB == true ? draft.problem(server: server) : draft.problem
    }

    private static func optional(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A date, or a date and a time, as MySQL reads a DATETIME literal.
    private static func isMoment(_ text: String) -> Bool {
        text.range(of: #"^\d{4}-\d{2}-\d{2}( \d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?)?$"#, options: .regularExpression) != nil
    }
}

struct MySQLNewEventView: View {
    @Bindable var form: MySQLNewEventForm
    let flow: RelationalFormFlow
    let dialect: MySQLDialect
    /// Whether the server is Amazon Aurora, whose event scheduler is set in the DB cluster parameter group.
    let isAurora: Bool

    var body: some View {
        RelationalFormSheet(title: "New Event", subtitle: "An event in \(form.database) runs its statement on a schedule, while the server’s event "
                                + (isAurora ? "scheduler is on (on Amazon Aurora, event_scheduler in the DB cluster parameter group)."
                                    : "scheduler is on (event_scheduler, which MySQL turns on by default)."), flow: flow, syntax: dialect,
                            problem: form.problem,
                            preview: (sql: form.problem == nil ? dialect.structureChange(dialect.createEvent(form.draft), together: false, database: form.database).script
                                : "", action: "Create Event"), width: 640) {
            FieldRow("Name", width: 100) {
                TextField("Event name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Event name")
            }
            FieldRow("Runs", width: 100) {
                SegmentedPicker("Runs", selection: $form.isRecurring, options: [
                    (value: true, label: "Again and again"),
                    (value: false, label: "Once"),
                ])
                .labelsHidden().fixedSize()
            }
            if form.isRecurring {
                FieldRow("Every", width: 100) {
                    HStack(spacing: 6) {
                        TextField("How often", text: $form.every).textFieldStyle(.roundedBorder).frame(width: 60).accessibilityLabel("How often")
                        Picker("Unit", selection: $form.unit) {
                            ForEach(MySQLNewEventForm.units, id: \.self) { unit in Text(unit.lowercased() + "s").tag(unit) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
                FieldRow("Starts", width: 100) {
                    TextField("Starts", text: $form.starts, prompt: Text("Now")).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                        .accessibilityLabel("Starts")
                }
                FieldRow("Ends", width: 100) {
                    TextField("Ends", text: $form.ends, prompt: Text("Never")).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                        .accessibilityLabel("Ends")
                }
            } else {
                FieldRow("At", width: 100) {
                    TextField("At", text: $form.moment).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200).accessibilityLabel("When it runs")
                }
            }
            FieldRow("", width: 100) {
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    Text(form.clock?.sentence(at: context.date) ?? form.clockProblem.map { "Read in the session’s time zone. The server’s clock couldn’t be read: \($0)" }
                        ?? "Read in the session’s time zone.")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            FieldRow("", width: 100) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Keep the event after its last run", isOn: $form.preservesOnCompletion).toggleStyle(.checkbox)
                    Toggle("Turned on", isOn: $form.isEnabled).toggleStyle(.checkbox)
                }
            }
            FieldRow("Comment", width: 100) {
                TextField("Comment", text: $form.comment, prompt: Text("What the event is for")).textFieldStyle(.roundedBorder).accessibilityLabel("Comment")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("What it does").font(.db(12)).foregroundStyle(Theme.textSecondary)
                TextEditor(text: $form.body)
                    .font(.code(12))
                    .frame(height: 80)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                    .accessibilityLabel("The event’s statement")
            }
        }
    }
}
