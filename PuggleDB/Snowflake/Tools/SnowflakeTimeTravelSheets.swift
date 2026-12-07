import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What Time Travel does in a Snowflake window, each shown as SQL for review first: UNDROP (renaming what has the name
/// now first, when something has), CREATE … CLONE now or as the object was, and DATA_RETENTION_TIME_IN_DAYS; and Query
/// As Of…, which reads a table as it was in a new console (a read: it runs at once, on the session's warehouse).
enum SnowflakeTimeTravelActions {
    /// Restore…: UNDROP of a dropped table, schema or database. When the name is taken now, the review offers renaming
    /// the one there first (to `NAME_BEFORE_UNDROP`), on to begin with.
    static func undrop(_ object: SnowflakeDroppedObject, listing: SnowflakeTimeTravelListing, connection: RelationalOpenConnection, over window: NSWindow?,
                       onDone: @escaping () -> Void) {
        let target = object.target
        let kind = target.kind.title.lowercased()
        let taken = listing.isTaken(target)
        let free = listing.freeName(for: target)
        let options = taken
            ? [RelationalChangeOption(id: "rename", title: "Rename the \(kind) named \(target.name) now to \(free) first",
                                      help: "UNDROP can’t take a name in use: the \(kind) there now keeps its rows under the new name", isOn: true)]
            : []
        let dropped = object.droppedOn.map { " (dropped \(SnowflakeOpsText.time($0)))" } ?? ""
        SnowflakeOpsReview.present(title: "Restore Dropped \(target.kind.title)", message: "Bring back \(target.displayName)\(dropped) with UNDROP.",
                                   action: "Restore \(target.kind.title)", statements: SnowflakeTimeTravel.undrop(target),
                                   options: options,
                                   notesFor: { chosen in SnowflakeTimeTravel.undropNotes(object, listing: listing, renamesCurrent: chosen["rename"] == true) },
                                   build: { chosen in SnowflakeTimeTravel.undrop(target, renamingCurrentTo: chosen["rename"] == true ? free : nil) },
                                   on: connection, over: window) { _ in onDone() }
    }

    /// Clone…: the form for a clone of a table, schema or database, now or as it was.
    static func clone(_ source: SnowflakeTimeTravelTarget, connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping () -> Void) {
        guard !connection.isReadOnly, let runner = SnowflakeOpsChangeRunner(connection) else { return }
        let form = SnowflakeTimeTravelCloneForm(source)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil, let statement = form.statement else { return nil }
            let what = source.kind.title
            return SnowflakeOpsReview.make(title: "Clone \(what)", message: "Make \(source.renamed(form.trimmedName).displayName), a clone of "
                                               + "\(source.displayName) \(form.point.point?.description() ?? "as it is now").",
                                           action: "Clone \(what)", statements: [statement],
                                           notes: SnowflakeTimeTravel.cloneNotes(source, at: form.point.point), on: connection) { _ in onDone() }
        }
        RelationalFormFlow.present("Clone \(source.kind.title)", over: window, flow: flow, form: form) {
            SnowflakeTimeTravelCloneView(form: form, flow: flow, syntax: runner.changeSyntax)
        }
    }

    /// Query As Of…: the table's rows as they were, read in a new console with `SELECT … AT(…)`.
    static func queryAsOf(_ table: RelationalObjectRef, over window: NSWindow?, syntax: any RelationalSyntax, run: @escaping (String) -> Void) {
        let form = SnowflakeTimeTravelAsOfForm(table)
        RelationalSheet.present("Query As Of", over: window) { closer in
            SnowflakeTimeTravelAsOfView(form: form, syntax: syntax, cancel: { closer.close() }) { sql in
                closer.close()
                run(sql)
            }
        }
    }

    /// Data Retention…: how long the object keeps changed and dropped data (SHOW PARAMETERS, no warehouse needed), and
    /// a form that changes it through a review.
    static func retention(_ target: SnowflakeTimeTravelTarget, connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping () -> Void) async {
        guard let runner = SnowflakeOpsChangeRunner(connection), let session = connection.snowflakeSession else { return }
        var current: SnowflakeRetention?
        var readProblem: String?
        do {
            current = try await SnowflakeTimeTravel.retention(of: target, on: session)
        } catch {
            if connection.noteFailure(error) { return }
            readProblem = OpenConnection.message(error)
        }
        let form = SnowflakeTimeTravelRetentionForm(target, current: current, readProblem: readProblem, isReadOnly: connection.isReadOnly)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil, case .success(let days) = form.chosenDays else { return nil }
            let message = days.map { "\(target.displayName) keeps changed and dropped data for \($0 == 1 ? "1 day" : "\($0) days")." }
                ?? "\(target.displayName) takes its retention from where it is again (UNSET)."
            return SnowflakeOpsReview.make(title: "Data Retention", message: message, action: "Change Retention",
                                           statements: [SnowflakeTimeTravel.setRetention(target, days: days)],
                                           notes: SnowflakeTimeTravel.retentionNotes(target, from: current, to: days), on: connection) { _ in onDone() }
        }
        RelationalFormFlow.present("Data Retention", over: window, flow: flow, form: form) {
            SnowflakeTimeTravelRetentionView(form: form, flow: flow, syntax: runner.changeSyntax)
        }
    }
}

