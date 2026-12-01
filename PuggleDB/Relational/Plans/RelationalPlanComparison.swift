import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Two plans compared (Query ▸ Compare Plans…): a statement of each, matched by their shapes through the kind's part
/// (`RelationalPlanSupport.compare`), so operators that do the same work in both are colored alike, region by region.
/// Choosing an operator on one side chooses its match on the other, and the inspector marks the properties that differ
/// between the two (≠). Each side is a document of its own, a copy of the plan it shows.
@Observable
final class RelationalPlanComparisonModel {
    /// One side of the comparison.
    enum Side: Hashable {
        case left
        case right
    }

    let left: RelationalPlanDocument
    let right: RelationalPlanDocument
    /// The regions that match, in the order they were found.
    private(set) var matches: [RelationalPlanMatch] = []
    /// Objects of the same name in different databases count as the same (a test copy and the real one).
    var ignoresDatabase = true {
        didSet { compare() }
    }
    /// The plans side by side, rather than one above the other.
    var isSideBySide = false
    /// The side whose operator was chosen last: the inspector shows its properties.
    private(set) var focused: Side = .left
    @ObservationIgnored private var seen = Seen()
    @ObservationIgnored private var following = false

    /// What the comparison last saw of its sides, to tell the person's choices from its own.
    private struct Seen: Equatable {
        var left: Int?
        var right: Int?
        var leftStatement = -1
        var rightStatement = -1
        var leftPlan: RelationalPlan?
        var rightPlan: RelationalPlan?
    }

    init(left: RelationalPlanDocument, right: RelationalPlanDocument) {
        self.left = left
        self.right = right
        compare()
        following = true
        follow()
    }

    /// The document of the side chosen last.
    var focusedDocument: RelationalPlanDocument { focused == .left ? left : right }

    /// The other side's document.
    func document(_ side: Side) -> RelationalPlanDocument { side == .left ? left : right }

    /// Matches the chosen statements again, coloring both sides.
    func compare() {
        guard let support = left.support ?? right.support, let leftStatement = left.statement, let rightStatement = right.statement else {
            matches = []
            left.matchGroups = [:]
            right.matchGroups = [:]
            return
        }
        matches = support.compare(leftStatement, rightStatement, ignoringDatabase: ignoresDatabase)
        var leftGroups: [Int: Int] = [:]
        var rightGroups: [Int: Int] = [:]
        for match in matches {
            for id in match.left where leftGroups[id] == nil { leftGroups[id] = match.group }
            for id in match.right where rightGroups[id] == nil { rightGroups[id] = match.group }
        }
        left.matchGroups = leftGroups
        right.matchGroups = rightGroups
        remember()
    }

    /// The operator on the other side that matches one on this side: the one at its place in its region (the
    /// statements' own nodes match each other); nil when it's in no region.
    func match(of id: Int, on side: Side) -> Int? {
        if id == RelationalPlanLayout.statementNodeID { return id }
        for match in matches {
            let mine = side == .left ? match.left : match.right
            let theirs = side == .left ? match.right : match.left
            if let position = mine.firstIndex(of: id), theirs.indices.contains(position) { return theirs[position] }
        }
        return nil
    }

    /// The properties of the focused side's chosen operator whose values differ from its match's; empty when it has
    /// no match.
    var differences: Set<String> {
        let document = focusedDocument
        let other = self.document(focused == .left ? .right : .left)
        guard let support = left.support ?? right.support, let node = document.selectedNode, let id = match(of: node.id, on: focused),
              let theirs = other.statement?.nodes.first(where: { $0.id == id }) else { return [] }
        return focused == .left ? support.differences(between: node, and: theirs) : support.differences(between: theirs, and: node)
    }

    /// The matched operator of the focused side's chosen one, on the other side.
    var matchedNode: RelationalPlanNode? {
        let other = document(focused == .left ? .right : .left)
        guard let node = focusedDocument.selectedNode, let id = match(of: node.id, on: focused) else { return nil }
        return other.statement?.nodes.first { $0.id == id }
    }

    /// Changes the side to show first and second.
    func focus(_ side: Side) {
        focused = side
    }

    // MARK: Following the sides

