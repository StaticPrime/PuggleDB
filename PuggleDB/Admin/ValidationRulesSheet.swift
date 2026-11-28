import AppKit
import PuggleDBKit
import SwiftUI

/// Validation Rules… on a collection: the validator its documents must pass (often a `$jsonSchema`), how strictly it's
/// applied and what happens to a document that fails. A starting schema can be made from the collection's documents,
/// and the rules can be checked against the documents already there before they're saved.
@MainActor
enum ValidationRulesSheet {
    /// `startingWith` puts a validator in the editor (a schema from the Schema Explorer), not yet saved.
    static func show(_ namespace: CollectionNamespace, connection: OpenConnection, app: AppModel, over window: NSWindow?,
                     startingWith validator: BSONDocument? = nil) {
        guard let session = connection.session else { return }
        let closer = SheetCloser()
        let options = connection.database(namespace.database)?.collections?.first { $0.name == namespace.collection }?.options ?? [:]
        let state = ValidationRulesState(namespace: namespace, connection: connection, session: session, rules: ValidationRules(options: options),
                                         app: app, closer: closer)
        if let validator {
            state.text = ShellSyntax.formatPretty(validator)
        }
        let host = NSHostingController(rootView: ValidationRulesView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Validation Rules"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 680, height: 620))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        state.refreshOptions()
    }
}

@MainActor
@Observable
final class ValidationRulesState {
    let namespace: CollectionNamespace
    let connection: OpenConnection
    let session: any MongoSession
    let app: AppModel
    let closer: SheetCloser
    private(set) var original: ValidationRules
    var text: String
    var level: ValidationRules.Level
    var action: ValidationRules.Action
    private(set) var checkResult: String?
    private(set) var failingCount: Int?
    private(set) var isWorking = false
    private(set) var problem: String?

    init(namespace: CollectionNamespace, connection: OpenConnection, session: any MongoSession, rules: ValidationRules, app: AppModel, closer: SheetCloser) {
        self.namespace = namespace
        self.connection = connection
        self.session = session
        self.app = app
        self.closer = closer
        original = rules
        text = rules.validator.isEmpty ? "" : ShellSyntax.formatPretty(rules.validator)
        level = rules.level
        action = rules.action
    }

    var isReadOnly: Bool { connection.isReadOnly }

    /// Reads the collection's options again, in case the tree's are stale.
    func refreshOptions() {
        let session = session
        let namespace = namespace
        Task {
            guard let info = try? await session.collections(in: namespace.database).first(where: { $0.name == namespace.collection }) else { return }
            let rules = ValidationRules(options: info.options)
            guard rules != original else { return }
            let untouched = text == (original.validator.isEmpty ? "" : ShellSyntax.formatPretty(original.validator))
            original = rules
            if untouched {
                text = rules.validator.isEmpty ? "" : ShellSyntax.formatPretty(rules.validator)
                level = rules.level
                action = rules.action
            }
        }
    }

