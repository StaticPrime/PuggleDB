import AppKit
import PuggleDBKit
import SwiftUI

/// The bar along the top of a PostgreSQL tool's tab, as `ToolHeader` is in a MongoDB window: where it is (connection ›
/// database › object) with the tool's name, and the tool's commands on the right.
struct PostgresToolHeader<Trailing: View>: View {
    let connection: PostgresOpenConnection
    var database: String?
    var item: (symbol: String, name: String)?
    let tool: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(connection.saved.color), size: 8)
            Text(connection.name).font(.db(12)).foregroundStyle(database == nil && item == nil ? Theme.textPrimary : Theme.textSecondary)
                .lineLimit(1)
            if let database {
                chevron
                Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
                Text(database).font(.db(12)).foregroundStyle(item == nil ? Theme.textPrimary : Theme.textSecondary).lineLimit(1)
            }
            if let item {
                chevron
                Image(systemName: item.symbol).font(.system(size: 11)).foregroundStyle(Theme.accent)
                Text(item.name).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
            }
            Text(tool)
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
                .fixedSize()
            if connection.isReadOnly {
                Label("Read-Only", systemImage: "lock.fill")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.bar)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
    }
}

/// A thin bar under a tool's header with its filters and the commands for what's selected.
struct PostgresToolFilterBar<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 10) {
            content()
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.bar)
    }
}

/// The bar at the bottom of a tool's tab: what it shows, in a few words.
struct PostgresStatusBar<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            content()
        }
        .font(.db(11.5))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Theme.bar)
    }
}

/// A search field for a tool's filter bar.
struct PostgresSearchField: View {
    @Binding var text: String
    var placeholder = "Search"
    var width: CGFloat = 180

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
            TextField(placeholder, text: $text).textFieldStyle(.plain).font(.db(12))
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textTertiary)
                    .help("Clear the search")
            }
        }
        .padding(.horizontal, 7)
        .frame(width: width, height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
    }
}

/// A small capsule with a word in it: a role's attribute, a setting's "Restart needed".
struct PostgresBadge: View {
    let text: String
    var color: Color = Theme.accent
    var symbol: String?

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.system(size: 8, weight: .semibold)) }
            Text(text)
        }
        .font(.db(10.5, .medium))
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Capsule().fill(color.opacity(0.13)))
        .fixedSize()
    }
}

// MARK: SQL to read

/// SQL to read, colored as the console colors it: the statements a sheet is about to run, a query the profiler or the
/// activity list shows. It can be selected and copied, not edited.
struct PostgresSQLPreview: NSViewRepresentable {
    let text: String
    var wraps = true
    var fontSize: CGFloat = 12

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = !wraps
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = Theme.codeFont(fontSize)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.usesFindBar = true
        if !wraps {
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isHorizontallyResizable = true
        }
        show(text, in: textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != text else { return }
        show(text, in: textView)
    }

    private func show(_ text: String, in textView: NSTextView) {
        textView.string = text
        if let storage = textView.textStorage {
            PostgresSQLColors.color(storage, font: Theme.codeFont(fontSize))
        }
    }
}

/// The colors of SQL's tokens, from PostgreSQL's own tokenizer.
enum PostgresSQLColors {
    static func color(_ storage: NSTextStorage, font: NSFont) {
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: whole)
        for token in PostgresSQL.tokens(in: storage.string) where NSMaxRange(token.range) <= storage.length {
            guard let color = color(token.kind) else { continue }
            storage.addAttribute(.foregroundColor, value: color, range: token.range)
            if token.kind == .keyword {
                storage.addAttribute(.font, value: Theme.codeFont(font.pointSize, .semibold), range: token.range)
            }
        }
        storage.endEditing()
    }

    private static func color(_ kind: PostgresSQL.TokenKind) -> NSColor? {
        switch kind {
        case .keyword: Theme.keyNS
        case .string: Theme.stringNS
        case .number: Theme.numberNS
        case .comment: .tertiaryLabelColor
        case .function: Theme.codeNS
        case .type: Theme.dateNS
        case .parameter: Theme.boolNS
        case .operator, .punctuation: Theme.punctuationNS
        case .identifier, .quotedIdentifier: nil
        }
    }

    /// Statements as a script: each ending with a semicolon, one after another.
    static func script(_ statements: [String]) -> String {
        statements.map { $0.hasSuffix(";") ? $0 : $0 + ";" }.joined(separator: "\n")
    }
}