// MARK: - A point in the past

/// When a clone or a read looks back to: now (a clone only), or at or just before a time, a number of seconds ago, or a
/// statement (its query ID).
@Observable
final class SnowflakeTimeTravelPointForm {
    enum When: String, CaseIterable {
        case now, at, before

        var title: String {
            switch self {
            case .now: "As it is now"
            case .at: "As it was at"
            case .before: "As it was just before"
            }
        }
    }

    enum Reference: String, CaseIterable {
        case time, offset, statement

        var title: String {
            switch self {
            case .time: "a time"
            case .offset: "seconds ago"
            case .statement: "a statement"
            }
        }
    }

    let allowsNow: Bool
    var when: When
    var reference: Reference = .time
    var time = Date().addingTimeInterval(-3600)
    var secondsAgo = "3600"
    var statement = ""

    init(allowsNow: Bool) {
        self.allowsNow = allowsNow
        when = allowsNow ? .now : .at
    }

    var whens: [When] { allowsNow ? When.allCases : [.at, .before] }

    /// The point the form says; nil for now (or while it has a problem).
    var point: SnowflakeTimeTravelPoint? {
        let anchor: SnowflakeTimeTravelPoint.Anchor
        switch when {
        case .now: return nil
        case .at: anchor = .at
        case .before: anchor = .before
        }
        switch reference {
        case .time: return SnowflakeTimeTravelPoint(anchor, .timestamp(time))
        case .offset:
            guard let seconds = Int(secondsAgo.trimmingCharacters(in: .whitespaces)) else { return nil }
            return SnowflakeTimeTravelPoint(anchor, .secondsAgo(seconds))
        case .statement: return SnowflakeTimeTravelPoint(anchor, .statement(statement))
        }
    }

    var problem: String? {
        guard when != .now else { return nil }
        if reference == .offset, Int(secondsAgo.trimmingCharacters(in: .whitespaces)) == nil { return "Type how many seconds ago, as a whole number." }
        return point?.problem()
    }
}

/// The When rows of a form: now, at or before; a time, seconds ago or a statement.
struct SnowflakeTimeTravelPointFields: View {
    @Bindable var point: SnowflakeTimeTravelPointForm
    let labelWidth: CGFloat

