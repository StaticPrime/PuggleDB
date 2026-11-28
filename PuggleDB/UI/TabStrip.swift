import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// A tab in a window's tab strip.
protocol TabStripTab: AnyObject {
    var id: UUID { get }
    /// "orders"
    var title: String { get }
    /// What it's in: "shop · Pug Shop (local)".
    var subtitle: String { get }
}

/// A window's tabs, as the tab strip shows and changes them: a MongoDB window's (`WorkspaceModel`) or a PostgreSQL
/// window's (`PostgresWorkspaceModel`).
protocol TabStripModel: AnyObject, Sendable {
    associatedtype Tab: TabStripTab
    var tabs: [Tab] { get }
    var selectedTabID: UUID? { get set }
    /// The color of the connection the tab works on: its dot, and the selected tab's stripe. Nil when it has none.
    func connectionColor(of tab: Tab) -> ConnectionColor?
    func closeTab(_ id: UUID)
    func closeTabs(where shouldClose: (Tab) -> Bool)
    func moveTab(_ id: UUID, to index: Int)
}

/// The row of tabs: the tab's name, what it's in, and its connection's color. Tabs can be dragged to reorder them; a
/// tab closes from its button or ⌘W.
struct TabStrip<Model: TabStripModel>: View {
    let workspace: Model

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(workspace.tabs, id: \.id) { tab in
                        TabButton(tab: tab, workspace: workspace)
                            .id(tab.id)
                            .onDrag {
                                NSItemProvider(object: tab.id.uuidString as NSString)
                            }
                            .onDrop(of: [.text], delegate: TabDropDelegate(target: tab, workspace: workspace))
                    }
                }
            }
            .onChange(of: workspace.selectedTabID) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
            }
        }
        .frame(height: 36)
        .background(Theme.bar)
    }
}

private struct TabButton<Model: TabStripModel>: View {
    let tab: Model.Tab
    let workspace: Model
    @State private var hovering = false

    private var isSelected: Bool { workspace.selectedTabID == tab.id }
    private var color: ConnectionColor? { workspace.connectionColor(of: tab) }

    var body: some View {
        HStack(spacing: 7) {
            ColorDot(color: Theme.connectionColor(color), size: 8)
            VStack(alignment: .leading, spacing: 0) {
                Text(tab.title)
                    .font(.db(12, isSelected ? .semibold : .medium))
                    .foregroundStyle(Theme.textPrimary)
                Text(tab.subtitle)
                    .font(.db(10))
                    .foregroundStyle(Theme.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                workspace.closeTab(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(hovering ? Theme.hover : .clear))
            }
            .buttonStyle(.plain)
            .opacity(hovering || isSelected ? 1 : 0)
            .help("Close Tab (⌘W)")
            .accessibilityLabel("Close \(tab.title)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(minWidth: 130, maxWidth: 240, minHeight: 36, maxHeight: 36)
        .background(isSelected ? Theme.surface : (hovering ? Theme.hover : .clear))
        .overlay(alignment: .top) {
            if isSelected {
                Rectangle().fill(Theme.connectionColor(color) ?? Theme.accent).frame(height: 2)
            }
        }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.divider).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture { workspace.selectedTabID = tab.id }
        .onHover { hovering = $0 }
        .help("\(tab.title) — \(tab.subtitle)")
        .contextMenu {
            Button("Close Tab") { workspace.closeTab(tab.id) }
            Button("Close Other Tabs") {
                workspace.closeTabs { $0.id != tab.id }
            }
            Button("Close Tabs to the Right") {
                guard let index = workspace.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
                let ids = Set(workspace.tabs.suffix(from: index + 1).map(\.id))
                workspace.closeTabs { ids.contains($0.id) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

/// Dropping a dragged tab on another moves it there.
private struct TabDropDelegate<Model: TabStripModel>: DropDelegate {
    let target: Model.Tab
    let workspace: Model

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let workspace = workspace
        let targetID = target.id
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let id = UUID(uuidString: text) else { return }
            DispatchQueue.main.async {
                guard let index = workspace.tabs.firstIndex(where: { $0.id == targetID }), id != targetID else { return }
                let from = workspace.tabs.firstIndex { $0.id == id } ?? index
                workspace.moveTab(id, to: from < index ? index + 1 : index)
            }
        }
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
}
