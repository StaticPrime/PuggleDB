import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The plan diagram in a SwiftUI view: a scroll view that zooms (pinch, ⌘-scroll, the zoom buttons) around the
/// canvas that draws the chosen statement's operators.
struct RelationalPlanDiagramView: NSViewRepresentable {
    let document: RelationalPlanDocument
    /// Called when an operator is double-clicked, or Return or Space is pressed on it: its properties show.
    var onActivate: (() -> Void)?

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.allowsMagnification = true
        scroll.minMagnification = RelationalPlanCanvas.zoomRange.lowerBound
        scroll.maxMagnification = RelationalPlanCanvas.zoomRange.upperBound
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.surfaceNS
        scroll.clipsToBounds = true
        let canvas = RelationalPlanCanvas(document: document)
        canvas.onActivate = onActivate
        scroll.documentView = canvas
        canvas.start()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let canvas = scroll.documentView as? RelationalPlanCanvas else { return }
        canvas.onActivate = onActivate
        if canvas.document !== document {
            canvas.document = document
            canvas.start()
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        (scroll.documentView as? RelationalPlanCanvas)?.stop()
    }
}

/// Draws one statement's plan as a diagram that reads right to left (`RelationalPlanLayout`): each operator's icon (an
/// SF Symbol) with its name, what it reads and its share of the cost under it, and in an actual or live plan its time
/// and rows found of those expected; arrows from each input to the operator it feeds, as wide as the rows they carry
/// (dashed while live rows flow, solid once their operator is done); badges for warnings and parallelism; compared
/// regions in their colors. Only what's in view is drawn, so a plan of a thousand operators scrolls smoothly.
///
/// Click an operator to choose it (the inspector shows its properties), double-click or press Return to show the
/// inspector; the arrow keys move along the plan (← to what an operator feeds, → to its first input, ↑ ↓ up and down
/// its column), Escape chooses the statement. Each operator is an accessibility element that VoiceOver can press.
final class RelationalPlanCanvas: NSView, NSViewToolTipOwner, RelationalPlanDiagramHandle {
    /// How far the diagram zooms out and in.
    static let zoomRange: ClosedRange<CGFloat> = 0.2...3

    var document: RelationalPlanDocument
    var onActivate: (() -> Void)?
    private var layout: RelationalPlanLayout?
    /// The statement drawn, and its operators by ID.
    private var statement: RelationalPlanStatement?
    private var nodes: [Int: RelationalPlanNode] = [:]
    private var following = false
    private var tips: [NSView.ToolTipTag: Tip] = [:]
    private var elements: [RelationalPlanNodeElement] = []
    private var dashPhase: CGFloat = 0
    private var dashTimer: Timer?
    private var symbols: [String: NSImage] = [:]

    /// What a tooltip is about.
    private enum Tip {
        case node(Int)
        case edge(Int)
    }

    init(document: RelationalPlanDocument) {
        self.document = document
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Plan diagram")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override var acceptsFirstResponder: Bool { true }

    // MARK: Following the document

    /// Draws the document's plan, and follows it from now on.
    func start() {
        document.diagram = self
        update()
        guard !following else { return }
        following = true
        follow()
    }

    /// Stops following and animating: the view is going away.
    func stop() {
        following = false
        dashTimer?.invalidate()
        dashTimer = nil
    }

    private func follow() {
        guard following else { return }
        withObservationTracking {
            _ = document.plan
            _ = document.statementIndex
            _ = document.selectedNodeID
            _ = document.live
            _ = document.matchGroups
            _ = document.zoom
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.following else { return }
                self.update()
                self.follow()
            }
        }
    }

