import AppKit
import PuggleDBKit

/// Where a diagram’s tables are drawn. Tables linked by foreign keys are laid out in columns, the tables others point
/// at to the left of the tables that point at them, each column ordered to cross as few lines as it can; tables with no
/// foreign key to or from them follow in a grid below. Sizes come from the text a table shows, measured in a fixed
/// width per character, so a layout can be made off the main thread.
nonisolated struct RelationalDiagramLayout: Sendable, Equatable {
    /// The sizes the layout works in.
    struct Metrics: Sendable, Equatable {
        var headerHeight: CGFloat = 28
        var badgeHeight: CGFloat = 15
        var rowHeight: CGFloat = 18
        /// The width of a character of a column’s line (the code font at 11 points), and of the title’s.
        var characterWidth: CGFloat = 6.7
        var titleCharacterWidth: CGFloat = 7.3
        var minimumWidth: CGFloat = 170
        var maximumWidth: CGFloat = 330
        var columnGap: CGFloat = 96
        var rowGap: CGFloat = 32
        var margin: CGFloat = 36
        /// The most columns a table shows; the rest are counted in a last row.
        var maximumRows = 40

        static let standard = Metrics()
    }

    /// Each table’s frame, in the diagram’s flipped coordinates (y grows downward).
    var frames: [RelationalObjectRef: CGRect]
    /// The diagram’s size, margins included.
    var size: CGSize
    var metrics: Metrics

    /// Lays out a diagram, off the main thread.
    @concurrent
    static func make(_ data: RelationalDiagramData, metrics: Metrics) async -> RelationalDiagramLayout {
        layout(data, metrics: metrics)
    }

    /// Lays out a diagram.
    static func layout(_ data: RelationalDiagramData, metrics: Metrics) -> RelationalDiagramLayout {
        let tables = data.tables
        guard !tables.isEmpty else { return RelationalDiagramLayout(frames: [:], size: CGSize(width: metrics.margin * 2, height: metrics.margin * 2), metrics: metrics) }
        let sizes = Dictionary(tables.map { ($0.ref, size(of: $0, metrics: metrics)) }, uniquingKeysWith: { first, _ in first })
        // Who points at whom (self references left out).
        var parents: [RelationalObjectRef: Set<RelationalObjectRef>] = [:]
        var children: [RelationalObjectRef: Set<RelationalObjectRef>] = [:]
        for relationship in data.relationships where relationship.from != relationship.to && sizes[relationship.from] != nil && sizes[relationship.to] != nil {
            parents[relationship.from, default: []].insert(relationship.to)
            children[relationship.to, default: []].insert(relationship.from)
        }
        let linked = tables.map(\.ref).filter { parents[$0] != nil || children[$0] != nil }
        let alone = tables.map(\.ref).filter { parents[$0] == nil && children[$0] == nil }

        // Ranks: a table one column to the right of the furthest table it points at; a loop counts as no pointer.
        var rank: [RelationalObjectRef: Int] = [:]
        var visiting: Set<RelationalObjectRef> = []
        func rankOf(_ table: RelationalObjectRef) -> Int {
            if let known = rank[table] { return known }
            guard !visiting.contains(table) else { return 0 }
            visiting.insert(table)
            let value = (parents[table] ?? []).map { rankOf($0) + 1 }.max() ?? 0
            visiting.remove(table)
            rank[table] = value
            return value
        }
        for table in linked { _ = rankOf(table) }
        let maxRank = rank.values.max() ?? 0
        var columns: [[RelationalObjectRef]] = Array(repeating: [], count: maxRank + 1)
        for table in linked.sorted(by: { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }) {
            columns[rank[table] ?? 0].append(table)
        }
        // Order each column by where its tables’ neighbors are, a few times over each way.
        func position(_ table: RelationalObjectRef) -> Double {
            for column in columns { if let index = column.firstIndex(of: table) { return Double(index) } }
            return 0
        }
        for _ in 0..<4 {
            for index in columns.indices.dropFirst() {
                columns[index] = barycenterOrder(columns[index]) { table in (parents[table] ?? []).map(position) }
            }
            for index in columns.indices.reversed().dropFirst() {
                columns[index] = barycenterOrder(columns[index]) { table in (children[table] ?? []).map(position) }
            }
        }
        // Place the columns, each centered on the tallest.
        var frames: [RelationalObjectRef: CGRect] = [:]
        let heights = columns.map { column in column.reduce(0) { $0 + (sizes[$1]?.height ?? 0) } + CGFloat(max(column.count - 1, 0)) * metrics.rowGap }
        let tallest = heights.max() ?? 0
        var x = metrics.margin
        for (index, column) in columns.enumerated() {
            let width = column.map { sizes[$0]?.width ?? metrics.minimumWidth }.max() ?? metrics.minimumWidth
            var y = metrics.margin + (tallest - heights[index]) / 2
            for table in column {
                let size = sizes[table] ?? .zero
                frames[table] = CGRect(x: x + (width - size.width) / 2, y: y, width: size.width, height: size.height)
                y += size.height + metrics.rowGap
            }
            x += width + metrics.columnGap
        }
        // Tables on their own, in rows below.
        if !alone.isEmpty {
            let top = linked.isEmpty ? metrics.margin : metrics.margin + tallest + metrics.rowGap * 2
            let widthLimit = max(x - metrics.columnGap - metrics.margin, CGFloat(min(alone.count, 4)) * (metrics.maximumWidth + metrics.columnGap / 2))
            var rowX = metrics.margin
            var rowY = top
            var rowHeight: CGFloat = 0
            for table in alone {
                let size = sizes[table] ?? .zero
                if rowX > metrics.margin, rowX + size.width > metrics.margin + widthLimit {
                    rowX = metrics.margin
                    rowY += rowHeight + metrics.rowGap
                    rowHeight = 0
                }
                frames[table] = CGRect(x: rowX, y: rowY, width: size.width, height: size.height)
                rowX += size.width + metrics.columnGap / 2
                rowHeight = max(rowHeight, size.height)
            }
        }
        return RelationalDiagramLayout(frames: frames, size: bounds(of: frames, metrics: metrics), metrics: metrics)
    }

    /// A column’s tables ordered by the average place of their neighbors; tables without neighbors keep their place.
    private static func barycenterOrder(_ column: [RelationalObjectRef], neighbors: (RelationalObjectRef) -> [Double]) -> [RelationalObjectRef] {
        let keyed = column.enumerated().map { index, table -> (table: RelationalObjectRef, key: Double) in
            let places = neighbors(table)
            return (table, places.isEmpty ? Double(index) : places.reduce(0, +) / Double(places.count))
        }
        return keyed.enumerated().sorted { lhs, rhs in
            lhs.element.key != rhs.element.key ? lhs.element.key < rhs.element.key : lhs.offset < rhs.offset
        }.map(\.element.table)
    }

    /// How big a table’s box is: wide enough for its title and its columns’ names and types, within limits, and tall
    /// enough for its rows (and a row counting the rest, past the most it shows).
    static func size(of table: RelationalDiagramData.Table, metrics: Metrics) -> CGSize {
        let title = CGFloat(table.ref.displayName.count) * metrics.titleCharacterWidth + 34
        let longest = table.columns.prefix(metrics.maximumRows).map { CGFloat($0.name.count + $0.typeName.count + 2) * metrics.characterWidth + 40 }.max() ?? 0
        let width = min(max(title, longest, metrics.minimumWidth), metrics.maximumWidth)
        let shown = min(table.columns.count, metrics.maximumRows) + (table.columns.count > metrics.maximumRows ? 1 : 0)
        let height = metrics.headerHeight + (table.badges.isEmpty ? 0 : metrics.badgeHeight) + CGFloat(max(shown, 1)) * metrics.rowHeight + 8
        return CGSize(width: width.rounded(), height: height.rounded())
    }

    /// The diagram’s size around its frames, margins included.
    static func bounds(of frames: [RelationalObjectRef: CGRect], metrics: Metrics) -> CGSize {
        let maxX = frames.values.map(\.maxX).max() ?? 0
        let maxY = frames.values.map(\.maxY).max() ?? 0
        return CGSize(width: (maxX + metrics.margin).rounded(.up), height: (maxY + metrics.margin).rounded(.up))
    }

    /// Moves a table (never above or left of the margin), and grows the diagram to hold it.
    mutating func move(_ table: RelationalObjectRef, to origin: CGPoint) {
        guard var frame = frames[table] else { return }
        frame.origin = CGPoint(x: max(origin.x, metrics.margin / 2).rounded(), y: max(origin.y, metrics.margin / 2).rounded())
        frames[table] = frame
        size = Self.bounds(of: frames, metrics: metrics)
    }

    /// The middle of a column’s row in a table’s box, or of its header when the column isn’t shown.
    func rowMiddle(of column: String?, in table: RelationalDiagramData.Table, frame: CGRect) -> CGFloat {
        let top = frame.minY + metrics.headerHeight + (table.badges.isEmpty ? 0 : metrics.badgeHeight)
        guard let column, let index = table.columns.firstIndex(where: { $0.name == column }), index < metrics.maximumRows else {
            return frame.minY + metrics.headerHeight / 2
        }
        return top + CGFloat(index) * metrics.rowHeight + metrics.rowHeight / 2 + 4
    }

    /// Whether any two tables overlap (they never do as laid out).
    var hasOverlaps: Bool {
        let list = Array(frames.values)
        for (index, frame) in list.enumerated() {
            for other in list[(index + 1)...] where frame.intersects(other) { return true }
        }
        return false
    }
}