// MARK: Running and asking

/// What the administration tools share: running statements, saying why something failed, asking first.
@MainActor
enum PostgresAdmin {
    /// Runs statements in order on one connection to `database`: in a transaction (all or nothing) unless asked not
    /// to. Throws the first statement's error that the server refused. A connection of its own, closed afterwards,
    /// leaves none behind in a database that's seldom used (a template that CREATE DATABASE copies needs no one in it).
    static func run(_ statements: [String], in database: String, session: any PostgresSession, transaction: Bool = true,
                    ownConnection: Bool = false) async throws {
        guard !statements.isEmpty else { return }
        let body: @Sendable (any PostgresConnection) async throws -> Void = { connection in
            if transaction { _ = try await connection.execute("BEGIN", parameters: []) }
            do {
                for statement in statements { _ = try await connection.execute(statement, parameters: []) }
                if transaction { _ = try await connection.execute("COMMIT", parameters: []) }
            } catch {
                if transaction { _ = try? await connection.execute("ROLLBACK", parameters: []) }
                throw error
            }
        }
        guard ownConnection else { return try await session.withConnection(to: database, body) }
        let connection = try await session.openConnection(to: database)
        do {
            try await body(connection)
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }

    /// The error as a sentence. When the server says the signed-in role may not do it (42501), `needs` says what it
    /// would take.
    static func message(_ error: any Error, needs: String? = nil) -> String {
        let text = OpenConnection.message(error)
        if let needs, let error = error as? PGError, error.code == "42501" { return text + "\n" + needs }
        return text
    }

    /// Asks one question in an alert over a window, with the action's button and a way out named as the question needs
    /// ("Keep Running" rather than a second "Cancel" beside "Cancel Query").
    static func ask(_ title: String, _ message: String, action: String, keep: String = "Cancel", destructive: Bool = false,
                    over window: NSWindow?) async -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let button = alert.addButton(withTitle: action)
        button.hasDestructiveAction = destructive
        alert.addButton(withTitle: keep)
        return await CollectionTabModel.confirm(alert, over: window)
    }

    /// "4 s", "12 min", "3 h 20 min", "2 d 4 h": how long something has been going.
    static func elapsed(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let seconds = max(now.timeIntervalSince(date), 0)
        if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
        if seconds < 60 { return String(format: seconds < 10 ? "%.1f s" : "%.0f s", seconds) }
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }

