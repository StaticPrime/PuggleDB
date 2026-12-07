import AppKit
import os
import PuggleDBKit
import SwiftUI

/// A Redshift console's session options: the WLM query group its statements run in, a time limit for each statement, and
/// whether Redshift may answer a query from its result cache. Each is a `RelationalSessionOption`, by the setting's name:
///
/// - `query_group`: `.choice(name)`, "" for none. `SET query_group TO 'name'`, the name written by
///   `RedshiftLiterals.string`; `RESET query_group` when it's cleared. SHOW's "unset" reads back as "".
/// - `statement_timeout`: `.number(milliseconds)`, 0 for no limit. `SET statement_timeout TO n`.
/// - `enable_result_cache_for_session`: `.flag(on)`. `SET enable_result_cache_for_session TO on` or `off`.
///
/// The console keeps only the options a person changed, and those that aren't Redshift's own defaults, and sends them
/// again when it reconnects: a console whose options were never changed sends no SQL for them, which on Serverless
/// would be billed. Query ▸ Session Options… edits them (`edit(_:inEffect:over:)`); a tool that sets the front console's
/// query group changes its options with `setting(queryGroup:in:)` and has the console apply them, so a reconnect keeps
/// the group. Each is harmless on a Serverless workgroup.
nonisolated enum RedshiftConsoleOptions {
    /// The WLM query group statements run in, which the query history shows as their label.
    static let queryGroup = "query_group"
    /// The longest a statement may run, in milliseconds.
    static let statementTimeout = "statement_timeout"
    /// Whether a query Redshift has run before, on tables that haven't changed, is answered from its result cache.
    static let resultCache = "enable_result_cache_for_session"

    /// The options in the order they're sent and read.
    static let ids = [queryGroup, statementTimeout, resultCache]

    // MARK: Sending and reading

    /// The SET or RESET for each option, in order; nothing for an option this doesn't know.
    static func statements(for options: [RelationalSessionOption]) -> [String] {
        options.compactMap { option -> String? in
            switch (option.id, option.value) {
            case (queryGroup, .choice(let name)):
                name.isEmpty ? "RESET query_group" : "SET query_group TO " + RedshiftLiterals.string(name)
            case (statementTimeout, .number(let milliseconds)):
                "SET statement_timeout TO \(max(milliseconds, 0))"
            case (resultCache, .flag(let on)):
                "SET enable_result_cache_for_session TO " + (on ? "on" : "off")
            default:
                nil
            }
        }
    }

    /// What each console connection's SHOWs gave.
    static let readings = RedshiftConsoleSettingReadings()

    /// What's in effect on a connection, by option ID, from a SHOW for each, sent on its own. It's read only when asked
    /// (Session Options… opening, a change applied), never on a timer: Serverless bills every query. An option whose
    /// SHOW fails (a server that doesn't have the setting), or whose value isn't one of the option's, is left out, and
    /// the others are still read.
    ///
    /// Redshift has no savepoints, so a SHOW that fails inside a transaction aborts it. While one is open on the
    /// connection, only the SHOWs that worked on it before are sent, and the other options show what SHOW gave before
    /// the transaction (`readings`). A failed transaction gets no SHOW at all.
    static func inEffect(on connection: any RelationalConnection) async -> [String: RelationalSessionOption.Value] {
        let before = readings.readings(of: connection)
        let status = await connection.transactionStatus
        var after = before
        var values: [String: RelationalSessionOption.Value] = [:]
        var stopped = status == .failed
        for id in ids {
            guard !stopped, status == .idle || before.readable.contains(id) else {
                values[id] = before.values[id]
                continue
            }
            do {
                let result = try await connection.query("SHOW " + id)
                after.readable.insert(id)
                let value = (result.rows.first?.first ?? nil).flatMap { self.value(of: id, shown: $0) }
                values[id] = value
                // Values read in a transaction may be rolled back with it, so only those read outside one are kept.
                if status == .idle { after.values[id] = value }
            } catch {
                guard status != .idle else { continue }
                // The transaction failed with it: nothing more is sent.
                stopped = true
                values[id] = before.values[id]
            }
        }
        readings.keep(after, of: connection)
        return values
    }

    /// An option's value as SHOW writes it: the query group's "unset" is none; a time limit is milliseconds, with or
    /// without a unit ("60000", "60s", "1min"); the cache is on or off.
    static func value(of id: String, shown: String) -> RelationalSessionOption.Value? {
        let text = shown.trimmingCharacters(in: .whitespaces)
        switch id {
        case queryGroup:
            return .choice(text == "unset" ? "" : text)
        case statementTimeout:
            return milliseconds(text).map { .number($0) }
        case resultCache:
            switch text.lowercased() {
            case "on", "true", "yes", "1": return .flag(true)
            case "off", "false", "no", "0": return .flag(false)
            default: return nil
            }
        default:
            return nil
        }
    }

    /// Milliseconds from a time limit as SHOW writes it: a bare number is milliseconds; ms, s, min, h and d are units.
    private static func milliseconds(_ text: String) -> Int? {
        let digits = text.prefix { $0.isNumber }
        guard let number = Int(digits) else { return nil }
        switch text.dropFirst(digits.count).trimmingCharacters(in: .whitespaces).lowercased() {
        case "", "ms": return number
        case "s": return number * 1_000
        case "min": return number * 60_000
        case "h": return number * 3_600_000
        case "d": return number * 86_400_000
        default: return nil
        }
    }

    // MARK: The console's options

    /// The options' values to show: Redshift's defaults, then the console's options, then what's in effect on its
    /// session where Redshift says.
    static func values(of options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value]) -> RedshiftConsoleSessionValues {
        var values = RedshiftConsoleSessionValues()
        for option in options { values.set(option.id, to: option.value) }
        for (id, value) in inEffect { values.set(id, to: value) }
        return values
    }

    /// The options a console keeps and sends after its sheet: each one changed from what was shown (one put back to its
    /// default among them, so its RESET or SET goes out), and each one that isn't Redshift's default.
    static func options(choosing chosen: RedshiftConsoleSessionValues, shown: RedshiftConsoleSessionValues) -> [RelationalSessionOption] {
        let defaults = RedshiftConsoleSessionValues()
        return chosen.options.filter { option in
            option.value != shown.value(of: option.id) || option.value != defaults.value(of: option.id)
        }
    }

    /// The options with the query group set to `name` ("" for none) and the others kept: what a tool hands the front
    /// console to apply, so the group stays with the console when it reconnects.
    static func setting(queryGroup name: String, in options: [RelationalSessionOption]) -> [RelationalSessionOption] {
        let option = RelationalSessionOption(id: queryGroup, value: .choice(name))
        var result = options
        if let index = result.firstIndex(where: { $0.id == queryGroup }) {
            result[index] = option
        } else {
            result.insert(option, at: 0)
        }
        return result
    }

    /// The query group the options set; nil when they don't set one, "" when they clear it.
    static func queryGroupName(in options: [RelationalSessionOption]) -> String? {
        for option in options where option.id == queryGroup {
            if case .choice(let name) = option.value { return name }
        }
        return nil
    }

    // MARK: The sheet

    /// Query ▸ Session Options…: the options over what's in effect on the console's session; Done gives the options to
    /// send (`options(choosing:shown:)`), nil when nothing changed or the sheet was cancelled.
    @MainActor
    static func edit(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value], over window: NSWindow?) async
        -> [RelationalSessionOption]? {
        let shown = values(of: options, inEffect: inEffect)
        let chosen = await RelationalConsoleSheets.present("Session Options", over: window) { finish in
            RedshiftConsoleSessionOptionsView(values: shown, shown: shown, finish: finish)
        }
        guard let chosen, chosen != shown else { return nil }
        return self.options(choosing: chosen, shown: shown)
    }
}