    private func follow() {
        guard following else { return }
        withObservationTracking {
            _ = left.selectedNodeID
            _ = right.selectedNodeID
            _ = left.statementIndex
            _ = right.statementIndex
            _ = left.plan
            _ = right.plan
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.following else { return }
                self.sidesChanged()
                self.follow()
            }
        }
    }

    /// A side's statement or plan changed (match again), or its chosen operator did (choose its match on the other
    /// side).
    func sidesChanged() {
        if left.statementIndex != seen.leftStatement || right.statementIndex != seen.rightStatement || left.plan != seen.leftPlan
            || right.plan != seen.rightPlan {
            compare()
        }
        if left.selectedNodeID != seen.left {
            focused = .left
            right.selectedNodeID = left.selectedNodeID.flatMap { match(of: $0, on: .left) }
        } else if right.selectedNodeID != seen.right {
            focused = .right
            left.selectedNodeID = right.selectedNodeID.flatMap { match(of: $0, on: .right) }
        }
        remember()
    }

    private func remember() {
        seen = Seen(left: left.selectedNodeID, right: right.selectedNodeID, leftStatement: left.statementIndex, rightStatement: right.statementIndex,
                    leftPlan: left.plan, rightPlan: right.plan)
    }

    /// Stops following the sides: the tab is closing.
    func stop() {
        following = false
        left.stop()
        right.stop()
    }
}

/// A comparison of two plans in a tab of its own (Plans area).
@Observable
final class RelationalPlanComparisonTabModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let comparison: RelationalPlanComparisonModel

    init(connection: RelationalOpenConnection, comparison: RelationalPlanComparisonModel) {
        self.connection = connection
        self.comparison = comparison
    }

    var tabArea: RelationalTabArea { .plans }

    var tabTitle: String { "Plan Comparison" }

    var tabSymbol: String { "rectangle.split.2x1" }

    func close() {
        comparison.stop()
    }

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalPlanComparisonView(comparison: comparison, app: app))
    }
}

/// A comparison's tab: the two plans' diagrams, one above the other or side by side, each with its statement chooser,
/// and the options above them.
struct RelationalPlanComparisonView: View {
    @Bindable var comparison: RelationalPlanComparisonModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.split.2x1").foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text(summary)
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Toggle("Ignore Database Names", isOn: $comparison.ignoresDatabase)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help("Count tables of the same name in different databases as the same, as when a test copy is compared with the real one")
                Picker("Layout", selection: $comparison.isSideBySide) {
                    Image(systemName: "rectangle.split.1x2").help("One above the other").tag(false)
                    Image(systemName: "rectangle.split.2x1").help("Side by side").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Layout")
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(Theme.bar)
            Divider()
            if comparison.isSideBySide {
                HSplitView {
                    side(.left)
                    side(.right)
                }
            } else {
                VSplitView {
                    side(.left)
                    side(.right)
                }
            }
        }
        .background(Theme.surface)
    }

    /// What the comparison found, in a sentence.
    private var summary: String {
        switch comparison.matches.count {
        case 0: "The plans share no region of the same shape: they do the work differently throughout."
        case 1: "1 region does the same work in both plans and is colored alike; uncolored operators differ."
        default: "\(comparison.matches.count) regions do the same work in both plans, each colored alike; uncolored operators differ."
        }
    }

    private func side(_ side: RelationalPlanComparisonModel.Side) -> some View {
        let document = comparison.document(side)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(side == .left ? "First" : "Second")
                    .font(.db(10.5, .semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.accent.opacity(comparison.focused == side ? 0.2 : 0.1)))
                Text(document.title)
                    .font(.db(12, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let plan = document.plan, plan.statements.count > 1 {
                    Picker("Statement", selection: Binding(get: { document.statementIndex }, set: { document.choose(statement: $0) })) {
                        ForEach(Array(plan.statements.enumerated()), id: \.offset) { index, statement in
                            Text(RelationalPlanText.title(of: statement)).tag(index)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)
                }
                Spacer(minLength: 6)
                if let cost = document.statement?.estimatedCost {
                    Text("Estimated cost " + RelationalPlanNodeText.number(cost))
                        .font(.db(11))
                        .monospacedDigit()
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Theme.bar)
            .contentShape(Rectangle())
            .onTapGesture { comparison.focus(side) }
            Divider()
            RelationalPlanDiagramView(document: document) {
                comparison.focus(side)
                document.connection?.workspace?.inspector.show(RelationalPlansArea.propertiesPaneID)
            }
        }
        .frame(minWidth: 240, minHeight: 160)
    }
}
