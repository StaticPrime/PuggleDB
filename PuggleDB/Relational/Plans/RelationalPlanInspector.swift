import AppKit
import PuggleDBKit
import SwiftUI

/// The inspector's Plan pane (Plans area): everything about the operator chosen in the plan in front
/// (`RelationalPlansArea.frontDocument`), or about its statement when none is: what it does, and every property the
/// server gave, nested as it gave them, with a search over names and values (which also lists the other operators
/// that match) and Copy. In a comparison, the properties that differ from the matched operator's are marked ≠; in a
/// live plan, what the operator has done so far comes first.
struct RelationalPlanPropertiesPane: View {
    let workspace: RelationalWorkspaceModel

    var body: some View {
        let area = workspace.plans
        if let document = area.frontDocument, document.plan != nil {
            RelationalPlanProperties(document: document, comparison: area.frontComparison)
        } else {
            EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Plan",
                           message: "Show a plan to see what each of its operators does here, with every property the server gave it.")
        }
    }
}

/// A plan's chosen operator (or statement), with its properties.
struct RelationalPlanProperties: View {
    let document: RelationalPlanDocument
    let comparison: RelationalPlanComparisonModel?
    @State private var search = ""
    @State private var expanded: Set<String> = []

    /// One line of the property list.
    struct Line: Identifiable {
        let id: String
        let property: RelationalPlanProperty
        let depth: Int
        let isExpandable: Bool
        let isExpanded: Bool
        /// The value differs from the matched operator's, in a comparison.
        let differs: Bool
    }

    private var node: RelationalPlanNode? { document.selectedNode }

    /// The properties shown: the operator's, else the statement's.
    private var properties: [RelationalPlanProperty] {
        node?.properties ?? document.statement?.properties ?? []
    }