    /// Lays out the statement again when its shape changed, then redraws, zooms as the document says, and keeps the
    /// chosen operator in view.
    func update() {
        let statement = document.statement
        let lines = document.isActual ? 5 : 3
        let shape = RelationalPlanLayout.shape(of: statement?.root) + [lines]
        let previousSelection = selectionShown
        self.statement = statement
        nodes = Dictionary((statement?.nodes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if layout?.shape != shape || layout == nil {
            let layout = RelationalPlanLayout(statement: statement, lines: lines)
            self.layout = layout
            setFrameSize(NSSize(width: layout.size.width, height: layout.size.height))
            rebuildTips()
            rebuildElements()
        } else {
            refreshElementLabels()
        }
        if let scroll = enclosingScrollView, abs(scroll.magnification - document.zoom) > 0.001 {
            scroll.magnification = min(max(document.zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        }
        if selectionShown != previousSelection, let id = document.selectedNodeID, let node = layout?.node(id) {
            scrollToVisible(node.frame.insetBy(dx: -24, dy: -24))
        }
        updateDashTimer()
        needsDisplay = true
    }

    private var selectionShown: Int? { document.selectedNodeID }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.settle() }
    }

    /// Once the diagram is in a window: a plan wider than the view is zoomed out to fit its width the first time it
    /// shows (no further than 70%, so it stays readable), and the chosen operator is scrolled into view.
    private func settle() {
        guard let scroll = enclosingScrollView, let layout else { return }
        if !document.hasFitted {
            document.hasFitted = true
            let fit = scroll.contentSize.width / max(layout.size.width, 1)
            if fit < 1, document.zoom == 1 {
                document.zoom = max(fit, 0.7)
                scroll.magnification = document.zoom
            }
        }
        if let id = document.selectedNodeID, let node = layout.node(id) {
            scrollToVisible(node.frame.insetBy(dx: -24, dy: -24))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        symbols = [:]
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        Theme.surfaceNS.setFill()
        dirtyRect.fill()
        guard let layout else { return }
        for edge in layout.edges where bounds(of: edge).intersects(dirtyRect) {
            draw(edge)
        }
        for node in layout.nodes where node.frame.insetBy(dx: -10, dy: -10).intersects(dirtyRect) {
            draw(node)
        }
    }

    private func bounds(of edge: RelationalPlanLayout.Edge) -> CGRect {
        let xs = edge.points.map(\.x)
        let ys = edge.points.map(\.y)
        return CGRect(x: (xs.min() ?? 0) - 10, y: (ys.min() ?? 0) - 10, width: (xs.max() ?? 0) - (xs.min() ?? 0) + 20,
                      height: (ys.max() ?? 0) - (ys.min() ?? 0) + 20)
    }

    private func draw(_ edge: RelationalPlanLayout.Edge) {
        guard let child = nodes[edge.from], let end = edge.points.last, edge.points.count >= 2 else { return }
        let live = document.live?.operators[edge.from]
        let width = RelationalPlanNodeText.arrowWidth(rows: RelationalPlanNodeText.arrowRows(child, live: live))
        let involved = document.selectedNodeID == edge.from || document.selectedNodeID == edge.to
        var color = involved ? Theme.accentNS : Theme.textTertiaryNS.withAlphaComponent(0.75)
        let head = max(7, width + 4)
        let path = NSBezierPath()
        path.move(to: edge.points[0])
        for point in edge.points.dropFirst().dropLast() { path.line(to: point) }
        path.line(to: CGPoint(x: end.x + head - 1, y: end.y))
        path.lineWidth = width
        path.lineJoinStyle = .round
        if document.live != nil {
            switch live?.state {
            case .running?:
                path.setLineDash([7, 4], count: 2, phase: -dashPhase)
            case .notStarted?, nil:
                path.setLineDash([2, 4], count: 2, phase: 0)
                color = color.withAlphaComponent(0.4)
            case .finished?:
                break
            }
        }
        color.setStroke()
        path.stroke()
        let arrow = NSBezierPath()
        let half = max(4.5, width * 0.8 + 2)
        arrow.move(to: end)
        arrow.line(to: CGPoint(x: end.x + head, y: end.y - half))
        arrow.line(to: CGPoint(x: end.x + head, y: end.y + half))
        arrow.close()
        color.setFill()
        arrow.fill()
    }

    private func draw(_ place: RelationalPlanLayout.Node) {
        let isStatement = place.id == RelationalPlanLayout.statementNodeID
        let node = nodes[place.id]
        let selected = document.selectedNodeID == place.id
        let focused = selected && window?.firstResponder === self
        let highlight = place.frame.insetBy(dx: -6, dy: -5)
        if let group = document.matchGroups[place.id] {
            let color = Self.groupColor(group)
            let shape = NSBezierPath(roundedRect: highlight, xRadius: 9, yRadius: 9)
            color.withAlphaComponent(0.16).setFill()
            shape.fill()
            color.withAlphaComponent(0.6).setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
        if selected {
            let shape = NSBezierPath(roundedRect: highlight, xRadius: 9, yRadius: 9)
            Theme.accentNS.withAlphaComponent(focused ? 0.2 : 0.12).setFill()
            shape.fill()
            Theme.accentNS.withAlphaComponent(focused ? 1 : 0.8).setStroke()
            shape.lineWidth = focused ? 2.25 : 1.75
            shape.stroke()
        }
        let tile = NSBezierPath(roundedRect: place.iconFrame, xRadius: 10, yRadius: 10)
        let tint = isStatement ? Theme.textSecondaryNS : Theme.accentNS
        tint.withAlphaComponent(isStatement ? 0.12 : 0.13).setFill()
        tile.fill()
        tint.withAlphaComponent(0.35).setStroke()
        tile.lineWidth = 1
        tile.stroke()
        if let image = symbol(iconName(of: place.id), color: tint, size: 19) {
            let size = image.size
            let rect = CGRect(x: place.iconFrame.midX - size.width / 2, y: place.iconFrame.midY - size.height / 2, width: size.width, height: size.height)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        if let node {
            if !node.warnings.isEmpty {
                let critical = RelationalPlanNodeText.hasCriticalWarning(node)
                badge(critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill", color: critical ? Theme.dangerNS : Self.warningNS,
                      at: CGPoint(x: place.iconFrame.maxX - 2, y: place.iconFrame.minY + 2))
            }
            if node.isParallel {
                badge("arrow.left.arrow.right.circle.fill", color: Theme.accentNS, at: CGPoint(x: place.iconFrame.maxX - 2, y: place.iconFrame.maxY - 2))
            }
        }
        var y = place.iconFrame.maxY + 5
        for line in lines(of: place.id) where !line.text.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [.font: line.font, .foregroundColor: line.color, .paragraphStyle: Self.centered]
            (line.text as NSString).draw(with: CGRect(x: place.frame.minX, y: y, width: place.frame.width, height: RelationalPlanLayout.lineHeight),
                                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
            y += RelationalPlanLayout.lineHeight
        }
        if let live = document.live, !isStatement {
            let progress = live.operators[place.id]
            let track = CGRect(x: place.frame.midX - 45, y: place.frame.maxY - 2, width: 90, height: 3)
            Theme.dividerNS.setFill()
            NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
            let share = progress?.state == .finished ? 1 : min(max(progress?.fraction ?? 0, 0), 1)
            if share > 0 {
                (progress?.state == .finished ? Self.successNS : Theme.accentNS).setFill()
                NSBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: max(3, track.width * share), height: track.height),
                             xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
    }

    /// A line of text under an icon.
    private struct Line {
        var text: String
        var font: NSFont
        var color: NSColor
    }

    /// What's written under a node's icon: its name, what it reads, its cost; then, measured, its time and rows found.
    private func lines(of id: Int) -> [Line] {
        let regular = NSFont.systemFont(ofSize: 10.5)
        if id == RelationalPlanLayout.statementNodeID {
            let count = document.plan?.statements.count ?? 1
            let kind = statement?.kind.isEmpty == false ? statement?.kind ?? "" : "Statement"
            var lines = [Line(text: kind, font: .systemFont(ofSize: 11, weight: .semibold), color: Theme.textPrimaryNS),
                         Line(text: "Statement \(statement?.id ?? 1)", font: regular, color: Theme.textSecondaryNS)]
            if count > 1, let share = statement?.costShare {
                lines.append(Line(text: "\(Int((share * 100).rounded()))% of the batch", font: regular, color: Theme.textTertiaryNS))
            }
            return lines
        }
        guard let node = nodes[id] else { return [] }
        let share = RelationalPlanNodeText.costShare(node, of: statement?.root?.estimatedCost ?? statement?.estimatedCost)
        var lines = [
            Line(text: RelationalPlanNodeText.title(node), font: .systemFont(ofSize: 11, weight: .semibold), color: Theme.textPrimaryNS),
            Line(text: RelationalPlanNodeText.subtitle(node) ?? "", font: regular, color: Theme.textSecondaryNS),
            Line(text: RelationalPlanNodeText.cost(share), font: (share ?? 0) >= 0.25 ? .systemFont(ofSize: 10.5, weight: .semibold) : regular,
                 color: (share ?? 0) >= 0.25 ? Self.warningNS : Theme.textTertiaryNS),
        ]
        if document.isActual {
            let live = document.live?.operators[id]
            let time = document.live != nil && (live == nil || live?.state == .notStarted) ? "Not started" : RelationalPlanNodeText.time(node, live: live)
            lines.append(Line(text: time ?? "", font: regular, color: document.live != nil && time == "Not started" ? Theme.textTertiaryNS : Theme.textSecondaryNS))
            let misestimated = live == nil && RelationalPlanNodeText.isMisestimated(node)
            lines.append(Line(text: RelationalPlanNodeText.actualOfEstimated(node, live: live) ?? "", font: regular,
                              color: misestimated ? Self.warningNS : Theme.textSecondaryNS))
        }
        return lines
    }

    private func iconName(of id: Int) -> String {
        if id == RelationalPlanLayout.statementNodeID { return Self.statementIcon(statement?.kind ?? "") }
        guard let node = nodes[id] else { return "gearshape" }
        return document.support?.iconName(of: node) ?? RelationalPlanText.symbol(node.operation)
    }

    /// The statement's own node's icon, by what kind of statement it is.
    static func statementIcon(_ kind: String) -> String {
        switch kind.uppercased() {
        case "SELECT", "SELECT INTO": "doc.text.magnifyingglass"
        case "INSERT", "UPDATE", "DELETE", "MERGE", "BULK INSERT": "square.and.pencil"
        case "COND", "IF": "arrow.triangle.branch"
        default: "chevron.left.forwardslash.chevron.right"
        }
    }

    private func badge(_ name: String, color: NSColor, at center: CGPoint) {
        let rect = CGRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)
        Theme.surfaceNS.setFill()
        NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
        guard let image = symbol(name, color: color, size: 12) else { return }
        let size = image.size
        image.draw(in: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height), from: .zero,
                   operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// An SF Symbol in a color, at a size, kept for the next time (until the appearance changes).
    private func symbol(_ name: String, color: NSColor, size: CGFloat) -> NSImage? {
        let resolved = color.usingColorSpace(.sRGB) ?? color
        let key = "\(name)|\(size)|\(resolved.redComponent),\(resolved.greenComponent),\(resolved.blueComponent),\(resolved.alphaComponent)"
        if let image = symbols[key] { return image }
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular).applying(NSImage.SymbolConfiguration(paletteColors: [resolved]))
        let image = (NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil))?
            .withSymbolConfiguration(configuration)
        symbols[key] = image
        return image
    }

    private static let centered: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    static let warningNS = Theme.dynamicNS(light: 0xA05A00, dark: 0xF6C26B)
    static let successNS = Theme.dynamicNS(light: 0x188038, dark: 0x81C995)

    /// The colors compared regions are drawn in, one per group, round again after the last.
    static func groupColor(_ group: Int) -> NSColor {
        let palette: [(UInt32, UInt32)] = [(0x2F7FD8, 0x5EA3F0), (0x2E9E58, 0x5BC383), (0xE07B1F, 0xF5A25B), (0x8E4EC6, 0xBF7AF0), (0xD6409F, 0xF279C2),
                                           (0x12A594, 0x2DD4BF), (0xD9443D, 0xF2766F), (0xB38B00, 0xE6C34D), (0x5B5BD6, 0x8D8DF2), (0x9A6B3E, 0xC99A6B)]
        let pair = palette[((group % palette.count) + palette.count) % palette.count]
        return Theme.dynamicNS(light: pair.0, dark: pair.1)
    }

    // MARK: Live arrows

    private func updateDashTimer() {
        let animates = document.live?.isWatching == true && document.live?.state == .running
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animates, dashTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.dashPhase = (self.dashPhase + 1.5).truncatingRemainder(dividingBy: 11)
                    self.setNeedsDisplay(self.visibleRect)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            dashTimer = timer
        } else if !animates {
            dashTimer?.invalidate()
            dashTimer = nil
        }
    }

    // MARK: Choosing

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let hit = layout?.node(at: point)
        document.selectedNodeID = hit?.id
        if event.clickCount == 2, hit != nil { onActivate?() }
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let layout else { return super.keyDown(with: event) }
        let current = document.selectedNodeID.flatMap { layout.node($0) }
        switch event.specialKey {
        case .leftArrow?:
            select(current?.parent ?? RelationalPlanLayout.statementNodeID)
        case .rightArrow?:
            select(current?.children.first ?? layout.nodes.first?.children.first ?? RelationalPlanLayout.statementNodeID)
        case .upArrow?, .downArrow?:
            guard let current else { return select(RelationalPlanLayout.statementNodeID) }
            let column = layout.nodes.filter { $0.depth == current.depth }.sorted { $0.frame.minY < $1.frame.minY }
            guard let position = column.firstIndex(where: { $0.id == current.id }) else { return }
            let next = event.specialKey == .upArrow ? position - 1 : position + 1
            if column.indices.contains(next) { select(column[next].id) } else { NSSound.beep() }
        case .carriageReturn?, .enter?:
            if document.selectedNodeID != nil { onActivate?() }
        default:
            switch event.charactersIgnoringModifiers {
            case " ": if document.selectedNodeID != nil { onActivate?() }
            case "\u{1B}": select(RelationalPlanLayout.statementNodeID)
            case "+", "=": zoomIn()
            case "-": zoomOut()
            default: super.keyDown(with: event)
            }
        }
    }

    override func cancelOperation(_ sender: Any?) {
        select(RelationalPlanLayout.statementNodeID)
    }

    private func select(_ id: Int) {
        document.selectedNodeID = id
        if let node = layout?.node(id) { scrollToVisible(node.frame.insetBy(dx: -24, dy: -24)) }
        needsDisplay = true
    }

    // MARK: Zooming

    func zoomIn() { setZoom(document.zoom * 1.25) }

    func zoomOut() { setZoom(document.zoom / 1.25) }

    func zoomToActualSize() { setZoom(1) }

    func zoomToFit() {
        guard let scroll = enclosingScrollView else { return }
        scroll.magnify(toFit: bounds)
        let zoom = min(max(scroll.magnification, Self.zoomRange.lowerBound), 1)
        scroll.magnification = zoom
        document.zoom = zoom
    }

    private func setZoom(_ zoom: CGFloat) {
        let zoom = min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        if let scroll = enclosingScrollView {
            scroll.setMagnification(zoom, centeredAt: NSPoint(x: visibleRect.midX, y: visibleRect.midY))
        }
        document.zoom = zoom
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        if let scroll = enclosingScrollView { document.zoom = scroll.magnification }
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command), let scroll = enclosingScrollView else { return super.scrollWheel(with: event) }
        let factor: CGFloat = event.scrollingDeltaY > 0 ? 1.08 : (event.scrollingDeltaY < 0 ? 1 / 1.08 : 1)
        let zoom = min(max(scroll.magnification * factor, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        scroll.setMagnification(zoom, centeredAt: convert(event.locationInWindow, from: nil))
        document.zoom = zoom
    }

    // MARK: Tooltips

    private func rebuildTips() {
        removeAllToolTips()
        tips = [:]
        guard let layout else { return }
        for node in layout.nodes {
            tips[addToolTip(node.frame, owner: self, userData: nil)] = .node(node.id)
        }
        for edge in layout.edges where edge.points.count >= 2 {
            // The stretch beside the input's icon, which no other arrow shares.
            let start = edge.points[0]
            let next = edge.points[1]
            let rect = CGRect(x: min(start.x, next.x), y: start.y - 6, width: max(abs(start.x - next.x), 8), height: 12)
            tips[addToolTip(rect, owner: self, userData: nil)] = .edge(edge.from)
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        switch tips[tag] {
        case .node(let id)?: nodeTip(id)
        case .edge(let id)?: edgeTip(id)
        case nil: ""
        }
    }

    /// An operator's tooltip: what it is and does, its estimates, what happened, and what it reads and checks.
    private func nodeTip(_ id: Int) -> String {
        if id == RelationalPlanLayout.statementNodeID {
            guard let statement else { return "" }
            var lines = [RelationalPlanText.title(of: statement)]
            if let cost = statement.estimatedCost { lines.append("Estimated cost: " + RelationalPlanNodeText.number(cost)) }
            if !statement.text.isEmpty { lines.append("") ; lines.append(String(statement.text.prefix(600))) }
            return lines.joined(separator: "\n")
        }
        guard let node = nodes[id] else { return "" }
        var lines = [node.operation]
        if let description = document.support?.operatorDescription(of: node) { lines.append(description) }
        lines.append("")
        if let share = RelationalPlanNodeText.costShare(node, of: statement?.root?.estimatedCost ?? statement?.estimatedCost) {
            lines.append("Estimated operator cost: \(RelationalPlanNodeText.number(RelationalPlanNodeText.ownCost(node))) (\(Int((share * 100).rounded()))%)")
        }
        if let subtree = node.estimatedCost { lines.append("Estimated subtree cost: " + RelationalPlanNodeText.number(subtree)) }
        if let rows = node.estimatedRows {
            lines.append("Estimated rows: \(RelationalPlanText.rows(rows)) per execution, \(RelationalPlanText.rows(RelationalPlanNodeText.estimatedRows(node))) in all")
        }
        if let read = node.estimatedRowsRead { lines.append("Estimated rows read: " + RelationalPlanText.rows(read)) }
        if let executions = node.estimatedExecutions, executions != 1 { lines.append("Estimated executions: " + RelationalPlanText.rows(executions)) }
        if let live = document.live?.operators[id] {
            lines.append("Rows so far: \(RelationalPlanText.rows(live.actualRows))" + (live.fraction.map { " (\(Int(($0 * 100).rounded()))% of the estimate)" } ?? ""))
        } else if let actual = RelationalPlanNodeText.actualRows(node) {
            lines.append("Actual rows: \(RelationalPlanText.rows(actual)) in all, over \(RelationalPlanText.rows(node.actualExecutions ?? 1)) "
                + ((node.actualExecutions ?? 1) == 1 ? "execution" : "executions"))
            if let read = node.actualRowsRead { lines.append("Actual rows read: " + RelationalPlanText.rows(read * max(node.actualExecutions ?? 1, 1))) }
            if let time = node.actualTimeMs { lines.append("Its own time: " + RelationalPlanText.milliseconds(time)) }
            if let reads = node.actualLogicalReads { lines.append("Logical reads: " + Int64(reads).formatted()) }
        }
        if let mode = node.executionMode { lines.append("Execution mode: " + mode) }
        if node.isParallel { lines.append("Runs on several threads.") }
        if let object = node.object {
            lines.append("Object: " + object + (node.index.map { "." + $0 } ?? ""))
        }
        for detail in node.summary { lines.append(detail.name + ": " + String(detail.value.prefix(300))) }
        for warning in node.warnings { lines.append("⚠︎ " + warning.message) }
        return lines.joined(separator: "\n")
    }

    /// An arrow's tooltip: the rows it carries, found and expected.
    private func edgeTip(_ id: Int) -> String {
        guard let node = nodes[id] else { return "" }
        var lines: [String] = []
        if let live = document.live?.operators[id] {
            lines.append("Rows so far: " + RelationalPlanText.rows(live.actualRows))
        } else if let actual = RelationalPlanNodeText.actualRows(node) {
            lines.append("Actual rows for all executions: " + RelationalPlanText.rows(actual))
            if let read = node.actualRowsRead { lines.append("Rows read: " + RelationalPlanText.rows(read * max(node.actualExecutions ?? 1, 1))) }
        }
        if let rows = node.estimatedRows {
            lines.append("Estimated rows per execution: " + RelationalPlanText.rows(rows))
            lines.append("Estimated rows for all executions: " + RelationalPlanText.rows(RelationalPlanNodeText.estimatedRows(node)))
        }
        for name in ["Estimated Row Size (bytes)", "Estimated Data Size (bytes)"] {
            if let value = RelationalPlanText.property(name, of: node) { lines.append(name + ": " + value) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Accessibility

    private func rebuildElements() {
        guard let layout else {
            elements = []
            return
        }
        elements = layout.nodes.map { place in
            let element = RelationalPlanNodeElement()
            element.setAccessibilityRole(.button)
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(place.frame)
            element.press = { [weak self] in
                self?.select(place.id)
                self?.onActivate?()
            }
            return element
        }
        refreshElementLabels()
    }

    private func refreshElementLabels() {
        guard let layout else { return }
        for (element, place) in zip(elements, layout.nodes) {
            element.setAccessibilityLabel(lines(of: place.id).map(\.text).filter { !$0.isEmpty }.joined(separator: ", "))
            element.setAccessibilitySelected(document.selectedNodeID == place.id)
        }
    }

    override func accessibilityChildren() -> [Any]? {
        elements
    }
}

/// An operator in the diagram, for VoiceOver: pressing it chooses it and shows its properties.
nonisolated final class RelationalPlanNodeElement: NSAccessibilityElement {
    var press: (@MainActor @Sendable () -> Void)?

    override func accessibilityPerformPress() -> Bool {
        guard let press else { return false }
        MainActor.assumeIsolated { press() }
        return true
    }
}

extension RelationalPlanNodeText {
    /// A cost with up to seven decimals, as plans write them: `0.0032831`.
    static func number(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        var text = String(format: "%.7f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}
