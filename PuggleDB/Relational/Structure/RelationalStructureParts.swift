import AppKit
import PuggleDBKit
import SwiftUI

/// What the structure area’s headers show about a connection (`RelationalToolHeader`).
final class RelationalStructureDisplay: RelationalConnectionDisplay {
    let connection: RelationalOpenConnection

    init(_ connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
}

/// The mark beside a row an edit adds, changes or drops; nothing for one it leaves alone.
struct RelationalStructureChangeMark: View {
    let change: RelationalStructureChange

    var body: some View {
        switch change {
        case .none:
            EmptyView()
        case .added:
            Image(systemName: "plus.circle.fill").foregroundStyle(Theme.success).help("Added: not applied yet").accessibilityLabel("Added, not applied yet")
        case .altered:
            Image(systemName: "pencil.circle.fill").foregroundStyle(Theme.accent).help("Changed: not applied yet")
                .accessibilityLabel("Changed, not applied yet")
        case .dropped:
            Image(systemName: "minus.circle.fill").foregroundStyle(Theme.danger).help("Dropped: not applied yet")
                .accessibilityLabel("Dropped, not applied yet")
        }
    }
}

/// A name in a structure table: code font, struck through when an edit drops it.
struct RelationalStructureName: View {
    let text: String
    var change: RelationalStructureChange = .none
    var isStrong = false

    var body: some View {
        Text(text)
            .font(.code(12, isStrong ? .semibold : .medium))
            .strikethrough(change == .dropped)
            .foregroundStyle(change == .dropped ? Theme.textTertiary : Theme.textPrimary)
    }
}

/// The bar that says edits are waiting: how many, the list of them (each can be taken back), Discard and Review
/// Changes….
struct RelationalPendingEditsBar: View {
    @Bindable var model: RelationalStructureModel
    @State private var showsList = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil.circle.fill").foregroundStyle(Theme.accent)
            Text(model.edits.count == 1 ? "1 change isn’t applied yet." : "\(model.edits.count) changes aren’t applied yet.")
                .font(.db(12)).foregroundStyle(Theme.textPrimary)
            Button(showsList ? "Hide Changes" : "Show Changes") { showsList.toggle() }
                .buttonStyle(.link)
                .font(.db(12))
                .popover(isPresented: $showsList, arrowEdge: .bottom) { list }
            Spacer()
            if model.isPlanning { ProgressView().controlSize(.small) }
            Button("Discard") { model.discardEdits() }
                .disabled(model.isPlanning)
                .help("Forget the changes")
            Button("Review Changes…") { model.reviewChanges() }
                .buttonStyle(.borderedProminent)
                .disabled(model.isPlanning || !model.canChange)
                .help("Show the SQL that makes the changes, then apply it")
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.accent.opacity(0.08))
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Changes Not Applied Yet").font(.db(12, .semibold))
            ForEach(Array(model.edits.enumerated()), id: \.offset) { place, edit in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(place + 1).").font(.db(11.5)).foregroundStyle(Theme.textTertiary).monospacedDigit()
                    Text(RelationalStructureWords.describe(edit, words: model.formWords)).font(.db(12)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    IconButton(symbol: "xmark.circle", help: "Take back this change", size: 20, iconSize: 11) { model.removeEdit(at: place) }
                }
            }
        }
        .padding(12)
        .frame(width: 420)
    }
}

/// A section of facts and the settings beside them, grouped: a title for each group, then its rows. Each setting is a
/// pop-up menu whose new choice goes through the review sheet.
struct RelationalStructureFactsList: View {
    let facts: [RelationalStructureFact]
    let settings: [RelationalStructureSetting]
    var canChange: Bool
    var change: (RelationalStructureSetting, String) -> Void

    var body: some View {
        let groups = groupOrder
        VStack(alignment: .leading, spacing: 18) {
            ForEach(groups, id: \.self) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text(group).font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(settings.filter { $0.group == group }) { setting in settingRow(setting) }
                        ForEach(facts.filter { $0.group == group }) { fact in factRow(fact) }
                    }
                    .padding(.leading, 2)
                }
            }
        }
    }

    /// The groups in the order they first appear, settings’ groups among facts’.
    private var groupOrder: [String] {
        var order: [String] = []
        for group in facts.map(\.group) + settings.map(\.group) where !order.contains(group) { order.append(group) }
        return order
    }

    private func factRow(_ fact: RelationalStructureFact) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(fact.title).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 170, alignment: .trailing)
            Text(fact.value).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .help(fact.help ?? "")
        .accessibilityElement(children: .combine)
    }

    private func settingRow(_ setting: RelationalStructureSetting) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(setting.title).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 170, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                Picker(setting.title, selection: Binding(get: { setting.current }, set: { change(setting, $0) })) {
                    ForEach(setting.choices) { choice in Text(choice.title).tag(choice.id) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(!canChange)
                .accessibilityLabel(setting.title)
                if let help = setting.help {
                    Text(help).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 460, alignment: .leading)
                }
            }
        }
    }
}

/// A short message where a section would show rows: a title and a sentence.
struct RelationalStructureEmpty: View {
    let title: String
    var message: String?

    var body: some View {
        VStack(spacing: 6) {
            Text(title).font(.db(13, .semibold)).foregroundStyle(Theme.textSecondary)
            if let message {
                Text(message).font(.db(12)).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center).frame(maxWidth: 380)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

/// A check mark in a table cell when `isOn`.
struct RelationalStructureCheck: View {
    let isOn: Bool
    var tint: Color = Theme.accent

    var body: some View {
        if isOn {
            Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(tint).accessibilityLabel("Yes")
        }
    }
}
