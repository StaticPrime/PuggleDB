import AppKit
import PuggleDBKit
import SwiftUI

/// A Slow Log tab (Tools area): the commands the server found slow, newest first, with how long each took (in
/// milliseconds or microseconds), its client, and in a cluster its node; how many to show; the server's settings with
/// Configure; Clear; and Refresh with Auto-Refresh.
struct RedisSlowLogView: View {
    @Bindable var model: RedisSlowLogModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, tool: "Slow Log") {
                HStack(spacing: 6) {
                    BarButton(title: "Configure…", symbol: "gearshape", help: "Change what the server logs and how much it keeps",
                              isDisabled: !model.canChange) {
                        RedisSlowLogSettingsSheet.show(model: model, over: model.hostWindow)
                    }
                    BarButton(title: "Clear…", symbol: "trash", help: "Empty the server’s slow log", isDisabled: !model.canChange || model.entries.isEmpty) {
                        model.clear()
                    }
                }
                .fixedSize()
            }
            Divider()
            PostgresToolFilterBar {
                Picker(model.isCluster ? "Show per primary" : "Show", selection: $model.count) {
                    ForEach(RedisSlowLogCount.allCases) { count in Text(count.displayName).tag(count) }
                }
                .fixedSize()
                .help("How many entries to read from \(model.isCluster ? "each primary’s" : "the server’s") slow log")
                Picker("Durations in", selection: $model.unit) {
                    Text("ms").tag(RedisSlowLogUnit.milliseconds)
                    Text("µs").tag(RedisSlowLogUnit.microseconds)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Show durations in milliseconds or microseconds")
                if let summary = model.settingsSummary {
                    Text(summary).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail).help(summary)
                }
                Spacer(minLength: 6)
                Toggle("Refresh every", isOn: $model.autoRefresh)
                Picker("Every", selection: $model.interval) {
                    ForEach(RedisRefreshInterval.choices, id: \.self) { seconds in Text(RedisRefreshInterval.short(seconds)).tag(seconds) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!model.autoRefresh)
                BarButton(symbol: "arrow.clockwise", help: "Read the slow log again (⌘R)") { model.load() }
            }
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
                Divider()
            } else if let notice = model.notice {
                NoticeBar(text: notice, isError: false) { model.notice = nil }
                Divider()
            }
            content
            Divider()
            PostgresStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(statusText).monospacedDigit()
                ForEach(model.problems) { problem in
                    Label("\(problem.node.address): \(problem.message)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warning)
                        .lineLimit(1)
                }
                Spacer()
                if let problem = model.settingsProblem {
                    Text(problem).foregroundStyle(Theme.textTertiary).lineLimit(1).help(problem)
                } else if model.connection.isReadOnly {
                    Text("Read-only: the settings can’t be changed from here.").foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    @ViewBuilder private var content: some View {
        if model.entries.isEmpty {
            if model.hasLoaded {
                EmptyStateView(symbol: "tortoise", title: "Nothing Logged", message: emptyMessage)
            } else {
                ProgressView("Reading the slow log…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            RedisRowTable(rows: model.entries, columns: columns, revision: model.revision,
                             copyText: { $0.commandText(limit: 0) }, rowHeight: 20, sticksToBottom: false,
                             accessibilityLabel: "Slow commands", actions: actions,
                             doubleClick: { entry in openInWorkbench([entry]) },
                             onSelect: { model.selection = Set($0) })
        }
    }

    private var emptyMessage: String {
        guard let settings = model.currentSettings else { return "No command was slow enough to be logged since the log was last cleared." }
        if settings.isOff { return "The slow log is off: its threshold is -1. Configure it to log slow commands." }
        let threshold = RedisToolFormat.duration(microseconds: settings.slowerThan, unit: model.unit)
        return "No command took longer than \(threshold) since the log was last cleared."
    }

    private var statusText: String {
        let count = model.entries.count
        var text = "\(RedisToolFormat.count(count)) \(count == 1 ? "entry" : "entries")"
        if let oldest = model.entries.map(\.time).min() { text += ", since \(app.settings.redisTimestamp(oldest))" }
        return text
    }

    private var columns: [RedisRowTableColumn<RedisSlowLogEntry>] {
        let unit = model.unit
        let settings = app.settings
        var columns: [RedisRowTableColumn<RedisSlowLogEntry>] = [
            RedisRowTableColumn(id: "time-" + settings.redisTimestampStyle, title: "Time", width: settings.redisTimestampWidth, minWidth: 80,
                              text: { settings.redisTimestamp($0.time) }, color: { _ in Theme.textSecondaryNS },
                              tooltip: { "Entry \($0.entryID) of \($0.node.address)’s slow log" }, ascending: { $0.time < $1.time }),
            RedisRowTableColumn(id: "duration-" + unit.rawValue, title: "Duration", width: 100, minWidth: 60, isNumeric: true,
                              text: { RedisToolFormat.duration(microseconds: $0.duration, unit: unit) },
                              tooltip: { entry in
                                  var text = RedisToolFormat.count(entry.duration) + " µs"
                                  if let cpu = entry.cpuTime { text += ", at most \(RedisToolFormat.count(cpu)) µs of it on the CPU" }
                                  return text
                              },
                              ascending: { $0.duration < $1.duration }),
            RedisRowTableColumn(id: "command", title: "Command", width: 380, minWidth: 120, isMonospaced: true, text: { $0.commandText(limit: 300) },
                              tooltip: { $0.commandText(limit: 4000) }, ascending: { $0.commandName < $1.commandName }),
            RedisRowTableColumn(id: "client", title: "Client", width: 130, minWidth: 60, isMonospaced: true, text: { $0.clientAddress ?? "" },
                              color: { _ in Theme.textSecondaryNS }, ascending: { ($0.clientAddress ?? "") < ($1.clientAddress ?? "") }),
            RedisRowTableColumn(id: "name", title: "Client Name", width: 120, minWidth: 50, text: { $0.clientName ?? "" },
                              color: { _ in Theme.textSecondaryNS }, ascending: { ($0.clientName ?? "") < ($1.clientName ?? "") }),
        ]
        if model.isCluster {
            columns.append(RedisRowTableColumn(id: "node", title: "Node", width: 130, minWidth: 60, isMonospaced: true, text: { $0.node.address },
                                             color: { _ in Theme.textSecondaryNS }, ascending: { $0.node.address < $1.node.address }))
        }
        return columns
    }

    private var actions: [RedisRowTableAction<RedisSlowLogEntry>] {
        [
            RedisRowTableAction(title: "Copy Command") { entries in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entries.map { $0.commandText(limit: 0) }.joined(separator: "\n"), forType: .string)
            },
            RedisRowTableAction(title: "Open in a Workbench", isEnabled: { !$0.isEmpty && model.connection.session != nil }) { entries in
                openInWorkbench(entries)
            },
        ]
    }

    /// Opens the commands in a new Workbench, ready to run (not run). Arguments the log cut short stay cut.
    private func openInWorkbench(_ entries: [RedisSlowLogEntry]) {
        guard let workspace = model.windowController?.workspace, model.connection.session != nil else { return }
        let script = entries.map { $0.commandText(limit: 0) }.joined(separator: "\n")
        workspace.openWorkbench(in: model.connection, database: model.isCluster ? 0 : model.connection.profile.database, script: script)
    }
}

// MARK: Configure

/// The slow log settings sheet's state: the threshold (in milliseconds or microseconds) and how many entries to keep,
/// checked as typed, applied to every primary, with each node's outcome.
@Observable
final class RedisSlowLogSettingsState {
    let model: RedisSlowLogModel
    let closer: SheetCloser
    var threshold: String
    var unit: RedisSlowLogUnit {
        didSet {
            guard unit != oldValue, let microseconds = oldValue.microsecondsIfValid(threshold) else { return }
            threshold = Self.text(unit.value(microseconds: microseconds))
        }
    }
    var maxLength: String
    /// Each node's settings after Save, when some refused.
    private(set) var results: [RedisSlowLogNodeSettings]?
    var problem: String?
    private(set) var isSaving = false

    init(model: RedisSlowLogModel, closer: SheetCloser) {
        self.model = model
        self.closer = closer
        let settings = model.currentSettings ?? .defaults
        threshold = Self.text(model.unit.value(microseconds: settings.slowerThan))
        maxLength = String(settings.maxLength)
        unit = model.unit
    }

    /// The threshold in microseconds, when what's typed is a number of -1 or more.
    var thresholdMicroseconds: Int64? { unit.microsecondsIfValid(threshold) }

    /// The number of entries to keep, when what's typed is a whole number of 0 or more.
    var maxLengthValue: Int64? {
        guard let value = Int64(maxLength.trimmingCharacters(in: .whitespaces)), value >= 0 else { return nil }
        return value
    }

    var canSave: Bool { thresholdMicroseconds != nil && maxLengthValue != nil && model.canChange && !isSaving }

    /// What the threshold means: "Commands slower than 10 ms are logged (10,000 µs)."
    var thresholdMeaning: String {
        guard let microseconds = thresholdMicroseconds else {
            return "Enter a number: -1 turns the slow log off, and 0 logs every command."
        }
        let settings = RedisSlowLogSettings(slowerThan: microseconds, maxLength: maxLengthValue ?? 128)
        guard microseconds > 0 else { return settings.summary(in: unit) }
        let other: RedisSlowLogUnit = unit == .milliseconds ? .microseconds : .milliseconds
        return String(settings.summary(in: unit).dropLast()) + " (" + RedisToolFormat.duration(microseconds: microseconds, unit: other) + ")."
    }

    /// The server's defaults: commands over 10 ms, 128 entries.
    func useDefaults() {
        threshold = Self.text(unit.value(microseconds: RedisSlowLogSettings.defaults.slowerThan))
        maxLength = String(RedisSlowLogSettings.defaults.maxLength)
    }

    func save() {
        guard canSave, let microseconds = thresholdMicroseconds, let length = maxLengthValue else { return }
        isSaving = true
        problem = nil
        Task {
            defer { isSaving = false }
            do {
                guard let results = try await model.apply(slowerThan: microseconds, maxLength: length) else { return }
                model.unit = unit
                if results.contains(where: { $0.problem != nil }) {
                    self.results = results
                } else {
                    closer.close()
                }
            } catch is CancellationError {
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    /// A value without a needless ".0".
    static func text(_ value: Double) -> String {
        value.rounded() == value ? String(Int64(value)) : String(value)
    }
}

extension RedisSlowLogUnit {
    /// A threshold typed in this unit, in microseconds, when it's a number of -1 or more (decimals allowed in
    /// milliseconds).
    func microsecondsIfValid(_ text: String) -> Int64? {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite, value >= -1 else { return nil }
        if value < 0 { return value == -1 ? -1 : nil }
        return microseconds(value)
    }
}

/// The slow log settings sheet: what the server logs and how much it keeps.
struct RedisSlowLogSettingsSheet: View {
    @Bindable var state: RedisSlowLogSettingsState

    /// Opens the sheet over the window.
    static func show(model: RedisSlowLogModel, over window: NSWindow?) {
        guard model.canChange else { return }
        let closer = SheetCloser()
        let state = RedisSlowLogSettingsState(model: model, closer: closer)
        let host = NSHostingController(rootView: RedisSlowLogSettingsSheet(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Slow Log Settings"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Slow Log Settings").font(.db(15, .semibold))
            Text(state.model.isCluster
                 ? "These settings apply to every primary of “\(state.model.connection.name)”, each keeping a slow log of its own. They last until the servers restart, unless saved in their configuration files."
                 : "These settings are the server’s own, for every client of “\(state.model.connection.name)”. They last until it restarts, unless saved in its configuration file.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            FieldRow("Log commands slower than", width: 170) {
                HStack(spacing: 6) {
                    TextField("10", text: $state.threshold)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .monospacedDigit()
                    Picker("Unit", selection: $state.unit) {
                        Text("milliseconds").tag(RedisSlowLogUnit.milliseconds)
                        Text("microseconds").tag(RedisSlowLogUnit.microseconds)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            Text(state.thresholdMeaning)
                .font(.db(11.5))
                .foregroundStyle(state.thresholdMicroseconds == nil ? Theme.danger : Theme.textTertiary)
                .padding(.leading, 178)
            FieldRow("Keep the newest", width: 170) {
                HStack(spacing: 6) {
                    TextField("128", text: $state.maxLength)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .monospacedDigit()
                    Text("entries").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
            }
            Text(state.maxLengthValue == nil ? "Enter a whole number of 0 or more." : "Older entries are dropped as new ones come.")
                .font(.db(11.5))
                .foregroundStyle(state.maxLengthValue == nil ? Theme.danger : Theme.textTertiary)
                .padding(.leading, 178)
            if let problem = state.problem {
                Label(problem, systemImage: "xmark.octagon.fill")
                    .font(.db(12))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let results = state.results {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Not every node took the change:").font(.db(12, .semibold))
                    ForEach(results) { result in
                        Label(result.problem ?? "Changed: " + (result.settings?.summary(in: state.unit) ?? ""),
                              systemImage: result.problem == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.db(11.5))
                            .foregroundStyle(result.problem == nil ? Theme.success : Theme.warning)
                            .help(result.node.address)
                    }
                }
            }
            HStack {
                Button("Defaults") { state.useDefaults() }
                    .help("10 milliseconds and 128 entries, the server’s own defaults")
                Spacer()
                Button("Cancel") { state.closer.close() }
                    .keyboardShortcut(.cancelAction)
                Button(state.results == nil ? "Save" : "Done") {
                    if state.results == nil { state.save() } else { state.closer.close() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state.results == nil && !state.canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
