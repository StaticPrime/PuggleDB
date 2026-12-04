import AppKit
import PuggleDBKit
import SwiftUI

// The tool chrome (header, filter bar, status bar, search field, badge) and the SQL previews are the shared relational
// views (`PostgresToolHeader` and the rest are their PostgreSQL names, in PostgresSharedViews.swift).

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
    /// Roles already chosen, shown ticked and disabled. Roles are told apart scalar by scalar, as PostgreSQL tells
    /// them apart: of two whose names differ only in how an accent is written, each is a choice of its own.
    let chosen: Set<ScalarName>
    /// Roles that can't be chosen (the role itself, for its memberships).
    var excluded: Set<ScalarName> = []
    /// Offers PUBLIC (every role) first, for privileges.
    var offersPublic = false
    var action = "Choose"
    let choose: ([String]) -> Void
}

/// Chooses roles, searchable: the server's own, with the built-in ones apart.
struct PostgresRolePicker: View {
    let request: PostgresRolePickerRequest
    let close: () -> Void
    @State private var chosen: Set<ScalarName> = []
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
                    ForEach(own, id: \.name.scalarName) { role in
                        row(role.name, symbol: role.canLogin ? "person.crop.circle" : "person.2.circle",
                            detail: role.canLogin ? "Can log in" : "Group")
                    }
                }
                if !predefined.isEmpty {
                    Section("Built-in") {
                        ForEach(predefined, id: \.name.scalarName) { role in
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
                    request.choose(chosen.map(\.text).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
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
        request.roles.filter { !$0.isPredefined && !request.excluded.contains(ScalarName($0.name)) && matches($0.name) }
    }

    private var predefined: [PGRole] {
        request.roles.filter { $0.isPredefined && !request.excluded.contains(ScalarName($0.name)) && matches($0.name) }
    }

    private func matches(_ name: String) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || name.localizedCaseInsensitiveContains(text)
    }

    private func row(_ name: String, symbol: String, detail: String) -> some View {
        let key = ScalarName(name)
        let isHeld = request.chosen.contains(key)
        return Toggle(isOn: Binding(get: { chosen.contains(key) || isHeld },
                                    set: { if $0 { chosen.insert(key) } else { chosen.remove(key) } })) {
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