/// What SHOW gave on each console connection (`RedshiftConsoleOptions.inEffect`): the settings whose SHOW worked there,
/// the only ones sent again while a transaction is open on it, and their values as read outside a transaction. A
/// connection's readings go when it does.
nonisolated final class RedshiftConsoleSettingReadings: Sendable {
    /// One connection's readings.
    struct Readings: Hashable, Sendable {
        /// The settings whose SHOW worked on the connection, so the server has them.
        var readable: Set<String> = []
        /// What SHOW last gave for each outside a transaction.
        var values: [String: RelationalSessionOption.Value] = [:]
    }

    private struct Entry {
        weak var connection: (any RelationalConnection)?
        var readings: Readings
    }

    private let entries = OSAllocatedUnfairLock<[ObjectIdentifier: Entry]>(uncheckedState: [:])

    /// The connection's readings; none for one SHOW hasn't read yet.
    func readings(of connection: any RelationalConnection) -> Readings {
        entries.withLockUnchecked { entries in
            guard let entry = entries[ObjectIdentifier(connection)], entry.connection === connection else { return Readings() }
            return entry.readings
        }
    }

    /// Keeps the connection's readings, and lets go of those of connections that have gone.
    func keep(_ readings: Readings, of connection: any RelationalConnection) {
        entries.withLockUnchecked { entries in
            entries = entries.filter { $0.value.connection != nil }
            entries[ObjectIdentifier(connection)] = Entry(connection: connection, readings: readings)
        }
    }
}

