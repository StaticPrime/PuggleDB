import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What can be done to a warehouse: each shows its SQL for review first (`SnowflakeOpsReview`), saying plainly when it
/// uses credits; Resize…, Change… and New Warehouse… go through a form first. A read-only connection offers none.
enum SnowflakeWarehouseActions {
    enum Action: String, CaseIterable {
        case resume, suspend, resize, change, abortAllQueries, drop
    }

    /// Shows the review (or the form) for `action` on `warehouse`, as the list last read it; `onDone` runs once the
    /// change has run.
    static func perform(_ action: Action, on warehouse: SnowflakeWarehouse, connection: RelationalOpenConnection, over window: NSWindow?,
                        onDone: @escaping () -> Void) {
        guard !connection.isReadOnly else { return }
        let name = warehouse.name
        switch action {
        case .resume:
            review(SnowflakeWarehouses.resume(warehouse), title: "Resume Warehouse", message: "\(name) starts now, rather than when a query first needs it.",
                   action: "Resume Warehouse", connection: connection, over: window, onDone: onDone)
        case .suspend:
            review(SnowflakeWarehouses.suspend(warehouse), title: "Suspend Warehouse", message: "\(name) stops once the statements running on it finish.",
                   action: "Suspend Warehouse", connection: connection, over: window, onDone: onDone)
        case .abortAllQueries:
            review(SnowflakeWarehouses.abortAllQueries(warehouse), title: "Abort All Queries",
                   message: "Every statement running or queued on \(name) stops, whoever sent it.", action: "Abort All Queries", isDestructive: true,
                   connection: connection, over: window, onDone: onDone)
        case .drop:
            review(SnowflakeWarehouses.drop(warehouse), title: "Drop Warehouse", message: "\(name) is dropped, and can't be brought back.",
                   action: "Drop Warehouse", isDestructive: true, confirmName: name, connection: connection, over: window, onDone: onDone)
        case .resize:
            SnowflakeWarehouseResizeForm.present(warehouse, connection: connection, over: window, onDone: onDone)
        case .change:
            Task { await SnowflakeWarehouseForm.presentChange(warehouse, connection: connection, over: window, onDone: onDone) }
        }
    }

    /// New Warehouse…: the form for a new warehouse, made suspended unless the form says otherwise.
    static func create(on connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping () -> Void) {
        guard !connection.isReadOnly else { return }
        SnowflakeWarehouseForm.present(SnowflakeWarehouseForm(SnowflakeWarehouseSettings(name: "")), connection: connection, over: window, onDone: onDone)
    }

    private static func review(_ change: SnowflakeWarehouseChange, title: String, message: String, action: String, isDestructive: Bool = false,
                               confirmName: String? = nil, connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping () -> Void) {
        SnowflakeOpsReview.present(title: title, message: message, action: action, statements: change.statements, credits: change.credits,
                                   notes: change.notes, isDestructive: isDestructive, confirmName: confirmName, on: connection, over: window) { _ in onDone() }
    }
}

// MARK: - New and Change

/// The New Warehouse and Change Warehouse form's state: every setting as the form shows it (numbers as typed), made
/// into `SnowflakeWarehouseSettings` and the CREATE or ALTER it takes.
@Observable
final class SnowflakeWarehouseForm {
    /// The settings before the change; nil for a new warehouse.
    let original: SnowflakeWarehouseSettings?
    /// Whether the warehouse runs now, for what a bigger size costs.
    let state: SnowflakeWarehouse.State
    /// Why the warehouse's timeouts couldn't be read, when they couldn't.
    var readProblem: String?

    var name: String
    var size: SnowflakeWarehouseSize
    var type: SnowflakeWarehouseType
    var suspends: Bool
    var autoSuspend: String
    var autoResume: Bool
    var initiallySuspended: Bool
    var minClusters: String
    var maxClusters: String
    var scalingPolicy: SnowflakeWarehouseScalingPolicy
    var acceleration: Bool
    var scaleFactor: String
    var hasStatementTimeout: Bool
    var statementTimeout: String
    var hasQueuedTimeout: Bool
    var queuedTimeout: String
    var resourceMonitor: String
    var comment: String

