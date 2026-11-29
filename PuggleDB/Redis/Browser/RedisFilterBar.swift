import AppKit
import PuggleDBKit
import SwiftUI

/// The Browser's filter bar. Filtering key names: the type filter (colored dots; module types only when the server has
/// them) and the pattern field: a glob pattern, or a name without wildcards, which is looked up exactly; Return
/// applies it, Esc clears it, and its menu has the recent patterns of this database. When the server has search, a
/// Key Name / Values switch: searching values picks an index and runs a query, its keys paging into the same list.
struct RedisFilterBar: View {
    @Bindable var model: RedisBrowserModel

    var body: some View {
        HStack(spacing: 8) {
            if model.offersSearch {
                Picker("Find keys by", selection: Binding(get: { model.searchMode }, set: { model.setSearchMode($0) })) {
                    Text("Key Name").tag(RedisBrowserModel.SearchMode.keyName)
                    Text("Values").tag(RedisBrowserModel.SearchMode.values)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Filter keys by their names, or find them by their values with a search index")
            }
            if model.searchMode == .keyName {
                typeFilter
                RedisPatternField(text: $model.patternText, placeholder: "Filter by key name or pattern (user:*, session:[0-9]*)",
                                 recents: model.recentPatterns, recentsTitle: "Recent Patterns", accessibilityLabel: "Key name or pattern",
                                 submit: { model.applyPattern() }, clearRecents: { model.clearRecents() })
                    .frame(minWidth: 160)
                    .help("A pattern: * matches anything, ? one character, [abc] one of them, \\ makes the next character plain, and \\xHH is a byte. "
                          + "A name without wildcards is looked up exactly. Return applies it; Esc clears it.")
            } else {
                valuesControls
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(Theme.bar)
    }

    // MARK: Filtering names

    private var typeFilter: some View {
        Picker("Type", selection: Binding(get: { model.filter.type?.rawValue ?? "" },
                                          set: { model.setTypeFilter($0.isEmpty ? nil : RedisKeyType(rawValue: $0)) })) {
            Label {
                Text("All Types")
            } icon: {
                Image(systemName: "circle.dashed")
            }
            .tag("")
            Divider()
            ForEach(filterTypes, id: \.rawValue) { type in
                Label {
                    Text(type.displayName)
                } icon: {
                    Image(nsImage: RedisTypeStyle.dot(type))
                }
                .tag(type.rawValue)
            }
        }
        .labelsHidden()
        .fixedSize()
        .help("Show only keys of one type")
        .accessibilityLabel("Key type")
    }

    private var filterTypes: [RedisKeyType] {
        var types = RedisTypeStyle.filterTypes(for: model.connection.capabilities, hasArrays: model.hasArrays)
        if let current = model.filter.type, !types.contains(current) { types.append(current) }
        return types
    }

    // MARK: Searching values

    @ViewBuilder private var valuesControls: some View {
        if let reason = model.searchUnavailableReason {
            Image(systemName: "info.circle").foregroundStyle(Theme.textSecondary).accessibilityHidden(true)
            Text(reason).font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(2)
            Spacer()
        } else {
            Picker("Index", selection: Binding(get: { model.selectedIndex ?? "" }, set: { if !$0.isEmpty { model.chooseIndex($0) } })) {
                if model.selectedIndex == nil { Text("Choose an Index").tag("") }
                ForEach(model.indexes ?? [], id: \.self) { name in
                    Text(name.isEmpty ? "(empty name)" : name).tag(name)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 200)
            .disabled(model.isLoadingIndexes || (model.indexes ?? []).isEmpty)
            .help(model.indexError ?? "The search index to find keys with")
            .accessibilityLabel("Search index")
            IconButton(symbol: "arrow.clockwise", help: "List the Indexes Again", size: 24, iconSize: 11, isDisabled: model.isLoadingIndexes) {
                model.loadIndexes()
            }
            if (model.indexes ?? []).isEmpty, !model.isLoadingIndexes {
                Text(model.indexError ?? "This server has no search indexes yet.")
                    .font(.db(12))
                    .foregroundStyle(model.indexError == nil ? Theme.textSecondary : Theme.danger)
                    .lineLimit(1)
            }
            RedisPatternField(text: $model.queryText, placeholder: "Search the values of keys (an empty query finds them all)", recents: model.recentQueries,
                             recentsTitle: "Recent Queries", accessibilityLabel: "Search query", submit: { model.applyQuery() },
                             clearRecents: { model.clearRecents() })
                .frame(minWidth: 140)
                .disabled(model.selectedIndex == nil)
                .help("A query in the search syntax: words, @field:value, @num:[1 10], @tag:{a|b}. Return runs it.")
            Button("Create Index…") { model.openSearchForIndexes() }
                .controlSize(.small)
                .help("Opens Search, where indexes are made")
        }
    }
}

/// An AppKit search field for SwiftUI: Return hands its text over, Esc (or its × button) clears it and hands that
/// over, and its menu lists recent entries (with Clear Recents).
struct RedisPatternField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let recents: [String]
    let recentsTitle: String
    let accessibilityLabel: String
    let submit: () -> Void
    let clearRecents: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.sendsWholeSearchString = true
        field.sendsSearchStringImmediately = false
        field.maximumRecents = 0
        field.font = Theme.codeFont(12)
        field.placeholderString = placeholder
        field.target = context.coordinator
        field.action = #selector(Coordinator.submitted(_:))
        field.delegate = context.coordinator
        field.setAccessibilityLabel(accessibilityLabel)
        field.controlSize = .regular
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text, field.currentEditor() == nil { field.stringValue = text }
        if context.coordinator.shownRecents != recents {
            context.coordinator.shownRecents = recents
            field.searchMenuTemplate = context.coordinator.menu()
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: RedisPatternField
        var shownRecents: [String]?

        init(_ parent: RedisPatternField) {
            self.parent = parent
        }

        @objc func submitted(_ sender: NSSearchField) {
            parent.text = sender.stringValue
            parent.submit()
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        /// Esc clears the field and hands that over (the filter goes).
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)), let field = control as? NSSearchField else { return false }
            field.stringValue = ""
            parent.text = ""
            parent.submit()
            return true
        }

        /// The field's menu: the recent entries, each applied when chosen, and Clear Recents.
        func menu() -> NSMenu {
            let menu = NSMenu(title: parent.recentsTitle)
            let title = NSMenuItem(title: parent.recentsTitle, action: nil, keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(title)
            if parent.recents.isEmpty {
                let none = NSMenuItem(title: "None Yet", action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
                return menu
            }
            for recent in parent.recents {
                let item = NSMenuItem(title: recent, action: #selector(choose(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = recent
                item.indentationLevel = 1
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let clear = NSMenuItem(title: "Clear " + parent.recentsTitle, action: #selector(clear(_:)), keyEquivalent: "")
            clear.target = self
            menu.addItem(clear)
            return menu
        }

        @objc private func choose(_ sender: NSMenuItem) {
            guard let recent = sender.representedObject as? String else { return }
            parent.text = recent
            parent.submit()
        }

        @objc private func clear(_ sender: NSMenuItem) {
            parent.clearRecents()
        }
    }
}