/// Draws a diagram: its tables (header, kind badges, columns with key marks and types) and the foreign keys between
/// them, in crow’s-foot notation: a fork where many rows point, a bar for one, a circle where none may.
@MainActor
enum RelationalDiagramDrawing {
    static let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let badgeFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)
    static let columnFont = Theme.codeFont(11)
    static let typeFont = Theme.codeFont(10)

    /// Draws everything in `rect` (in the diagram’s flipped coordinates).
    static func draw(_ data: RelationalDiagramData, layout: RelationalDiagramLayout, selected: RelationalObjectRef?, in rect: NSRect) {
        Theme.canvasNS.setFill()
        rect.fill()
        let tables = Dictionary(data.tables.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        for relationship in data.relationships {
            guard let from = tables[relationship.from], let to = tables[relationship.to], let fromFrame = layout.frames[relationship.from],
                  let toFrame = layout.frames[relationship.to] else { continue }
            drawLine(relationship, from: from, fromFrame: fromFrame, to: to, toFrame: toFrame, layout: layout,
                     highlighted: selected == relationship.from || selected == relationship.to)
        }
        for table in data.tables {
            guard let frame = layout.frames[table.ref], frame.intersects(rect.insetBy(dx: -4, dy: -4)) else { continue }
            drawTable(table, frame: frame, layout: layout, isSelected: table.ref == selected)
        }
    }

    private static func drawTable(_ table: RelationalDiagramData.Table, frame: CGRect, layout: RelationalDiagramLayout, isSelected: Bool) {
        let metrics = layout.metrics
        let box = NSBezierPath(roundedRect: frame, xRadius: 7, yRadius: 7)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.12)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        Theme.surfaceNS.setFill()
        box.fill()
        NSGraphicsContext.restoreGraphicsState()
        // Header.
        let headerHeight = metrics.headerHeight + (table.badges.isEmpty ? 0 : metrics.badgeHeight)
        let header = NSBezierPath(roundedRect: NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: headerHeight), xRadius: 7, yRadius: 7)
        header.append(NSBezierPath(rect: NSRect(x: frame.minX, y: frame.minY + headerHeight - 7, width: frame.width, height: 7)))
        Theme.accentNS.withAlphaComponent(table.isNeighbor ? 0.06 : 0.13).setFill()
        header.fill()
        let icon = NSImage(systemSymbolName: table.badges.contains("Node") || table.badges.contains("Edge") ? "circle.hexagongrid" : "tablecells",
                           accessibilityDescription: nil)
        draw(symbol: icon, in: NSRect(x: frame.minX + 9, y: frame.minY + 8, width: 13, height: 12), color: Theme.accentNS)
        draw(table.ref.displayName, font: titleFont, color: Theme.textPrimaryNS, in: NSRect(x: frame.minX + 27, y: frame.minY + 6, width: frame.width - 36, height: 16))
        if !table.badges.isEmpty {
            draw(table.badges.joined(separator: " · "), font: badgeFont, color: Theme.textSecondaryNS,
                 in: NSRect(x: frame.minX + 27, y: frame.minY + metrics.headerHeight - 4, width: frame.width - 36, height: 13))
        }
        Theme.dividerNS.setFill()
        NSRect(x: frame.minX, y: frame.minY + headerHeight, width: frame.width, height: 1).fill()
        // Columns.
        var y = frame.minY + headerHeight + 4
        for column in table.columns.prefix(metrics.maximumRows) {
            let symbol = column.isPrimaryKey ? "key.fill" : column.isForeignKey ? "key" : nil
            if let symbol {
                draw(symbol: NSImage(systemSymbolName: symbol, accessibilityDescription: nil), in: NSRect(x: frame.minX + 9, y: y + 3, width: 11, height: 11),
                     color: column.isPrimaryKey ? Theme.objectIdNS : Theme.accentNS)
            }
            let typeWidth = min(CGFloat(column.typeName.count) * 6.1 + 4, frame.width * 0.45)
            draw(column.name, font: columnFont, color: column.isComputed ? Theme.textSecondaryNS : Theme.textPrimaryNS,
                 in: NSRect(x: frame.minX + 26, y: y + 2, width: frame.width - 36 - typeWidth, height: 15))
            draw(column.typeName, font: typeFont, color: Theme.textTertiaryNS,
                 in: NSRect(x: frame.maxX - typeWidth - 8, y: y + 3, width: typeWidth, height: 14), alignment: .right)
            y += metrics.rowHeight
        }
        if table.columns.count > metrics.maximumRows {
            draw("\(table.columns.count - metrics.maximumRows) more columns", font: badgeFont, color: Theme.textTertiaryNS,
                 in: NSRect(x: frame.minX + 26, y: y + 3, width: frame.width - 36, height: 13))
        }
        // Border.
        let border = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        border.lineWidth = isSelected ? 2 : 1
        if table.isNeighbor, !isSelected { border.setLineDash([4, 3], count: 2, phase: 0) }
        (isSelected ? Theme.accentNS : Theme.dividerNS).setStroke()
        border.stroke()
    }

    private static func drawLine(_ relationship: RelationalDiagramData.Relationship, from: RelationalDiagramData.Table, fromFrame: CGRect,
                                 to: RelationalDiagramData.Table, toFrame: CGRect, layout: RelationalDiagramLayout, highlighted: Bool) {
        let fromY = layout.rowMiddle(of: relationship.fromColumns.first, in: from, frame: fromFrame)
        let toY = layout.rowMiddle(of: relationship.toColumns.first, in: to, frame: toFrame)
        let path = NSBezierPath()
        let start: CGPoint
        let end: CGPoint
        let startDirection: CGFloat
        let endDirection: CGFloat
        if relationship.from == relationship.to {
            start = CGPoint(x: fromFrame.maxX, y: fromY)
            end = CGPoint(x: toFrame.maxX, y: toY == fromY ? toY + layout.metrics.rowHeight : toY)
            startDirection = 1
            endDirection = 1
            path.move(to: start)
            path.curve(to: end, controlPoint1: CGPoint(x: start.x + 46, y: start.y), controlPoint2: CGPoint(x: end.x + 46, y: end.y))
        } else {
            let pointsRight = toFrame.midX >= fromFrame.midX
            start = CGPoint(x: pointsRight ? fromFrame.maxX : fromFrame.minX, y: fromY)
            end = CGPoint(x: pointsRight ? toFrame.minX : toFrame.maxX, y: toY)
            startDirection = pointsRight ? 1 : -1
            endDirection = pointsRight ? -1 : 1
            path.move(to: start)
            if let detour = detour(from: start, to: end, avoiding: relationship, layout: layout) {
                // Around the tables between the two: along the free line above or below them.
                let first = CGPoint(x: pointsRight ? detour.left : detour.right, y: detour.y)
                let second = CGPoint(x: pointsRight ? detour.right : detour.left, y: detour.y)
                path.curve(to: first, controlPoint1: CGPoint(x: start.x + 40 * startDirection, y: start.y),
                           controlPoint2: CGPoint(x: first.x - 30 * startDirection, y: first.y))
                path.line(to: second)
                path.curve(to: end, controlPoint1: CGPoint(x: second.x + 30 * startDirection, y: second.y),
                           controlPoint2: CGPoint(x: end.x + 40 * endDirection, y: end.y))
            } else {
                let reach = max(abs(end.x - start.x) / 2, 40)
                path.curve(to: end, controlPoint1: CGPoint(x: start.x + reach * startDirection, y: start.y),
                           controlPoint2: CGPoint(x: end.x + reach * endDirection, y: end.y))
            }
        }
        let color = highlighted ? Theme.accentNS : Theme.textTertiaryNS
        color.setStroke()
        path.lineWidth = highlighted ? 1.6 : 1.1
        if !relationship.isEnforced { path.setLineDash([5, 3], count: 2, phase: 0) }
        path.stroke()
        // Ends: many or one where it starts, one (or none or one) where it points.
        let marks = NSBezierPath()
        marks.lineWidth = path.lineWidth
        if relationship.fromIsMany {
            let tip = CGPoint(x: start.x + 12 * startDirection, y: start.y)
            for offset in [-5.0, 0, 5] {
                marks.move(to: tip)
                marks.line(to: CGPoint(x: start.x, y: start.y + offset))
            }
        } else {
            marks.move(to: CGPoint(x: start.x + 9 * startDirection, y: start.y - 5))
            marks.line(to: CGPoint(x: start.x + 9 * startDirection, y: start.y + 5))
        }
        marks.move(to: CGPoint(x: end.x + 7 * endDirection, y: end.y - 5))
        marks.line(to: CGPoint(x: end.x + 7 * endDirection, y: end.y + 5))
        if relationship.toIsOptional {
            let center = CGPoint(x: end.x + 15 * endDirection, y: end.y)
            let circle = NSBezierPath(ovalIn: NSRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7))
            Theme.canvasNS.setFill()
            circle.fill()
            circle.lineWidth = path.lineWidth
            circle.stroke()
        } else {
            marks.move(to: CGPoint(x: end.x + 11 * endDirection, y: end.y - 5))
            marks.line(to: CGPoint(x: end.x + 11 * endDirection, y: end.y + 5))
        }
        marks.stroke()
    }

    /// The free line a line between two tables takes past the tables in its way (between them, across the rows it
    /// spans): just above them or just below, whichever is closer; nil when nothing is in the way.
    static func detour(from start: CGPoint, to end: CGPoint, avoiding relationship: RelationalDiagramData.Relationship, layout: RelationalDiagramLayout)
        -> (y: CGFloat, left: CGFloat, right: CGFloat)? {
        let lowX = min(start.x, end.x)
        let highX = max(start.x, end.x)
        let lowY = min(start.y, end.y) - 8
        let highY = max(start.y, end.y) + 8
        let blocking = layout.frames.filter { ref, frame in
            ref != relationship.from && ref != relationship.to && frame.maxX > lowX + 4 && frame.minX < highX - 4 && frame.maxY > lowY && frame.minY < highY
        }.map(\.value)
        guard !blocking.isEmpty else { return nil }
        let above = (blocking.map(\.minY).min() ?? 0) - 14
        let below = (blocking.map(\.maxY).max() ?? 0) + 14
        let y = abs(start.y - above) + abs(end.y - above) <= abs(start.y - below) + abs(end.y - below) ? above : below
        let left = max((blocking.map(\.minX).min() ?? lowX) - 18, lowX + 12)
        let right = min((blocking.map(\.maxX).max() ?? highX) + 18, highX - 12)
        guard left < right else { return nil }
        return (y, left, right)
    }

    private static func draw(_ text: String, font: NSFont, color: NSColor, in rect: NSRect, alignment: NSTextAlignment = .left) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private static func draw(symbol: NSImage?, in rect: NSRect, color: NSColor) {
        guard let symbol, let tinted = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) else { return }
        tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// A diagram drawn whole, offscreen, for copying: PDF, and PNG at twice its size.
@MainActor
struct RelationalDiagramImage {
    let data: RelationalDiagramData
    let layout: RelationalDiagramLayout
    let selected: RelationalObjectRef?

    private func view() -> RelationalDiagramCanvasView {
        let view = RelationalDiagramCanvasView(frame: NSRect(origin: .zero, size: layout.size))
        view.appearance = NSApp.effectiveAppearance
        view.show(data, layout: layout, selected: selected)
        return view
    }

    func pdfData() -> Data? {
        let view = view()
        return view.dataWithPDF(inside: view.bounds)
    }

    func pngData() -> Data? {
        let view = view()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(layout.size.width * 2), pixelsHigh: Int(layout.size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                         bitsPerPixel: 0) else { return nil }
        rep.size = layout.size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}
