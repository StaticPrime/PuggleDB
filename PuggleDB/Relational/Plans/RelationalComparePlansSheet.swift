import AppKit
import Observation
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// What Query ▸ Compare Plans… asks: two plans, each one that's open (a plan tab's or a console's), a plan file, or a
/// plan the server keeps (Query Store's), and whether objects of the same name in different databases count as the
/// same. Compare opens the comparison in a tab of its own.
@Observable
final class RelationalComparePlansModel {
    /// Where a side's plan comes from.
    enum Source: Hashable {
        case open
        case file
        case stored
    }

    /// One side's choice.
    @Observable
    final class Choice {
        var source: Source
        /// The open plan chosen, by its place in `documents`.
        var documentIndex: Int?
        var fileURL: URL?
        /// The database whose kept plans are listed, the query chosen there, and its plan.
        var database: String {
            get { chosenDatabase.text }
            set { chosenDatabase = ScalarName(newValue) }
        }
        /// `database` by its name's scalars, for its picker: of two names that differ only in how an accent is written,
        /// each is a choice, and choosing the other is a change.
        var chosenDatabase: ScalarName
        var search = ""
        var queries: [RelationalStoredQuery] = []
        var queryID: Int?
        var plans: [RelationalStoredPlan] = []
        var planID: Int?
        var isLoading = false
        var problem: String?

        init(source: Source, documentIndex: Int?, database: String) {
            self.source = source
            self.documentIndex = documentIndex
            chosenDatabase = ScalarName(database)
        }
    }

    let connection: RelationalOpenConnection
    /// The plans open in the window.
    let documents: [RelationalPlanDocument]
    let first: Choice
    let second: Choice
    var ignoresDatabase = true
    var isComparing = false
    var problem: String?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored var compareChosen: (RelationalPlanDocument, RelationalPlanDocument, Bool) -> Void = { _, _, _ in }
    /// The sheet's window, for the open panel.
    @ObservationIgnored weak var window: NSWindow?

    init(connection: RelationalOpenConnection, documents: [RelationalPlanDocument], startingWith document: RelationalPlanDocument?, database: String) {
        self.connection = connection
        self.documents = documents
        let firstIndex = document.flatMap { chosen in documents.firstIndex { $0 === chosen } } ?? (documents.isEmpty ? nil : 0)
        let secondIndex = documents.indices.first { $0 != firstIndex }
        first = Choice(source: documents.isEmpty ? .file : .open, documentIndex: firstIndex, database: database)
        second = Choice(source: secondIndex == nil ? .file : .open, documentIndex: secondIndex, database: database)
    }

    var support: (any RelationalPlanSupport)? { connection.planSupport }

    /// The databases whose kept plans can be listed.
    var databases: [String] {
        (connection.databases ?? []).filter { !$0.isSystem || $0.name == "master" }.map(\.name)
    }

    /// Whether a side has a plan chosen.
    func isReady(_ choice: Choice) -> Bool {
        switch choice.source {
        case .open: choice.documentIndex.map(documents.indices.contains) ?? false
        case .file: choice.fileURL != nil
        case .stored: choice.planID != nil
        }
    }

    // MARK: Choosing