/// A Redshift console's session options as its sheet edits them, each Redshift's default to begin with.
nonisolated struct RedshiftConsoleSessionValues: Hashable, Sendable {
    /// The WLM query group; empty for none.
    var queryGroup = ""
    /// The longest a statement may run, in milliseconds; 0 for no limit.
    var statementTimeout = 0
    /// A query run before, on tables that haven't changed, is answered from Redshift's result cache.
    var usesResultCache = true

    /// Each as its option, in the order they're sent.
    var options: [RelationalSessionOption] {
        RedshiftConsoleOptions.ids.compactMap { id in value(of: id).map { RelationalSessionOption(id: id, value: $0) } }
    }

    /// An option's value; nil for one this doesn't know.
    func value(of id: String) -> RelationalSessionOption.Value? {
        switch id {
        case RedshiftConsoleOptions.queryGroup: .choice(queryGroup)
        case RedshiftConsoleOptions.statementTimeout: .number(statementTimeout)
        case RedshiftConsoleOptions.resultCache: .flag(usesResultCache)
        default: nil
        }
    }

    /// Takes an option's value; one this doesn't know, or of another kind, changes nothing.
    mutating func set(_ id: String, to value: RelationalSessionOption.Value) {
        switch (id, value) {
        case (RedshiftConsoleOptions.queryGroup, .choice(let name)): queryGroup = name.trimmingCharacters(in: .whitespaces)
        case (RedshiftConsoleOptions.statementTimeout, .number(let milliseconds)): statementTimeout = max(milliseconds, 0)
        case (RedshiftConsoleOptions.resultCache, .flag(let on)): usesResultCache = on
        default: break
        }
    }
}

/// The Session Options sheet: the query group, a time limit and the result cache in plain words, each with the setting
/// it sends under it, then the statements Done sends.
private struct RedshiftConsoleSessionOptionsView: View {
    @State var values: RedshiftConsoleSessionValues
    /// What the session had when the sheet opened.
    let shown: RedshiftConsoleSessionValues
    let finish: (RedshiftConsoleSessionValues?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text("Session Options").font(.db(14, .bold)).frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .top], 20).padding(.bottom, 4)
            Form {
                Section("Workload") {
                    LabeledContent {
                        TextField("Query group", text: $values.queryGroup, prompt: Text("None"))
                            .labelsHidden()
                            .frame(width: 180)
                    } label: {
                        labeled("Query group", "SET query_group: the queue that lists the group runs the statements, and the query history labels them with it")
                    }
                }
                Section("Running") {
                    Toggle(isOn: Binding(get: { values.statementTimeout > 0 }, set: { values.statementTimeout = $0 ? max(values.statementTimeout, 60_000) : 0 })) {
                        labeled("Stop a statement that runs longer than a time limit", "SET statement_timeout")
                    }
                    if values.statementTimeout > 0 {
                        LabeledContent {
                            TextField("Milliseconds", value: Binding(get: { values.statementTimeout }, set: { values.statementTimeout = max($0, 1) }),
                                      format: .number.grouping(.never))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 110)
                        } label: {
                            labeled("Milliseconds a statement may run", "Redshift cancels it then, and says so")
                        }
                    }
                    Toggle(isOn: $values.usesResultCache) {
                        labeled("Answer a query run before from Redshift’s result cache, while its tables haven’t changed",
                                "SET enable_result_cache_for_session")
                    }
                }
                Section("The Statements Sent") {
                    Text(statementsSent)
                        .font(.code(11))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack(spacing: 8) {
                Button("Reset to Defaults") { values = RedshiftConsoleSessionValues() }
                    .disabled(values == RedshiftConsoleSessionValues())
                Spacer()
                Button("Cancel") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Done") { finish(chosen) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .frame(height: 50)
        }
        .frame(width: 540, height: 470)
    }

    /// The values as Done gives them: the query group without spaces around it.
    private var chosen: RedshiftConsoleSessionValues {
        var chosen = values
        chosen.set(RedshiftConsoleOptions.queryGroup, to: .choice(values.queryGroup))
        return chosen
    }

    /// What Done sends, or that it sends nothing.
    private var statementsSent: String {
        guard chosen != shown else { return "Nothing has changed, so nothing is sent." }
        return RedshiftConsoleOptions.statements(for: RedshiftConsoleOptions.options(choosing: chosen, shown: shown)).joined(separator: ";\n") + ";"
    }

    /// A label in words, with the setting under it.
    private func labeled(_ title: String, _ setting: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(setting).font(.code(10.5)).foregroundStyle(.secondary)
        }
    }
}
