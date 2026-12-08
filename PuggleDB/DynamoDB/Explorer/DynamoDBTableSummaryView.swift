import PuggleDBKit
import SwiftUI

/// The pane under the DynamoDB explorer: the table (or index) selected alone, summed up from its description: its keys,
/// status, approximate items and size, billing, indexes, stream, deletion protection and table class; an index's keys,
/// projection and status. Nothing shows while anything else (or several rows) is selected. DynamoDB updates its counts
/// about every six hours, so they're marked approximate.
struct DynamoDBTableSummaryView: View {
    let workspace: DynamoDBWorkspaceModel

    var body: some View {
        if workspace.treeSelections.isEmpty, let selection = workspace.treeSelection, let table = selection.table,
           let connection = workspace.connection(selection.connectionID) {
            VStack(alignment: .leading, spacing: 0) {
                Divider()
                content(connection: connection, table: table, index: selection.index)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .background(Theme.bar)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("dynamoDBTableSummary")
        }
    }

    @ViewBuilder
    private func content(connection: DynamoDBOpenConnection, table: String, index: String?) -> some View {
        if let facts = connection.facts(of: table) {
            if let index, let found = facts.index(index) {
                indexSummary(found)
            } else {
                tableSummary(facts)
            }
        } else if let error = connection.describeErrors[table] {
            Text(error)
                .font(.db(11))
                .foregroundStyle(Theme.danger)
                .lineLimit(4)
                .textSelection(.enabled)
        } else {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Reading “\(table)”…")
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func tableSummary(_ facts: DynamoDBTableFacts) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            title(facts.name, symbol: "tablecells")
            row("Status", DynamoDBTableFacts.statusWords(facts.status))
            if let key = facts.partitionKey { row("Partition key", key.words) }
            if let key = facts.sortKey { row("Sort key", key.words) }
            row("Items", DynamoDBTableFacts.approximateCount(facts.itemCount))
            row("Size", DynamoDBTableFacts.approximateSize(facts.sizeBytes))
            row("Capacity", facts.billingWords)
            row("Indexes", indexWords(facts))
            row("Stream", DynamoDBTableFacts.streamWords(facts.streamViewType))
            row("Deletion protection", facts.deletionProtection ? "On" : "Off")
            row("Table class", facts.tableClassWords)
        }
    }

    private func indexSummary(_ index: DynamoDBTableFacts.Index) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            title(index.name, symbol: "list.bullet.indent")
            row("Kind", index.isGlobal ? "Global secondary index" : "Local secondary index")
            if index.isGlobal { row("Status", index.isBackfilling ? "Backfilling" : DynamoDBTableFacts.statusWords(index.status)) }
            if let key = index.partitionKey { row("Partition key", key.words) }
            if let key = index.sortKey { row("Sort key", key.words) }
            row("Projection", DynamoDBTableFacts.projectionWords(index))
            row("Items", DynamoDBTableFacts.approximateCount(index.itemCount))
            row("Size", DynamoDBTableFacts.approximateSize(index.sizeBytes))
        }
    }

    private func indexWords(_ facts: DynamoDBTableFacts) -> String {
        let globals = facts.indexes.filter(\.isGlobal).count
        let locals = facts.indexes.count - globals
        var parts: [String] = []
        if globals > 0 { parts.append("\(globals) global") }
        if locals > 0 { parts.append("\(locals) local") }
        return parts.isEmpty ? "None" : parts.joined(separator: ", ")
    }

    private func title(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.db(12, .semibold))
            .foregroundStyle(Theme.textPrimary)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.bottom, 2)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(name)
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 92, alignment: .leading)
            Text(value)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.db(11))
        .accessibilityElement(children: .combine)
    }
}