    /// Chooses a plan file for a side.
    func chooseFile(for choice: Choice) {
        guard let support else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = RelationalWindowController.planFileTypes(support)
        panel.allowsMultipleSelection = false
        panel.message = "Choose a \(support.planFileKind) file to compare."
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            choice.fileURL = url
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Lists the queries whose plans the side's database keeps (those matching its search).
    func findQueries(for choice: Choice) {
        guard let support, let session = connection.session else { return }
        choice.isLoading = true
        choice.problem = nil
        let database = choice.database
        let text = choice.search
        Task {
            do {
                let queries = try await support.storedQueries(matching: text, in: database, session: session)
                choice.queries = queries
                choice.queryID = nil
                choice.plans = []
                choice.planID = nil
                if queries.isEmpty {
                    choice.problem = "\(support.storedPlansName ?? "The server") keeps no plans in “\(database)”" + (text.isEmpty ? "." : " for queries holding “\(text)”.")
                }
            } catch {
                choice.problem = error.localizedDescription
            }
            choice.isLoading = false
        }
    }

    /// Lists the plans kept for the side's chosen query.
    func findPlans(for choice: Choice) {
        guard let support, let session = connection.session, let query = choice.queryID else { return }
        choice.isLoading = true
        choice.problem = nil
        let database = choice.database
        Task {
            do {
                let plans = try await support.storedPlans(of: query, in: database, session: session)
                choice.plans = plans
                choice.planID = plans.last?.id
            } catch {
                choice.problem = error.localizedDescription
            }
            choice.isLoading = false
        }
    }

    // MARK: Comparing

    /// Reads both plans and opens their comparison; says what went wrong otherwise.
    func compare() {
        guard isReady(first), isReady(second) else { return }
        isComparing = true
        problem = nil
        Task {
            do {
                let left = try await document(for: first)
                let right = try await document(for: second)
                isComparing = false
                compareChosen(left, right, ignoresDatabase)
                close()
            } catch {
                isComparing = false
                problem = error.localizedDescription
            }
        }
    }

    /// A side's plan, as a document of its own.
    private func document(for choice: Choice) async throws -> RelationalPlanDocument {
        guard let support else { throw RelationalPlanProblem("This connection’s server doesn’t show plans.") }
        switch choice.source {
        case .open:
            guard let index = choice.documentIndex, documents.indices.contains(index), let plan = documents[index].plan else {
                throw RelationalPlanProblem("The chosen plan isn’t open any more.")
            }
            let original = documents[index]
            let copy = RelationalPlanDocument(title: original.title, plan: plan, rolledBack: original.rolledBack, support: original.support ?? support,
                                              connection: connection, database: original.database)
            copy.choose(statement: original.statementIndex)
            return copy
        case .file:
            guard let url = choice.fileURL else { throw RelationalPlanProblem("Choose a plan file first.") }
            let plan = try await RelationalPlanDocument.read(url, support: support)
            let document = RelationalPlanDocument(title: url.lastPathComponent, plan: plan, support: support, connection: connection)
            document.fileURL = url
            return document
        case .stored:
            guard let id = choice.planID, let session = connection.session else { throw RelationalPlanProblem("Choose a plan first.") }
            let plan = try await support.storedPlan(id, in: choice.database, session: session)
            return RelationalPlanDocument(title: "\(support.storedPlansName ?? "Kept") Plan \(id)", plan: plan, support: support, connection: connection,
                                          database: choice.database)
        }
    }
}

/// A plan that can't be compared, in a sentence.
nonisolated struct RelationalPlanProblem: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

/// The Compare Plans sheet: the two sides' choices side by side, the database option, Cancel and Compare.
struct RelationalComparePlansSheet: View {
    @Bindable var model: RelationalComparePlansModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Compare Plans")
                .font(.db(17, .semibold))
            Text("Choose two plans. Their operators are matched by the plans’ shapes: those that do the same work are colored alike in both, and the inspector marks the properties that differ.")
                .font(.db(12.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 18) {
                RelationalComparePlanChoiceView(model: model, choice: model.first, title: "First Plan")
                Divider()
                RelationalComparePlanChoiceView(model: model, choice: model.second, title: "Second Plan")
            }
            Toggle("Count tables of the same name in different databases as the same", isOn: $model.ignoresDatabase)
                .toggleStyle(.checkbox)
                .font(.db(12.5))
            if let problem = model.problem {
                Label(problem, systemImage: "xmark.octagon.fill")
                    .font(.db(12))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.isComparing { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { model.close() }
                    .keyboardShortcut(.cancelAction)
                Button("Compare") { model.compare() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.isReady(model.first) || !model.isReady(model.second) || model.isComparing)
            }
        }
        .padding(20)
        .frame(width: 780)
    }
}

/// One side's choice: an open plan, a file, or a kept plan.
struct RelationalComparePlanChoiceView: View {
    let model: RelationalComparePlansModel
    @Bindable var choice: RelationalComparePlansModel.Choice
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.db(13, .semibold))
            Picker(title, selection: $choice.source) {
                Text("A plan that’s open").tag(RelationalComparePlansModel.Source.open)
                Text("A plan file").tag(RelationalComparePlansModel.Source.file)
                if let stored = model.support?.storedPlansName {
                    Text("A plan in \(stored)").tag(RelationalComparePlansModel.Source.stored)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            switch choice.source {
            case .open:
                if model.documents.isEmpty {
                    Text("No plan is open in this window.").font(.db(12)).foregroundStyle(Theme.textTertiary)
                } else {
                    Picker("Plan", selection: $choice.documentIndex) {
                        ForEach(Array(model.documents.enumerated()), id: \.offset) { index, document in
                            Text(document.title + (document.statement.map { " · " + RelationalPlanText.title(of: $0) } ?? "")).tag(Optional(index))
                        }
                    }
                    .labelsHidden()
                }
            case .file:
                HStack(spacing: 8) {
                    Button("Choose File…") { model.chooseFile(for: choice) }
                    Text(choice.fileURL?.lastPathComponent ?? "No file chosen")
                        .font(.db(12))
                        .foregroundStyle(choice.fileURL == nil ? Theme.textTertiary : Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            case .stored:
                stored
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var stored: some View {
        HStack(spacing: 6) {
            Picker("Database", selection: $choice.chosenDatabase) {
                ForEach(model.databases, id: \.scalarName) { Text($0).tag($0.scalarName) }
            }
            .frame(maxWidth: 170)
            RelationalSearchField(text: $choice.search, placeholder: "Query text", width: 130)
                .onSubmit { model.findQueries(for: choice) }
            Button("Find") { model.findQueries(for: choice) }
                .disabled(choice.isLoading)
        }
        List(choice.queries, selection: $choice.queryID) { query in
            VStack(alignment: .leading, spacing: 1) {
                Text("Query \(query.id) · \(query.planCount == 1 ? "1 plan" : "\(query.planCount) plans")")
                    .font(.db(11.5, .semibold))
                Text(query.text).font(.code(10.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .tag(query.id)
        }
        .frame(height: 120)
        .onChange(of: choice.queryID) { _, _ in model.findPlans(for: choice) }
        if !choice.plans.isEmpty {
            Picker("Plan", selection: $choice.planID) {
                ForEach(choice.plans) { plan in
                    Text("Plan \(plan.id)" + (plan.isForced ? " · forced" : "") + (plan.isParallel ? " · parallel" : "")
                         + (plan.lastRun.map { " · last ran " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "")).tag(Optional(plan.id))
                }
            }
        }
        if choice.isLoading { ProgressView().controlSize(.small) }
        if let problem = choice.problem {
            Text(problem).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
