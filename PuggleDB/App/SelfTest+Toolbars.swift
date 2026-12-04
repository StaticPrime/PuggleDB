#if DEBUG
import AppKit

/// Each kind's toolbar at 1,280 points, a window's first width, with its sidebar as wide as it first is: the window's main
/// tools keep their places, with the inspector closed and, in a window that has one, open; less-used items go to the »
/// menu first, which the order they go in as a window with no inspector narrows shows too.
extension SelfTest {
    /// A window's inspector, for the toolbar check: whether it shows, and showing or hiding it.
    struct ToolbarCheckInspector {
        let isShown: () -> Bool
        let show: (Bool) -> Void
    }

    /// Checks that `tools` (toolbar item identifiers) stay in `controller`'s toolbar at 1,280 points, the sidebar
    /// `sidebarWidth` wide, with the inspector closed and open; then puts the window, its sidebar and inspector back.
    static func checkToolbarRoom(_ kind: String, _ names: String, controller: DatabaseWindowController, sidebarWidth: CGFloat,
                                 tools: [String], inspector: ToolbarCheckInspector? = nil) async {
        guard let window = controller.window else { return }
        let frame = window.frame
        let sidebarBefore = controller.split.splitViewItems.first?.viewController.view.frame.width ?? sidebarWidth
        let inspectorBefore = inspector?.isShown()
        window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: 1280, height: frame.height), display: true)
        controller.split.splitView.setPosition(sidebarWidth, ofDividerAt: 0)
        func shown() -> [String] { (window.toolbar?.visibleItems ?? []).map(\.itemIdentifier.rawValue) }
        var wrong: [String] = []
        for open in inspector == nil ? [false] : [false, true] {
            inspector?.show(open)
            if inspector != nil, let item = controller.split.splitViewItems.last {
                // The split view opens and closes the inspector a moment later, sliding it.
                _ = await waitFor(3) { open ? !item.isCollapsed && item.viewController.view.frame.width >= item.minimumThickness - 1 : item.isCollapsed }
                try? await Task.sleep(for: .milliseconds(400))
            }
            let fits = await waitFor(3) {
                window.layoutIfNeeded()
                return tools.allSatisfy(shown().contains)
            }
            if !fits {
                // The system's items (separators, spaces) never show as items of their own.
                let hidden = (window.toolbar?.items ?? []).map(\.itemIdentifier.rawValue).filter { !shown().contains($0) && !$0.hasPrefix("NSToolbar") }
                wrong.append((inspector == nil ? "" : "inspector \(open ? "open" : "closed"): ") + "in the » menu: " + hidden.joined(separator: ", "))
            }
        }
        if let inspectorBefore { inspector?.show(inspectorBefore) }
        window.setFrame(frame, display: true)
        controller.split.splitView.setPosition(sidebarBefore, ofDividerAt: 0)
        check("\(kind) window: at 1,280 points\(inspector == nil ? "" : ", with the inspector closed or open"), \(names) keep their places in the toolbar",
              wrong.isEmpty, wrong.joined(separator: "; "))
    }

    /// Takes room from `controller`'s toolbar a step at a time and notes the step at which each of its items (those after
    /// the sidebar, the system's left out) goes to the » menu: the window narrows from 1,280 points towards 480 with the
    /// sidebar `sidebarWidth` wide, then the sidebar widens, the window's and the content's least widths lowered for the
    /// while. `first` must go before every other item, and `last` only once every other has gone. Then the window, its
    /// sidebar and their least widths are put back.
    static func checkToolbarOrder(_ kind: String, _ names: String, controller: DatabaseWindowController, sidebarWidth: CGFloat,
                                  first: [String], last: [String]) async {
        guard let window = controller.window, let toolbar = window.toolbar, let sidebar = controller.split.splitViewItems.first else { return }
        let panes = Array(controller.split.splitViewItems.dropFirst())
        let (frame, minSize, thicknesses) = (window.frame, window.minSize, panes.map(\.minimumThickness))
        let (sidebarBefore, collapsedBefore) = (sidebar.viewController.view.frame.width, sidebar.isCollapsed)
        /// Lays the window out and gives back the items that show once the toolbar has settled.
        func lay(width: CGFloat, sidebar position: CGFloat) async -> Set<String> {
            window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: width, height: frame.height), display: true)
            controller.split.splitView.setPosition(position, ofDividerAt: 0)
            window.layoutIfNeeded()
            var shown = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier.rawValue))
            for _ in 0..<6 {
                try? await Task.sleep(for: .milliseconds(50))
                window.layoutIfNeeded()
                let now = Set((toolbar.visibleItems ?? []).map(\.itemIdentifier.rawValue))
                if now == shown { break }
                shown = now
            }
            return shown
        }
        window.minSize = NSSize(width: 480, height: minSize.height)
        for pane in panes { pane.minimumThickness = 100 }
        sidebar.isCollapsed = false
        let atFirst = await lay(width: 1280, sidebar: sidebarWidth)
        let identifiers = toolbar.items.map(\.itemIdentifier.rawValue)
        let start = (identifiers.firstIndex(of: NSToolbarItem.Identifier.sidebarTrackingSeparator.rawValue) ?? -1) + 1
        let items = identifiers[start...].filter { !$0.hasPrefix("NSToolbar") && atFirst.contains($0) }
        // The step at which each item went.
        var went: [String: Int] = [:]
        var step = 0
        func note(_ shown: Set<String>) {
            step += 1
            for item in items where went[item] == nil && !shown.contains(item) { went[item] = step }
        }
        func done() -> Bool { items.allSatisfy { went[$0] != nil || last.contains($0) } && last.contains { went[$0] != nil } }
        var width = window.frame.width
        while !done(), width > 480 {
            note(await lay(width: max(width - 20, 480), sidebar: sidebarWidth))
            // The window goes no narrower.
            guard window.frame.width < width else { break }
            width = window.frame.width
        }
        while !done(), sidebar.viewController.view.frame.width < sidebar.maximumThickness {
            let before = sidebar.viewController.view.frame.width
            note(await lay(width: window.frame.width, sidebar: before + 20))
            // Nor the sidebar wider.
            guard sidebar.viewController.view.frame.width > before else { break }
        }
        let reached = "the window at \(Int(window.frame.width)) points and the sidebar at \(Int(sidebar.viewController.view.frame.width))"
        window.setFrame(frame, display: true)
        sidebar.isCollapsed = collapsedBefore
        if !collapsedBefore { controller.split.splitView.setPosition(sidebarBefore, ofDividerAt: 0) }
        for (pane, thickness) in zip(panes, thicknesses) { pane.minimumThickness = thickness }
        window.minSize = minSize

        let firsts = first.filter(items.contains), lasts = last.filter(items.contains)
        let middle = items.filter { !firsts.contains($0) && !lasts.contains($0) }
        let order = items.filter { went[$0] != nil }.sorted { went[$0]! < went[$1]! }
        var wrong: [String] = []
        if firsts.isEmpty || lasts.isEmpty { wrong.append("not in the toolbar: " + (firsts.isEmpty ? first : last).joined(separator: ", ")) }
        if order.isEmpty { wrong.append("nothing went to the » menu") }
        // An item that went while a `first` one stayed (a step's items went together, in no order to tell).
        for item in middle + lasts {
            guard let at = went[item] else { continue }
            let stayed = firsts.filter { (went[$0] ?? .max) > at }
            if !stayed.isEmpty { wrong.append("\(item) went before " + stayed.joined(separator: ", ")) }
        }
        // A `last` item that went while another stayed.
        for item in lasts {
            guard let at = went[item] else { continue }
            let stayed = middle.filter { (went[$0] ?? .max) > at }
            if !stayed.isEmpty { wrong.append("\(item) went while " + stayed.joined(separator: ", ") + " stayed") }
        }
        check("\(kind) window: as its toolbar runs short of room, \(names)", wrong.isEmpty,
              wrong.joined(separator: "; ") + " — the order they went in: " + order.joined(separator: ", ") + ", by " + reached)
    }
}
#endif
