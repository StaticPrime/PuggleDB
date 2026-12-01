import AppKit
import PuggleDBKit
import SwiftUI

/// The diagram tab: where it is and its commands (zoom, Zoom to Fit, Arrange Again, Copy as Image, Refresh) in the
/// header, the diagram, and how many tables and relationships it has below.
struct RelationalDiagramView: View {
    @Bindable var model: RelationalDiagramModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database,
                                 item: model.schema.map { (symbol: "folder", name: $0) }, tool: "Diagram") {
                IconButton(symbol: "minus.magnifyingglass", help: "Zoom Out", size: 24, iconSize: 12, isDisabled: model.layout == nil) { model.zoomOut() }
                Text("\(Int((model.zoom * 100).rounded()))%").font(.db(11.5)).foregroundStyle(Theme.textSecondary).monospacedDigit().frame(width: 40)
                    .accessibilityLabel("Zoom \(Int((model.zoom * 100).rounded())) percent")
                IconButton(symbol: "plus.magnifyingglass", help: "Zoom In", size: 24, iconSize: 12, isDisabled: model.layout == nil) { model.zoomIn() }
                IconButton(symbol: "arrow.up.left.and.down.right.magnifyingglass", help: "Zoom to Fit", size: 24, iconSize: 12, isDisabled: model.layout == nil) {
                    model.zoomToFit()
                }
                BarDivider()
                BarButton(title: "Arrange Again", symbol: "rectangle.3.group", help: "Lay the tables out again", isDisabled: model.layout == nil) {
                    model.arrangeAgain()
                }
                BarButton(title: "Copy as Image", symbol: "photo.on.rectangle", help: "Copy the diagram as an image", isDisabled: model.layout == nil) {
                    model.copyImage()
                }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read the diagram again") { model.load() }
            }
            Divider()
            content
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                if let data = model.data {
                    Text("\(data.tables.count) \(data.tables.count == 1 ? "table" : "tables") · \(data.relationships.count) "
                        + (data.relationships.count == 1 ? "relationship" : "relationships"))
                }
                Spacer()
                if let selected = model.selectedTable {
                    Text(selected.displayName + " · double-click or press Return to open its structure").lineLimit(1)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { if model.data == nil, !model.isLoading { model.load() } }
    }

    @ViewBuilder private var content: some View {
        if let data = model.data, let layout = model.layout {
            if data.tables.isEmpty {
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Tables",
                               message: model.schema.map { "The schema “\($0)” has no tables to draw." } ?? "The database has no tables to draw.")
            } else {
                RelationalDiagramCanvas(model: model, data: data, layout: layout)
            }
        } else if let error = model.error {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "The diagram couldn’t be read.", message: error, buttonTitle: "Try Again") { model.load() }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading the tables and their foreign keys…").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The diagram in a scroll view that zooms (pinch, the zoom buttons and menu items, ⌘+ and ⌘− while it has the
