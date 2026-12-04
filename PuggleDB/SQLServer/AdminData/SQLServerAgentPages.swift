import AppKit
import PuggleDBKit
import SwiftUI

/// The Agent tab's history: each run with its steps' runs under it, filtered by outcome, its durations decoded (hours
/// past a day included), and the selected run's message (and a step's log, when it logs to msdb).
struct SQLServerAgentHistoryPage: View {
    @Bindable var model: SQLServerAgentTabModel

    var body: some View {
        VSplitView {
            Table(model.historyRows, children: \.children, selection: $model.selectedHistoryRow) {
                TableColumn("Run") { row in
                    HStack(spacing: 5) {
                        Image(systemName: SQLServerAgentOutcomeStyle.symbol(row.outcome)).foregroundStyle(SQLServerAgentOutcomeStyle.color(row.outcome))
                            .accessibilityLabel(row.outcome.displayName)
                        Text(row.title).lineLimit(1)
                        if row.retries > 0 { RelationalBadge(text: "\(row.retries) retries", color: Theme.warning) }
                    }
                }
                .width(min: 160, ideal: 240)
                TableColumn("Outcome") { row in Text(row.outcome.displayName).foregroundStyle(SQLServerAgentOutcomeStyle.color(row.outcome)) }
                    .width(min: 60, ideal: 90)
                TableColumn("Started") { row in Text(SQLServerDataTime.full(row.started, in: model.zone)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 110, ideal: 150)
                TableColumn("Took") { row in Text(SQLServerDataTime.duration(row.duration)).monospacedDigit() }
                    .width(min: 50, ideal: 80)
                TableColumn("Message") { row in Text(SQLServerDataText.oneLine(row.message)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 160, ideal: 360)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first {
                    Button("Copy Message") {
                        model.selectedHistoryRow = id
                        if let row = model.selectedHistory { SQLServerDataText.copy(row.message) }
                    }
                }
                Divider()
                Menu("Forget History") {
                    Button("Older Than 30 Days…") { model.purgeHistory(olderThanDays: 30) }
                    Button("Older Than 90 Days…") { model.purgeHistory(olderThanDays: 90) }
                    Button("All of It…") { model.purgeHistory(olderThanDays: nil) }
                }
                .disabled(!model.canChange)
            }
            .overlay {
                if model.historyRows.isEmpty, model.hasLoaded, !model.isLoading {
                    EmptyStateView(symbol: "clock.badge.questionmark", title: "No Runs",
                                   message: model.outcomeFilter == .all ? "msdb keeps no runs of this yet." : "No run ended that way.")
                }
            }
            .frame(minHeight: 180, idealHeight: 330)
            detail.frame(minHeight: 110, idealHeight: 160)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let row = model.selectedHistory {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 18) {
                        SQLServerDataFact("Outcome", row.outcome.displayName)
                        SQLServerDataFact("Started", SQLServerDataTime.full(row.started, in: model.zone))
                        SQLServerDataFact("Took", SQLServerDataTime.duration(row.duration))
                        if let number = row.sqlMessage { SQLServerDataFact("Error", "\(number)") }
                        Spacer()
                        if row.stepID != nil {
                            Button("Show Step Log") { model.loadStepLog() }
                                .help("What the step wrote to msdb’s step log table, when it logs there")
                        }
                    }
                    Text(row.message).font(.code(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if let log = model.stepLogs[row.id] {
                        Divider()
                        Text(log).font(.code(11.5)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            EmptyStateView(symbol: "text.alignleft", title: "Select a Run", message: "What it reported shows here. A run’s steps are under it.")
        }
    }
}

/// The Agent tab's alerts, read-mostly: what each watches for and how often it fired; enabling and disabling one.
struct SQLServerAgentAlertsPage: View {
    @Bindable var model: SQLServerAgentTabModel

    var body: some View {
        if let problem = model.pageProblems[.alerts] {
            EmptyStateView(symbol: "bell.slash", title: "No Alerts Here", message: problem)
        } else {
            Table(model.alerts.sorted(using: model.alertOrder), selection: $model.selectedAlert, sortOrder: $model.alertOrder) {
                TableColumn("Name", value: \.name) { alert in
                    HStack(spacing: 5) {
                        Image(systemName: alert.isEnabled ? "bell.fill" : "bell.slash").foregroundStyle(alert.isEnabled ? Theme.accent : Theme.textTertiary)
                        Text(alert.name).foregroundStyle(alert.isEnabled ? Theme.textPrimary : Theme.textTertiary)
                    }
                }
                .width(min: 120, ideal: 200)
                TableColumn("Watches For", value: \.conditionText) { alert in Text(Self.condition(alert.condition)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 140, ideal: 260)
                TableColumn("Fired", value: \.occurrenceCount) { alert in Text(alert.occurrenceCount.formatted()).monospacedDigit() }
                    .width(min: 40, ideal: 60)
                TableColumn("Last Fired", value: \.lastFiredOrNever) { alert in Text(alert.lastOccurrence.map { SQLServerDataTime.short($0, in: model.zone) } ?? "Never").foregroundStyle(Theme.textSecondary) }
                    .width(min: 90, ideal: 130)
                TableColumn("Runs Job", value: \.jobText) { alert in Text(alert.jobName ?? "").foregroundStyle(Theme.textSecondary) }
                    .width(min: 80, ideal: 150)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: Int.self) { ids in
                if let id = ids.first, let alert = model.alerts.first(where: { $0.id == id }) {
                    Button(alert.isEnabled ? "Disable Alert" : "Enable Alert") { model.selectedAlert = id; model.toggleSelectedAlert() }
                        .disabled(!model.canChange)
                }
            }
            .overlay {
                if model.alerts.isEmpty, model.hasLoaded, !model.isLoading {
                    EmptyStateView(symbol: "bell", title: "No Alerts", message: "SQL Server Agent watches for nothing yet.")
                }
            }
        }
    }

    /// What an alert watches for, in words.
    static func condition(_ condition: SQLServerAgentAlert.Condition) -> String {
        switch condition {
        case .event(let messageID, let severity, let database, let keyword):
            var text = messageID > 0 ? "Error \(messageID)" : "Severity \(severity)"
            if let database { text += " in \(database)" }
            if let keyword { text += " with “\(keyword)”" }
            return text
        case .performance(let condition):
            return condition.replacingOccurrences(of: "|", with: " · ")
        case .wmi(let namespace, let query):
            return "WMI: \(query) (\(namespace))"
        }
    }
}

/// The Agent tab's operators, read-mostly: how each is reached and when they last were; enabling and disabling one.
struct SQLServerAgentOperatorsPage: View {
    @Bindable var model: SQLServerAgentTabModel

    var body: some View {
        Table(model.operators.sorted(using: model.operatorOrder), selection: $model.selectedOperator, sortOrder: $model.operatorOrder) {
            TableColumn("Name", value: \.name) { person in
                HStack(spacing: 5) {
                    Image(systemName: "person.crop.circle").foregroundStyle(person.isEnabled ? Theme.accent : Theme.textTertiary)
                    Text(person.name).foregroundStyle(person.isEnabled ? Theme.textPrimary : Theme.textTertiary)
                }
            }
            .width(min: 120, ideal: 180)
            TableColumn("E-mail", value: \.emailText) { person in Text(person.emailAddress ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 120, ideal: 200)
            TableColumn("Pager", value: \.pagerText) { person in Text(person.pagerAddress ?? "").foregroundStyle(Theme.textSecondary) }
                .width(min: 80, ideal: 150)
            TableColumn("On Duty", value: \.onDutyText) { person in
                Text(person.pagerDays.isEmpty ? "" : person.pagerDays.sorted().map { String($0.name.prefix(3)) }.joined(separator: ", ")).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 80, ideal: 150)
            TableColumn("Last E-mailed", value: \.lastEmailedOrNever) { person in Text(person.lastEmail.map { SQLServerDataTime.short($0, in: model.zone) } ?? "Never").foregroundStyle(Theme.textSecondary) }
                .width(min: 90, ideal: 130)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int.self) { ids in
            if let id = ids.first, let person = model.operators.first(where: { $0.id == id }) {
                Button(person.isEnabled ? "Disable Operator" : "Enable Operator") { model.selectedOperator = id; model.toggleSelectedOperator() }
                    .disabled(!model.canChange)
            }
        }
        .overlay {
            if model.operators.isEmpty, model.hasLoaded, !model.isLoading {
                EmptyStateView(symbol: "person.crop.circle.badge.questionmark", title: "No Operators",
                               message: "No one is set up to be told when jobs end or alerts fire. Notifications also need Database Mail on the server.")
            }
        }
    }
}

/// The Agent tab's proxies, read-only: the credentials steps of other subsystems run as.
struct SQLServerAgentProxiesPage: View {
    @Bindable var model: SQLServerAgentTabModel

    var body: some View {
        if let problem = model.pageProblems[.proxies] {
            EmptyStateView(symbol: "person.badge.key", title: "No Proxies Here", message: problem)
        } else {
            Table(model.proxies.sorted(using: model.proxyOrder), selection: $model.selectedProxy, sortOrder: $model.proxyOrder) {
                TableColumn("Name", value: \.name) { proxy in
                    Text(proxy.name).foregroundStyle(proxy.isEnabled ? Theme.textPrimary : Theme.textTertiary)
                }
                .width(min: 100, ideal: 160)
                TableColumn("Credential", value: \.credentialText) { proxy in
                    Text([proxy.credential, proxy.credentialIdentity.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")).foregroundStyle(Theme.textSecondary)
                }
                .width(min: 120, ideal: 200)
                TableColumn("Subsystems", value: \.subsystemsText) { proxy in Text(proxy.subsystems.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 100, ideal: 180)
                TableColumn("Used By", value: \.usedByText) { proxy in Text(proxy.principals.joined(separator: ", ")).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 100, ideal: 180)
            }
            .font(.db(12))
            .overlay {
                if model.proxies.isEmpty, model.hasLoaded, !model.isLoading {
                    EmptyStateView(symbol: "person.badge.key", title: "No Proxies",
                                   message: "Proxies let steps of other subsystems run as a credential; T-SQL steps don’t need one.")
                }
            }
        }
    }
}

/// The Agent tab's error log, newest line first, searched on the server.
struct SQLServerAgentLogPage: View {
    @Bindable var model: SQLServerAgentTabModel

    var body: some View {
        VStack(spacing: 0) {
            Table(model.logEntries.sorted(using: model.logOrder), sortOrder: $model.logOrder) {
                TableColumn("") { entry in
                    Image(systemName: Self.symbol(entry.level)).foregroundStyle(Self.color(entry.level)).accessibilityLabel(Self.title(entry.level))
                }
                .width(20)
                TableColumn("Date", value: \.dateOrNever) { entry in Text(SQLServerDataTime.full(entry.date, in: model.zone)).foregroundStyle(Theme.textSecondary) }
                    .width(min: 110, ideal: 150)
                TableColumn("Message", value: \.messageText) { entry in
                    Text((entry.code.map { "[\($0)] " } ?? "") + entry.text).lineLimit(2).textSelection(.enabled)
                }
                .width(min: 200, ideal: 600)
            }
            .font(.db(12))
            .overlay {
                if model.logEntries.isEmpty, model.hasLoaded, !model.isLoading {
                    EmptyStateView(symbol: "doc.text", title: model.logSearch.isEmpty ? "Nothing Logged" : "No Matches",
                                   message: model.logSearch.isEmpty ? "This log has no lines." : "No line has “\(model.logSearch)” in it.")
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("Start a New Log…") { model.cycleLog() }.disabled(!model.canChange)
            }
            .padding(8)
            .background(Theme.bar)
        }
    }

    static func symbol(_ level: SQLServerAgentLogEntry.Level) -> String {
        switch level {
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .information: "info.circle"
        }
    }

    static func color(_ level: SQLServerAgentLogEntry.Level) -> Color {
        switch level {
        case .error: Theme.danger
        case .warning: Theme.warning
        case .information: Theme.textTertiary
        }
    }

    static func title(_ level: SQLServerAgentLogEntry.Level) -> String {
        switch level {
        case .error: "Error"
        case .warning: "Warning"
        case .information: "Information"
        }
    }
}

// MARK: What the columns sort by

/// What the pages' columns show, which a click on their header sorts by, blanks first.
fileprivate extension SQLServerAgentAlert {
    var conditionText: String { SQLServerAgentAlertsPage.condition(condition) }
    var lastFiredOrNever: Date { lastOccurrence ?? .distantPast }
    var jobText: String { jobName ?? "" }
}

fileprivate extension SQLServerAgentOperator {
    var emailText: String { emailAddress ?? "" }
    var pagerText: String { pagerAddress ?? "" }
    var onDutyText: String { pagerDays.sorted().map { String($0.name.prefix(3)) }.joined(separator: ", ") }
    var lastEmailedOrNever: Date { lastEmail ?? .distantPast }
}

fileprivate extension SQLServerAgentProxy {
    var credentialText: String { [credential, credentialIdentity.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ") }
    var subsystemsText: String { subsystems.joined(separator: ", ") }
    var usedByText: String { principals.joined(separator: ", ") }
}

fileprivate extension SQLServerAgentLogEntry {
    var dateOrNever: Date { date ?? .distantPast }
    var messageText: String { (code.map { "[\($0)] " } ?? "") + text }
}