    var body: some View {
        FieldRow("When", width: labelWidth) {
            HStack(spacing: 6) {
                Picker("When", selection: $point.when) {
                    ForEach(point.whens, id: \.self) { when in Text(when.title).tag(when) }
                }
                .labelsHidden().fixedSize()
                if point.when != .now {
                    Picker("Looking back to", selection: $point.reference) {
                        ForEach(SnowflakeTimeTravelPointForm.Reference.allCases, id: \.self) { reference in Text(reference.title).tag(reference) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
        if point.when != .now {
            FieldRow("", width: labelWidth) {
                switch point.reference {
                case .time:
                    DatePicker("Time", selection: $point.time, in: ...Date(), displayedComponents: [.date, .hourAndMinute]).labelsHidden()
                        .accessibilityLabel("Time")
                case .offset:
                    HStack(spacing: 6) {
                        TextField("Seconds", text: $point.secondsAgo).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("Seconds ago")
                        Text("seconds ago").foregroundStyle(Theme.textSecondary)
                    }
                case .statement:
                    TextField("Query ID", text: $point.statement, prompt: Text("Query ID (Query History shows it)")).textFieldStyle(.roundedBorder)
                        .font(.code(12)).accessibilityLabel("Query ID")
                }
            }
            FieldRow("", width: labelWidth) {
                Text("It must be within the retention time (DATA_RETENTION_TIME_IN_DAYS). Times are in this Mac’s time zone, "
                    + "\(TimeZone.current.identifier).")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Clone

@Observable
final class SnowflakeTimeTravelCloneForm {
    let source: SnowflakeTimeTravelTarget
    var name: String
    let point = SnowflakeTimeTravelPointForm(allowsNow: true)
    var copyGrants = false
    var ignoresTablesWithoutRetention = false

    init(_ source: SnowflakeTimeTravelTarget) {
        self.source = source
        name = source.name + "_CLONE"
    }

    var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    var problem: String? {
        if trimmedName.isEmpty { return "Type a name for the clone." }
        if trimmedName == source.name { return "The clone needs a name of its own." }
        return point.problem
    }

    var statement: String? {
        guard problem == nil else { return nil }
        return SnowflakeTimeTravel.clone(source, as: trimmedName, at: point.point, copyGrants: copyGrants,
                                         ignoreTablesWithInsufficientRetention: ignoresTablesWithoutRetention)
    }
}

struct SnowflakeTimeTravelCloneView: View {
    @Bindable var form: SnowflakeTimeTravelCloneForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Clone \(form.source.displayName)",
                            subtitle: "A clone shares its source’s storage until either changes; making it needs no warehouse. Review SQL… shows the "
                                + "CREATE … CLONE before it runs.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 560) {
            FieldRow("Name", width: 90) {
                TextField("Clone name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Clone name")
            }
            SnowflakeTimeTravelPointFields(point: form.point, labelWidth: 90)
            FieldRow("", width: 90) {
                if form.source.kind == .table {
                    Toggle("Copy the table’s grants (COPY GRANTS)", isOn: $form.copyGrants).toggleStyle(.checkbox)
                } else {
                    Toggle("Leave out tables whose retention doesn’t reach back that far", isOn: $form.ignoresTablesWithoutRetention).toggleStyle(.checkbox)
                        .disabled(form.point.when == .now)
                }
            }
        }
    }
}

// MARK: - Query As Of

@Observable
final class SnowflakeTimeTravelAsOfForm {
    let table: RelationalObjectRef
    let point = SnowflakeTimeTravelPointForm(allowsNow: false)
    var limit = "1000"

    init(_ table: RelationalObjectRef) {
        self.table = table
    }

    var problem: String? {
        guard let rows = Int(limit.trimmingCharacters(in: .whitespaces)), rows > 0 else { return "Show at least 1 row." }
        return point.problem
    }

    var sql: String? {
        guard problem == nil, let at = point.point, let rows = Int(limit.trimmingCharacters(in: .whitespaces)) else { return nil }
        return SnowflakeTimeTravel.selectSQL(of: table, at: at, limit: rows)
    }
}

struct SnowflakeTimeTravelAsOfView: View {
    @Bindable var form: SnowflakeTimeTravelAsOfForm
    let syntax: any RelationalSyntax
    let cancel: () -> Void
    let run: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(form.table.displayName) As It Was").font(.db(15, .bold))
                Text("Its rows as they were, read-only, in a new console. The SELECT runs on the session’s warehouse, which starts if it’s suspended.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 12)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                SnowflakeTimeTravelPointFields(point: form.point, labelWidth: 90)
                FieldRow("Rows", width: 90) {
                    TextField("Rows", text: $form.limit).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("At most this many rows")
                }
                if let sql = form.sql {
                    RelationalSQLText(text: sql, syntax: syntax, showsLineNumbers: false, wraps: true, fontSize: 12, accessibilityLabel: "SQL preview")
                        .frame(height: min(max(RelationalSQLText.height(of: sql, width: 524), 40), 120))
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                }
            }
            .padding(18)
            Divider()
            HStack {
                if let problem = form.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Run in New Console") { if let sql = form.sql { run(sql) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.sql == nil)
            }
            .padding(14)
        }
        .frame(width: 560)
    }
}

// MARK: - Data Retention

@Observable
final class SnowflakeTimeTravelRetentionForm {
    let target: SnowflakeTimeTravelTarget
    let current: SnowflakeRetention?
    let readProblem: String?
    let isReadOnly: Bool
    var ownDays: Bool
    var days: String

    init(_ target: SnowflakeTimeTravelTarget, current: SnowflakeRetention?, readProblem: String?, isReadOnly: Bool) {
        self.target = target
        self.current = current
        self.readProblem = readProblem
        self.isReadOnly = isReadOnly
        ownDays = current?.isSetOn(target.kind) ?? true
        days = String(current?.days ?? 1)
    }

    /// The days the form says; nil to take them from where the object is (UNSET).
    var chosenDays: Result<Int?, Problem> {
        guard ownDays else { return .success(nil) }
        guard let number = Int(days.trimmingCharacters(in: .whitespaces)) else { return .failure("Type the days as a whole number, 0 to 90.") }
        return .success(number)
    }

    var problem: String? {
        if isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        let days: Int?
        switch chosenDays {
        case .failure(let problem): return problem.message
        case .success(let chosen): days = chosen
        }
        if let problem = SnowflakeTimeTravel.retentionProblem(target, days: days) { return problem }
        if let current {
            let isOwn = current.isSetOn(target.kind)
            if (days == nil && !isOwn) || (days == current.days && isOwn) { return "Nothing has changed yet." }
        }
        return nil
    }
}

struct SnowflakeTimeTravelRetentionView: View {
    @Bindable var form: SnowflakeTimeTravelRetentionForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    private var parent: String {
        switch form.target.kind {
        case .table: "its schema’s"
        case .schema: "its database’s"
        case .database: "the account’s"
        }
    }

    var body: some View {
        RelationalFormSheet(title: "Data Retention of \(form.target.displayName)", subtitle: subtitle, flow: flow, syntax: syntax, problem: form.problem,
                            width: 520) {
            FieldRow("Now", width: 90) {
                Text(form.current.map { $0.description(for: form.target.kind) } ?? "Unknown")
                    .foregroundStyle(form.current == nil ? Theme.textTertiary : Theme.textPrimary)
            }
            FieldRow("Keep", width: 90) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Toggle("Its own:", isOn: $form.ownDays).toggleStyle(.checkbox)
                        TextField("Days", text: $form.days).textFieldStyle(.roundedBorder).frame(width: 60).disabled(!form.ownDays)
                            .accessibilityLabel("Retention days")
                        Text("days").foregroundStyle(Theme.textSecondary)
                    }
                    if !form.ownDays {
                        Text("Off: it takes \(parent) retention (UNSET).").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        }
    }

    private var subtitle: String {
        var text = "How long Snowflake keeps changed and dropped data, for Time Travel (reading as it was, cloning as it was) and UNDROP."
        if let problem = form.readProblem { text += " The retention couldn’t be read: \(problem)" }
        return text
    }
}