/// keyboard) and follows the model’s selection and zoom.
struct RelationalDiagramCanvas: NSViewRepresentable {
    let model: RelationalDiagramModel
    let data: RelationalDiagramData
    let layout: RelationalDiagramLayout

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.allowsMagnification = true
        scroll.minMagnification = RelationalDiagramModel.zoomRange.lowerBound
        scroll.maxMagnification = RelationalDiagramModel.zoomRange.upperBound
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.canvasNS
        scroll.clipsToBounds = true
        let canvas = RelationalDiagramCanvasView(frame: NSRect(origin: .zero, size: layout.size))
        canvas.model = model
        scroll.documentView = canvas
        model.canvas = canvas
        context.coordinator.observe(scroll, model: model)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let canvas = scroll.documentView as? RelationalDiagramCanvasView else { return }
        canvas.model = model
        model.canvas = canvas
        canvas.show(data, layout: layout, selected: model.selectedTable)
        if abs(scroll.magnification - model.zoom) > 0.001 {
            let visible = scroll.contentView.bounds
            scroll.setMagnification(model.zoom, centeredAt: NSPoint(x: visible.midX, y: visible.midY))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Keeps the model’s zoom in step with a pinch.
    final class Coordinator: NSObject {
        private weak var model: RelationalDiagramModel?

        func observe(_ scroll: NSScrollView, model: RelationalDiagramModel) {
            self.model = model
            NotificationCenter.default.addObserver(self, selector: #selector(magnified(_:)), name: NSScrollView.didEndLiveMagnifyNotification, object: scroll)
        }

        @objc private func magnified(_ notification: Notification) {
            guard let scroll = notification.object as? NSScrollView else { return }
            model?.zoom = scroll.magnification
        }
    }
}

/// Draws a diagram, and lets the person pick a table (click, Tab, arrow keys), move it (drag, or ⌥ with an arrow
/// key), open its structure (double-click, Return) and use its menu (Open Structure, Open Rows, Show DDL). Each table is
/// an accessibility element that opens its structure when pressed.
final class RelationalDiagramCanvasView: NSView {
    weak var model: RelationalDiagramModel?
    private(set) var data: RelationalDiagramData?
    private(set) var layout: RelationalDiagramLayout?
    private(set) var selected: RelationalObjectRef?
    /// The table being dragged, and where in it the drag began.
    private var dragging: (table: RelationalObjectRef, offset: CGPoint)?
    private var tableElements: [NSAccessibilityElement] = []

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Shows a diagram as laid out, with a table picked.
    func show(_ data: RelationalDiagramData, layout: RelationalDiagramLayout, selected: RelationalObjectRef?) {
        let changed = self.data != data || self.layout != layout || self.selected != selected
        self.data = data
        if dragging == nil { self.layout = layout }
        self.selected = selected
        if frame.size != layout.size { setFrameSize(layout.size) }
        if changed {
            tableElements = []
            needsDisplay = true
        }
    }

    /// The part of the diagram the scroll view shows, in the diagram’s size (for zooming to fit).
    var visibleSize: CGSize {
        guard let scroll = enclosingScrollView else { return bounds.size }
        return CGSize(width: scroll.contentSize.width, height: scroll.contentSize.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let data, let layout else {
            Theme.canvasNS.setFill()
            dirtyRect.fill()
            return
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            RelationalDiagramDrawing.draw(data, layout: layout, selected: selected, in: dirtyRect)
        }
    }

    /// The table under a point, the one drawn last when they overlap.
    func table(at point: CGPoint) -> RelationalObjectRef? {
        guard let data, let layout else { return nil }
        return data.tables.reversed().first { layout.frames[$0.ref]?.contains(point) == true }?.ref
    }

    // MARK: The mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let hit = table(at: point)
        model?.selectedTable = hit
        selected = hit
        needsDisplay = true
        if event.clickCount == 2, let hit {
            model?.openStructure(hit)
            return
        }
        if let hit, let frame = layout?.frames[hit] {
            dragging = (hit, CGPoint(x: point.x - frame.minX, y: point.y - frame.minY))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragging else { return }
        let point = convert(event.locationInWindow, from: nil)
        layout?.move(dragging.table, to: CGPoint(x: point.x - dragging.offset.x, y: point.y - dragging.offset.y))
        if let size = layout?.size, size != frame.size { setFrameSize(size) }
        autoscroll(with: event)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let dragging else { return }
        self.dragging = nil
        if let origin = layout?.frames[dragging.table]?.origin { model?.move(dragging.table, to: origin) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = table(at: point) else {
            let menu = NSMenu()
            menu.addItem(item("Arrange Again", #selector(arrangeClicked(_:)), nil))
            menu.addItem(item("Copy as Image", #selector(copyClicked(_:)), nil))
            return menu
        }
        model?.selectedTable = hit
        selected = hit
        needsDisplay = true
        let menu = NSMenu()
        menu.addItem(item("Open Structure", #selector(openStructureClicked(_:)), hit))
        menu.addItem(item("Open Rows", #selector(openRowsClicked(_:)), hit))
        menu.addItem(item("Show DDL", #selector(showDDLClicked(_:)), hit))
        menu.addItem(.separator())
        menu.addItem(item("Copy as Image", #selector(copyClicked(_:)), nil))
        return menu
    }

    private func item(_ title: String, _ action: Selector, _ table: RelationalObjectRef?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = table.map { $0 as Any }
        return item
    }

    @objc private func openStructureClicked(_ sender: NSMenuItem) {
        if let table = sender.representedObject as? RelationalObjectRef { model?.openStructure(table) }
    }

    @objc private func openRowsClicked(_ sender: NSMenuItem) {
        if let table = sender.representedObject as? RelationalObjectRef { model?.openRows(table) }
    }

    @objc private func showDDLClicked(_ sender: NSMenuItem) {
        if let table = sender.representedObject as? RelationalObjectRef { model?.showDDL(table) }
    }

    @objc private func arrangeClicked(_ sender: Any?) { model?.arrangeAgain() }

    @objc private func copyClicked(_ sender: Any?) { model?.copyImage() }

    // MARK: The keyboard

    /// The tables in reading order: by column, then down each column.
    private var readingOrder: [RelationalObjectRef] {
        guard let layout else { return [] }
        return layout.frames.sorted { lhs, rhs in
            abs(lhs.value.minX - rhs.value.minX) > 1 ? lhs.value.minX < rhs.value.minX : lhs.value.minY < rhs.value.minY
        }.map(\.key)
    }

    override func keyDown(with event: NSEvent) {
        let order = readingOrder
        guard !order.isEmpty else { return super.keyDown(with: event) }
        let current = selected.flatMap { order.firstIndex(of: $0) }
        let key = event.specialKey
        let isArrow = [NSEvent.SpecialKey.leftArrow, .rightArrow, .upArrow, .downArrow].contains { $0 == key }
        if isArrow, event.modifierFlags.contains(.option) {
            // ⌥ and an arrow key moves the picked table, as dragging does.
            guard let selected, let frame = layout?.frames[selected] else { return }
            let step: CGFloat = 12
            var origin = frame.origin
            switch key {
            case .leftArrow?: origin.x -= step
            case .rightArrow?: origin.x += step
            case .upArrow?: origin.y -= step
            default: origin.y += step
            }
            model?.move(selected, to: origin)
            return
        }
        switch key {
        case .tab?, .rightArrow?, .downArrow?:
            pick(order[current.map { ($0 + 1) % order.count } ?? 0])
        case .backTab?, .leftArrow?, .upArrow?:
            pick(order[current.map { ($0 - 1 + order.count) % order.count } ?? order.count - 1])
        case .carriageReturn?, .enter?:
            if let selected { model?.openStructure(selected) }
        default:
            super.keyDown(with: event)
        }
    }

    /// ⌘+ (or ⌘=) and ⌘− zoom while the diagram has the keyboard.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.shift) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers {
        case "+", "=":
            model?.zoomIn()
            return true
        case "-":
            model?.zoomOut()
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    private func pick(_ table: RelationalObjectRef) {
        model?.selectedTable = table
        selected = table
        needsDisplay = true
        if let frame = layout?.frames[table] { scrollToVisible(frame.insetBy(dx: -20, dy: -20)) }
        if let element = accessibilityChildren()?.compactMap({ $0 as? NSAccessibilityElement }).first(where: { $0.accessibilityLabel()?.hasPrefix(table.displayName) == true }) {
            NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        guard let data else { return "Diagram" }
        return "Diagram of \(data.schema.map { "the schema \($0) in " } ?? "")\(data.database): \(data.tables.count) tables"
    }

    override func accessibilityChildren() -> [Any]? {
        guard let data, let layout else { return [] }
        if tableElements.count != data.tables.count {
            tableElements = data.tables.compactMap { table in
                guard let frame = layout.frames[table.ref] else { return nil }
                let pointing = data.relationships.filter { $0.from == table.ref }.map(\.to.displayName)
                let element = RelationalDiagramTableElement(table: table.ref, canvas: self)
                element.setAccessibilityRole(.button)
                element.setAccessibilityLabel("\(table.ref.displayName), \(table.columns.count) columns"
                    + (pointing.isEmpty ? "" : ", points to " + pointing.joined(separator: ", ")))
                element.setAccessibilityFrameInParentSpace(frame)
                element.setAccessibilityParent(self)
                return element
            }
        }
        return tableElements
    }

    /// Opens a table’s structure (its accessibility element was pressed).
    func open(_ table: RelationalObjectRef) {
        model?.openStructure(table)
    }
}

/// A diagram’s table as an accessibility element: pressing it opens the table’s structure. AppKit asks it on the main
/// thread.
nonisolated final class RelationalDiagramTableElement: NSAccessibilityElement {
    let table: RelationalObjectRef
    weak var canvas: RelationalDiagramCanvasView?

    init(table: RelationalObjectRef, canvas: RelationalDiagramCanvasView) {
        self.table = table
        self.canvas = canvas
        super.init()
    }

    override func accessibilityPerformPress() -> Bool {
        let (canvas, table) = (canvas, table)
        MainActor.assumeIsolated {
            canvas?.open(table)
        }
        return true
    }
}