    /// When something happened, short: the time for today's, the day and time for this year's, the date otherwise.
    static func when(_ date: Date?) -> String {
        guard let date else { return "" }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    /// Milliseconds as the profiler shows them: "0.42 ms", "12 ms", "1.8 s", "4 min 12 s".
    static func milliseconds(_ value: Double) -> String {
        if value < 1 { return value.formatted(.number.precision(.fractionLength(0...2))) + " ms" }
        if value < 1000 { return value.formatted(.number.precision(.fractionLength(0...1))) + " ms" }
        let seconds = value / 1000
        if seconds < 60 { return seconds.formatted(.number.precision(.fractionLength(0...1))) + " s" }
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }
}

// MARK: Choosing roles

/// A request for the role picker: whose roles, and what happens with the ones chosen.
struct PostgresRolePickerRequest: Identifiable {
    let id = UUID()
    let title: String
    var message: String?
    /// Every role it can choose from: the server's own, then the built-in ones.
    let roles: [PGRole]
    /// Roles already chosen, shown ticked and disabled.
    let chosen: Set<String>
    /// Roles that can't be chosen (the role itself, for its memberships).
    var excluded: Set<String> = []
    /// Offers PUBLIC (every role) first, for privileges.
    var offersPublic = false
    var action = "Choose"
    let choose: ([String]) -> Void
}

/// Chooses roles, searchable: the server's own, with the built-in ones apart.
struct PostgresRolePicker: View {
    let request: PostgresRolePickerRequest
    let close: () -> Void
    @State private var chosen: Set<String> = []
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(request.title).font(.db(14, .bold))
            if let message = request.message {
                Text(message).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            TextField("Search", text: $search).textFieldStyle(.roundedBorder)
            List {
                if request.offersPublic, matches("PUBLIC") {
                    row("PUBLIC", symbol: "globe", detail: "Every role, now and to come")
                }
                Section("Roles") {
                    ForEach(own, id: \.name) { role in
                        row(role.name, symbol: role.canLogin ? "person.crop.circle" : "person.2.circle",
                            detail: role.canLogin ? "Can log in" : "Group")
                    }
                }
                if !predefined.isEmpty {
                    Section("Built-in") {
                        ForEach(predefined, id: \.name) { role in
                            row(role.name, symbol: "shield", detail: PostgresRoleText.builtinSummary(role.name))
                        }
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            HStack {
                Text(chosen.isEmpty ? "" : "\(chosen.count) chosen").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(request.action) {
                    request.choose(chosen.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 460, height: 540)
    }

    private var own: [PGRole] {
        request.roles.filter { !$0.isPredefined && !request.excluded.contains($0.name) && matches($0.name) }
    }

    private var predefined: [PGRole] {
        request.roles.filter { $0.isPredefined && !request.excluded.contains($0.name) && matches($0.name) }
    }

    private func matches(_ name: String) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || name.localizedCaseInsensitiveContains(text)
    }

    private func row(_ name: String, symbol: String, detail: String) -> some View {
        let isHeld = request.chosen.contains(name)
        return Toggle(isOn: Binding(get: { chosen.contains(name) || isHeld },
                                    set: { if $0 { chosen.insert(name) } else { chosen.remove(name) } })) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(Theme.accent).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.db(12.5, .medium))
                    Text(detail).font(.db(10.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(isHeld)
    }
}

/// How roles are described in words.
enum PostgresRoleText {
    /// What a built-in role is for, in a line.
    static func builtinSummary(_ name: String) -> String {
        switch name {
        case "pg_read_all_data": "Reads every table, view and sequence"
        case "pg_write_all_data": "Writes to every table and sequence"
        case "pg_read_all_settings": "Reads every setting, even the private ones"
        case "pg_read_all_stats": "Sees everyone’s activity and statistics"
        case "pg_stat_scan_tables": "Runs the monitoring functions that lock tables"
        case "pg_monitor": "Reads every setting and statistic, for monitoring"
        case "pg_database_owner": "Stands for each database’s owner"
        case "pg_signal_backend": "Cancels queries and closes others’ connections"
        case "pg_read_server_files": "Reads files on the server (COPY FROM a file)"
        case "pg_write_server_files": "Writes files on the server (COPY TO a file)"
        case "pg_execute_server_program": "Runs programs on the server (COPY … PROGRAM)"
        case "pg_checkpoint": "Runs CHECKPOINT"
        case "pg_maintain": "Vacuums, analyzes and reindexes every table"
        case "pg_use_reserved_connections": "Uses the connections kept for it"
        case "pg_create_subscription": "Creates subscriptions"
        default: "A role the server has built in"
        }
    }

    /// The attributes set on a role, as badges: "Superuser", "Create DB"…
    static func attributes(_ role: PGRole) -> [String] {
        var attributes: [String] = []
        if role.isSuperuser { attributes.append("Superuser") }
        if role.canCreateDatabases { attributes.append("Create DB") }
        if role.canCreateRoles { attributes.append("Create Role") }
        if role.canReplicate { attributes.append("Replication") }
        if role.bypassesRowSecurity { attributes.append("Bypass RLS") }
        if !role.inherits { attributes.append("No Inherit") }
        return attributes
    }
}