    init(_ settings: SnowflakeWarehouseSettings, original: SnowflakeWarehouseSettings? = nil, state: SnowflakeWarehouse.State = .suspended) {
        self.original = original
        self.state = state
        name = settings.name
        size = settings.size
        type = settings.type
        suspends = settings.autoSuspendSeconds != nil
        autoSuspend = String(settings.autoSuspendSeconds ?? 600)
        autoResume = settings.autoResume
        initiallySuspended = settings.initiallySuspended
        minClusters = String(settings.minClusterCount)
        maxClusters = String(settings.maxClusterCount)
        scalingPolicy = settings.scalingPolicy
        acceleration = settings.enableQueryAcceleration
        scaleFactor = String(settings.queryAccelerationMaxScaleFactor)
        hasStatementTimeout = settings.statementTimeoutSeconds != nil
        statementTimeout = settings.statementTimeoutSeconds.map(String.init) ?? "3600"
        hasQueuedTimeout = settings.statementQueuedTimeoutSeconds != nil
        queuedTimeout = settings.statementQueuedTimeoutSeconds.map(String.init) ?? "600"
        resourceMonitor = settings.resourceMonitor
        comment = settings.comment
    }

    var isNew: Bool { original == nil }

    /// Whether the warehouse can run more than one cluster, as the form has it.
    var isMultiCluster: Bool { (Self.number(maxClusters) ?? 1) > 1 }

    private static func number(_ text: String) -> Int? { Int(text.trimmingCharacters(in: .whitespaces)) }

    /// The settings the form says, or why it can't say them.
    var built: Result<SnowflakeWarehouseSettings, Problem> {
        var settings = SnowflakeWarehouseSettings(name: name.trimmingCharacters(in: .whitespaces))
        settings.size = size
        settings.type = type
        if suspends {
            guard let seconds = Self.number(autoSuspend), seconds > 0 else { return .failure("Auto-suspend takes a number of seconds, 1 or more.") }
            settings.autoSuspendSeconds = seconds
        } else {
            settings.autoSuspendSeconds = nil
        }
        settings.autoResume = autoResume
        settings.initiallySuspended = initiallySuspended
        guard let fewest = Self.number(minClusters), let most = Self.number(maxClusters) else {
            return .failure("Clusters are whole numbers, 1 or more.")
        }
        settings.minClusterCount = fewest
        settings.maxClusterCount = most
        settings.scalingPolicy = scalingPolicy
        settings.enableQueryAcceleration = acceleration
        guard let factor = Self.number(scaleFactor) else { return .failure("Query acceleration's scale factor is a whole number from 0 to 100.") }
        settings.queryAccelerationMaxScaleFactor = factor
        if hasStatementTimeout {
            guard let seconds = Self.number(statementTimeout) else { return .failure("The statement timeout is a number of seconds.") }
            settings.statementTimeoutSeconds = seconds
        }
        if hasQueuedTimeout {
            guard let seconds = Self.number(queuedTimeout) else { return .failure("The queued timeout is a number of seconds.") }
            settings.statementQueuedTimeoutSeconds = seconds
        }
        settings.resourceMonitor = resourceMonitor.trimmingCharacters(in: .whitespaces)
        settings.comment = comment
        if let problem = SnowflakeWarehouses.problem(with: settings) { return .failure(Problem(stringLiteral: problem)) }
        return .success(settings)
    }

    /// The CREATE or ALTER the form makes; nil while it has a problem.
    var change: SnowflakeWarehouseChange? {
        guard case .success(let settings) = built else { return nil }
        guard let original else { return SnowflakeWarehouses.create(settings) }
        return SnowflakeWarehouses.alter(original, to: settings, state: state)
    }

    /// Why Review SQL… can't go on yet.
    var problem: String? {
        if case .failure(let problem) = built { return problem.message }
        if change?.statements.isEmpty == true { return "Nothing has changed yet." }
        return nil
    }

    // MARK: Presenting

    /// Change…: the warehouse's settings as they are, its timeouts read with SHOW PARAMETERS (no warehouse needed).
    static func presentChange(_ warehouse: SnowflakeWarehouse, connection: RelationalOpenConnection, over window: NSWindow?,
                              onDone: @escaping () -> Void) async {
        var parameters: [SnowflakeWarehouseParameter] = []
        var readProblem: String?
        if let session = connection.snowflakeSession {
            do {
                parameters = try await SnowflakeWarehouses.parameters(of: warehouse.name, on: session)
            } catch {
                if connection.noteFailure(error) { return }
                readProblem = OpenConnection.message(error)
            }
        }
        let settings = SnowflakeWarehouseSettings(warehouse, parameters: parameters)
        let form = SnowflakeWarehouseForm(settings, original: settings, state: warehouse.state)
        form.readProblem = readProblem
        present(form, connection: connection, over: window, onDone: onDone)
    }