    private var differences: Set<String> {
        guard let comparison, comparison.focusedDocument === document else { return [] }
        return comparison.differences
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(12)
            HStack(spacing: 6) {
                RelationalSearchField(text: $search, placeholder: "Search Properties", width: 170)
                Spacer(minLength: 4)
                Button("Copy") { copy(lines) }
                    .controlSize(.small)
                    .help("Copy the properties shown, a line each")
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            Divider()
            let lines = self.lines
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let live = node.flatMap({ document.live?.operators[$0.id] }) {
                        liveRows(live)
                        Divider().padding(.vertical, 4)
                    }
                    if lines.isEmpty {
                        Text(search.isEmpty ? "No properties." : "No property matches “\(search)”.")
                            .font(.db(12))
                            .foregroundStyle(Theme.textTertiary)
                            .padding(12)
                    }
                    ForEach(lines) { line in
                        row(line)
                    }
                    if !search.isEmpty {
                        alsoIn
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Header

    @ViewBuilder private var header: some View {
        if let node {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: document.support?.iconName(of: node) ?? RelationalPlanText.symbol(node.operation))
                    .font(.system(size: 17))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.accent.opacity(0.13)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(node.operation)
                        .font(.db(14, .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let subtitle = RelationalPlanNodeText.subtitle(node) {
                        Text(subtitle).font(.code(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                    }
                    if let description = document.support?.operatorDescription(of: node) {
                        Text(description)
                            .font(.db(11.5))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(node.warnings.enumerated()), id: \.offset) { _, warning in
                        Label(warning.message, systemImage: RelationalPlanNodeText.hasCriticalWarning(node) && warning.kind == "NoJoinPredicate"
                              ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .font(.db(11.5))
                            .foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let comparison, comparison.focusedDocument === document {
                        Text(comparison.matchedNode == nil ? "No operator in the other plan matches this one."
                             : (differences.isEmpty ? "Its match in the other plan has the same properties."
                                : "Properties marked ≠ differ from its match in the other plan."))
                            .font(.db(11))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else if let statement = document.statement {
            VStack(alignment: .leading, spacing: 4) {
                Text(RelationalPlanText.title(of: statement))
                    .font(.db(14, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                if !statement.text.isEmpty {
                    Text(statement.text)
                        .font(.code(11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(8)
                        .textSelection(.enabled)
                }
                Text("Choose an operator in the diagram to see its properties.")
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    // MARK: Lines

    /// The property list as lines: expanded groups open (and, while searching, every group with a match), only what
    /// matches the search.
    private var lines: [Line] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let differing = differences
        var lines: [Line] = []
        func visit(_ properties: [RelationalPlanProperty], depth: Int, path: String) {
            for (offset, property) in properties.enumerated() {
                let id = path + "/" + String(offset) + ":" + property.name
                guard query.isEmpty || Self.matches(property, query) else { continue }
                let open = !property.children.isEmpty && (expanded.contains(id) || !query.isEmpty)
                lines.append(Line(id: id, property: property, depth: depth, isExpandable: !property.children.isEmpty, isExpanded: open,
                                  differs: depth == 0 && differing.contains(property.name)))
                if open { visit(property.children, depth: depth + 1, path: id) }
            }
        }
        visit(properties, depth: 0, path: "")
        return lines
    }

    /// Whether a property, or any under it, has the words in its name or value.
    static func matches(_ property: RelationalPlanProperty, _ query: String) -> Bool {
        property.name.lowercased().contains(query) || property.value.lowercased().contains(query) || property.children.contains { matches($0, query) }
    }

    private func row(_ line: Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Color.clear.frame(width: CGFloat(line.depth) * 12, height: 1)
            if line.isExpandable {
                Button {
                    if expanded.contains(line.id) { expanded.remove(line.id) } else { expanded.insert(line.id) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .rotationEffect(.degrees(line.isExpanded ? 90 : 0))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(line.isExpanded ? "Collapse \(line.property.name)" : "Expand \(line.property.name)")
            } else {
                Color.clear.frame(width: 12, height: 1)
            }
            if line.differs {
                Text("≠")
                    .font(.db(11.5, .bold))
                    .foregroundStyle(Theme.warning)
                    .help(otherValue(of: line.property.name).map { "In the other plan: " + $0 } ?? "The other plan’s operator doesn’t have it.")
                    .accessibilityLabel("Differs")
            }
            Text(line.property.name)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .frame(minWidth: 90, maxWidth: 165, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(line.property.value)
                .font(.code(11))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 2.5)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy Value") { copyString(line.property.value) }
                .disabled(line.property.value.isEmpty)
            Button("Copy Name and Value") { copy([line]) }
        }
    }

    /// The matched operator's value of a top-level property, in a comparison.
    private func otherValue(of name: String) -> String? {
        comparison?.matchedNode?.properties.first { $0.name == name }.map { $0.value.isEmpty ? "(a group)" : $0.value }
    }

    /// What live statistics read of the chosen operator.
    @ViewBuilder private func liveRows(_ live: RelationalLiveOperator) -> some View {
        let state = switch live.state {
        case .notStarted: "Not started"
        case .running: "Running"
        case .finished: "Finished"
        }
        liveRow("Live", state)
        liveRow("Rows so far", RelationalPlanText.rows(live.actualRows))
        if let fraction = live.fraction { liveRow("Of the estimate", "\(Int((fraction * 100).rounded()))%") }
        if let elapsed = live.elapsedMs { liveRow("Its own time", RelationalPlanText.milliseconds(elapsed)) }
    }

    private func liveRow(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(name).font(.db(11.5, .medium)).foregroundStyle(Theme.success).frame(minWidth: 96, maxWidth: 150, alignment: .leading)
            Text(value).font(.code(11)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 2.5)
    }

    /// The other operators whose properties hold the search's words, to choose one.
    @ViewBuilder private var alsoIn: some View {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let others = (document.statement?.nodes ?? []).filter { $0.id != node?.id && ($0.properties.contains { Self.matches($0, query) }
            || $0.operation.lowercased().contains(query)) }
        if !query.isEmpty, !others.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(others.count == 1 ? "Also in 1 other operator" : "Also in \(others.count) other operators")
                    .font(.db(11, .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.top, 10)
                ForEach(others.prefix(40), id: \.id) { other in
                    Button {
                        document.selectedNodeID = other.id
                    } label: {
                        Text(other.operation + (RelationalPlanNodeText.subtitle(other).map { " · " + $0 } ?? ""))
                            .font(.db(11.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.link)
                    .help("Choose this operator")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    // MARK: Copy

    private func copy(_ lines: [Line]) {
        var text: [String] = []
        if lines.count == self.lines.count {
            if let node {
                text.append(node.operation + (RelationalPlanNodeText.subtitle(node).map { " · " + $0 } ?? ""))
            } else if let statement = document.statement {
                text.append(RelationalPlanText.title(of: statement))
            }
        }
        for line in lines {
            let indent = String(repeating: "  ", count: line.depth)
            text.append(indent + line.property.name + (line.property.value.isEmpty ? "" : ": " + line.property.value))
        }
        copyString(text.joined(separator: "\n"))
    }

    private func copyString(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