    /// The rules as written, or why they don't read.
    func rules() -> Result<ValidationRules, Problem> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success(ValidationRules(validator: [:], level: level, action: action)) }
        do {
            return .success(ValidationRules(validator: try ShellSyntax.parseDocument(trimmed), level: level, action: action))
        } catch {
            return .failure("The validator isn’t a document in shell syntax: \(error.localizedDescription)")
        }
    }

    var hasChanges: Bool { rules().value != original }

    func useTemplate() {
        text = ShellSyntax.formatPretty(ValidationRules.template)
        checkResult = nil
    }

    /// A `$jsonSchema` from a sample of the collection's documents.
    func generate() {
        problem = nil
        isWorking = true
        let session = session
        let namespace = namespace
        Task {
            defer { isWorking = false }
            do {
                let documents = try await session.aggregate(namespace, pipeline: [["$sample": .document(["size": .int32(1000)])]], limit: 1000)
                guard !documents.isEmpty else {
                    problem = "The collection has no documents to make a schema from."
                    return
                }
                text = ShellSyntax.formatPretty(JSONSchemaGenerator.schema(for: documents))
                checkResult = "Made from \(documents.count.formatted()) of the collection’s documents. Check it before you save it."
                failingCount = nil
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    /// Counts the documents already in the collection that the rules would refuse.
    func check() {
        problem = nil
        guard case .success(let rules) = rules() else {
            if case .failure(let failure) = rules() { problem = failure.message }
            return
        }
        guard !rules.validator.isEmpty else {
            checkResult = "There are no rules to check."
            return
        }
        isWorking = true
        let session = session
        let namespace = namespace
        Task {
            defer { isWorking = false }
            do {
                async let failing = session.countDocumentsFailing(rules, in: namespace)
                async let total = session.count(of: namespace, spec: QuerySpec())
                let (failed, all) = try await (failing, total)
                failingCount = failed
                checkResult = failed == 0
                    ? "All \(all.formatted()) documents pass these rules."
                    : "\(failed.formatted()) of \(all.formatted()) documents don’t pass these rules."
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }

    /// Opens the documents that fail the rules in a collection tab.
    func showFailing() {
        guard case .success(let rules) = rules() else { return }
        let model = connection.workspace?.openCollection(namespace, in: connection)
        model?.query = QueryText(filter: ShellSyntax.format(.document(rules.failingFilter)))
        model?.run()
        closer.close()
    }

    func save(removing: Bool = false) {
        problem = nil
        let rules: ValidationRules
        if removing {
            rules = ValidationRules(validator: [:], level: .strict, action: .error)
        } else {
            switch self.rules() {
            case .success(let built): rules = built
            case .failure(let failure):
                problem = failure.message
                return
            }
        }
        isWorking = true
        let session = session
        let namespace = namespace
        let connection = connection
        Task {
            defer { isWorking = false }
            do {
                try await session.setValidationRules(rules, on: namespace)
                await connection.database(namespace.database)?.loadCollections()
                closer.close()
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }
}

private struct ValidationRulesView: View {
    @Bindable var state: ValidationRulesState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Validation Rules for \(state.namespace.collection)").font(.db(16, .bold))
                Spacer()
                if state.isWorking { ProgressView().controlSize(.small) }
            }
            Text("Documents written to the collection must match this query document. A $jsonSchema describes each field’s type and which fields are required.")
                .font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Use a Template") { state.useTemplate() }
                Button("Make a Schema from the Documents") { state.generate() }
                    .help("Describes the fields and types of up to 1,000 of the collection’s documents")
                Spacer()
                Button("Check the Documents") { state.check() }
                    .help("Count the collection’s documents that these rules would refuse")
            }
            .disabled(state.isWorking)
            CodeEditor(text: $state.text)
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                .overlay {
                    if state.text.isEmpty {
                        Text("The collection has no rules. Use a template, make a schema from its documents, or write a query document here.")
                            .font(.db(12))
                            .foregroundStyle(Theme.textTertiary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                            .allowsHitTesting(false)
                    }
                }
            if let result = state.checkResult {
                HStack(spacing: 8) {
                    Image(systemName: state.failingCount == 0 ? "checkmark.circle.fill" : "info.circle.fill")
                        .foregroundStyle(state.failingCount == 0 ? Theme.success : Theme.accent)
                    Text(result).font(.db(12))
                    if let failing = state.failingCount, failing > 0 {
                        Button("Show Them") { state.showFailing() }.buttonStyle(.link)
                    }
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Apply to").font(.db(12, .semibold))
                    Picker("Level", selection: $state.level) {
                        Text("Every write").tag(ValidationRules.Level.strict)
                        Text("Valid documents only").tag(ValidationRules.Level.moderate)
                        Text("Nothing (off)").tag(ValidationRules.Level.off)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Text(levelNote).font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
                GridRow {
                    Text("When one fails").font(.db(12, .semibold))
                    Picker("Action", selection: $state.action) {
                        Text("Refuse it").tag(ValidationRules.Action.error)
                        Text("Write it and log a warning").tag(ValidationRules.Action.warn)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
            if let problem = state.problem {
                Label(problem, systemImage: "xmark.octagon.fill").font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            HStack {
                Button("Remove the Rules") { state.save(removing: true) }
                    .disabled(state.original.validator.isEmpty || state.isReadOnly || state.isWorking)
                Spacer()
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Save") { state.save() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!state.hasChanges || state.isReadOnly || state.isWorking)
            }
        }
        .padding(18)
        .frame(minWidth: 600, minHeight: 520)
    }

    private var levelNote: String {
        switch state.level {
        case .strict: "Every insert and update is checked."
        case .moderate: "Inserts are checked, and updates to documents that already pass."
        case .off: "The rules are kept but nothing is checked."
        }
    }
}