    static func present(_ form: SnowflakeWarehouseForm, connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping () -> Void) {
        guard let runner = SnowflakeOpsChangeRunner(connection) else { return }
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil, let change = form.change else { return nil }
            let name = form.name.trimmingCharacters(in: .whitespaces)
            return SnowflakeOpsReview.make(title: form.isNew ? "New Warehouse" : "Change Warehouse",
                                           message: form.isNew ? "Make the warehouse \(name)." : "Change \(form.original?.name ?? name)'s settings.",
                                           action: form.isNew ? "Create Warehouse" : "Change Warehouse", statements: change.statements,
                                           credits: change.credits, notes: change.notes, on: connection) { _ in onDone() }
        }
        let title = form.isNew ? "New Warehouse" : "Change Warehouse"
        RelationalFormFlow.present(title, over: window, flow: flow, form: form) {
            SnowflakeWarehouseFormView(form: form, flow: flow, syntax: runner.changeSyntax)
        }
    }
}

struct SnowflakeWarehouseFormView: View {
    @Bindable var form: SnowflakeWarehouseForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    private static let labelWidth: CGFloat = 130

    var body: some View {
        RelationalFormSheet(title: form.isNew ? "New Warehouse" : "Change \(form.original?.name ?? "Warehouse")", subtitle: subtitle, flow: flow,
                            syntax: syntax, problem: form.problem, width: 600) {
            FieldRow("Name", width: Self.labelWidth) {
                TextField("Warehouse name", text: $form.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Warehouse name")
            }
            FieldRow("Size", width: Self.labelWidth) {
                HStack(spacing: 8) {
                    Picker("Size", selection: $form.size) {
                        ForEach(SnowflakeWarehouseSize.allCases, id: \.self) { size in Text(size.title).tag(size) }
                    }
                    .labelsHidden().fixedSize()
                    Text(rate).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            FieldRow("Type", width: Self.labelWidth) {
                Picker("Type", selection: $form.type) {
                    ForEach(SnowflakeWarehouseType.allCases, id: \.self) { type in Text(type.title).tag(type) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            FieldRow("Auto-suspend", width: Self.labelWidth) {
                HStack(spacing: 6) {
                    Toggle("After", isOn: $form.suspends).toggleStyle(.checkbox)
                    TextField("Seconds", text: $form.autoSuspend).textFieldStyle(.roundedBorder).frame(width: 70).disabled(!form.suspends)
                        .accessibilityLabel("Auto-suspend seconds")
                    Text(form.suspends ? "seconds without queries" : "Never: it runs, and uses credits, until it's suspended")
                        .font(.db(11.5)).foregroundStyle(form.suspends ? Theme.textSecondary : Theme.warning)
                }
            }
            FieldRow("", width: Self.labelWidth) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Auto-resume: a query sent to it while it's suspended starts it", isOn: $form.autoResume).toggleStyle(.checkbox)
                    if form.isNew {
                        Toggle("Make it suspended (it uses no credits until it starts)", isOn: $form.initiallySuspended).toggleStyle(.checkbox)
                    }
                }
            }
            FieldRow("Clusters", width: Self.labelWidth) {
                HStack(spacing: 6) {
                    TextField("Fewest", text: $form.minClusters).textFieldStyle(.roundedBorder).frame(width: 44).accessibilityLabel("Fewest clusters")
                    Text("to").foregroundStyle(Theme.textSecondary)
                    TextField("Most", text: $form.maxClusters).textFieldStyle(.roundedBorder).frame(width: 44).accessibilityLabel("Most clusters")
                    if form.isMultiCluster {
                        Picker("Scaling policy", selection: $form.scalingPolicy) {
                            ForEach(SnowflakeWarehouseScalingPolicy.allCases, id: \.self) { policy in Text(policy.title).tag(policy) }
                        }
                        .labelsHidden().fixedSize()
                        .help("Standard starts another cluster as soon as queries queue; Economy only once there's enough to keep it busy")
                    } else {
                        Text("1 to 1 is a single cluster").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            FieldRow("Query acceleration", width: Self.labelWidth) {
                HStack(spacing: 6) {
                    Toggle("On, up to", isOn: $form.acceleration).toggleStyle(.checkbox)
                    TextField("Scale", text: $form.scaleFactor).textFieldStyle(.roundedBorder).frame(width: 44).disabled(!form.acceleration)
                        .accessibilityLabel("Query acceleration scale factor")
                    Text("times the warehouse's size (0 for no limit)").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            FieldRow("Statement timeout", width: Self.labelWidth) {
                timeout(isOn: $form.hasStatementTimeout, seconds: $form.statementTimeout, label: "Statement timeout seconds")
            }
            FieldRow("Queued timeout", width: Self.labelWidth) {
                timeout(isOn: $form.hasQueuedTimeout, seconds: $form.queuedTimeout, label: "Queued timeout seconds")
            }
            FieldRow("Resource monitor", width: Self.labelWidth) {
                TextField("Resource monitor", text: $form.resourceMonitor, prompt: Text("None")).textFieldStyle(.roundedBorder).font(.code(12))
                    .accessibilityLabel("Resource monitor")
            }
            FieldRow("Comment", width: Self.labelWidth) {
                TextField("Comment", text: $form.comment).textFieldStyle(.roundedBorder).accessibilityLabel("Comment")
            }
        }
    }

    private var subtitle: String {
        var text = form.isNew
            ? "A warehouse runs queries and uses credits while it's running. Review SQL… shows the CREATE WAREHOUSE before it runs."
            : "Review SQL… shows what changes before it runs."
        if let problem = form.readProblem { text += " Its timeouts couldn't be read (\(problem)): they show as the account's." }
        return text
    }

    private var rate: String {
        form.type == .standard
            ? "\(form.size.standardCreditsPerHour.formatted()) credit\(form.size.standardCreditsPerHour == 1 ? "" : "s") an hour while it runs"
            : "more credits an hour than a standard one of this size"
    }

    private func timeout(isOn: Binding<Bool>, seconds: Binding<String>, label: String) -> some View {
        HStack(spacing: 6) {
            Toggle("Its own:", isOn: isOn).toggleStyle(.checkbox)
            TextField("Seconds", text: seconds).textFieldStyle(.roundedBorder).frame(width: 70).disabled(!isOn.wrappedValue).accessibilityLabel(label)
            Text(isOn.wrappedValue ? "seconds" : "the account's").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
        }
    }
}

// MARK: - Resize

/// The Resize Warehouse form's state: the size to go to, and whether the statement waits for it.
@Observable
final class SnowflakeWarehouseResizeForm {
    let warehouse: SnowflakeWarehouse
    var size: SnowflakeWarehouseSize
    var waits = false

    init(_ warehouse: SnowflakeWarehouse) {
        self.warehouse = warehouse
        size = warehouse.size ?? .xSmall
    }

    var problem: String? { size == warehouse.size ? "Choose another size." : nil }

    var change: SnowflakeWarehouseChange { SnowflakeWarehouses.resize(warehouse, to: size, waitForCompletion: waits) }

    static func present(_ warehouse: SnowflakeWarehouse, connection: RelationalOpenConnection, over window: NSWindow?, onDone: @escaping () -> Void) {
        guard let runner = SnowflakeOpsChangeRunner(connection) else { return }
        let form = SnowflakeWarehouseResizeForm(warehouse)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak form] in
            guard let form, form.problem == nil else { return nil }
            let change = form.change
            return SnowflakeOpsReview.make(title: "Resize Warehouse",
                                           message: "\(warehouse.name) goes from \(warehouse.size?.title ?? warehouse.sizeText) to \(form.size.title).",
                                           action: "Resize Warehouse", statements: change.statements, credits: change.credits, notes: change.notes,
                                           on: connection) { _ in onDone() }
        }
        RelationalFormFlow.present("Resize Warehouse", over: window, flow: flow, form: form) {
            SnowflakeWarehouseResizeView(form: form, flow: flow, syntax: runner.changeSyntax)
        }
    }
}

struct SnowflakeWarehouseResizeView: View {
    @Bindable var form: SnowflakeWarehouseResizeForm
    let flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Resize \(form.warehouse.name)",
                            subtitle: "It's \(form.warehouse.size?.title ?? form.warehouse.sizeText) and \(form.warehouse.state.title.lowercased()) now. "
                                + "Each size up doubles what it uses an hour while it runs.",
                            flow: flow, syntax: syntax, problem: form.problem, width: 480) {
            FieldRow("Size", width: 80) {
                Picker("Size", selection: $form.size) {
                    ForEach(SnowflakeWarehouseSize.allCases, id: \.self) { size in
                        Text(size.title + (form.warehouse.type == .standard ? "  (\(size.standardCreditsPerHour.formatted()) an hour)" : "")).tag(size)
                    }
                }
                .labelsHidden().fixedSize()
            }
            if form.warehouse.state.isRunning {
                FieldRow("", width: 80) {
                    Toggle("Wait until the new size is ready", isOn: $form.waits).toggleStyle(.checkbox)
                        .help("WAIT_FOR_COMPLETION: the statement ends once the warehouse runs at its new size")
                }
            }
        }
    }
}
