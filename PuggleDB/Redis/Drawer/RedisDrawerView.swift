import AppKit
import PuggleDBKit
import SwiftUI

/// The bottom of a Redis window, under the tabs: the drawer's panels when any shows (with a handle above them to make
/// them taller or shorter), and always the bar with a button for each panel.
struct RedisDrawerArea: View {
    let drawer: RedisDrawerModel
    let app: AppModel
    /// The tallest the panels may be: most of the window's content.
    let maximumHeight: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            if drawer.isOpen {
                RedisDrawerResizeHandle(drawer: drawer, maximumHeight: maximumHeight)
                RedisDrawerPanels(drawer: drawer, app: app)
                    .frame(height: min(max(drawer.height, RedisDrawerModel.minimumHeight), max(maximumHeight, RedisDrawerModel.minimumHeight)))
            }
            RedisDrawerBar(drawer: drawer)
        }
    }
}

/// The divider above the panels: dragged up or down, it makes them taller or shorter (VoiceOver can adjust it too).
private struct RedisDrawerResizeHandle: View {
    let drawer: RedisDrawerModel
    let maximumHeight: CGFloat
    @State private var startHeight: CGFloat?

    var body: some View {
        Theme.bar
            .frame(height: 5)
            .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = startHeight ?? drawer.height
                        if startHeight == nil { startHeight = start }
                        resize(to: start - value.translation.height)
                    }
                    .onEnded { _ in startHeight = nil }
            )
            .accessibilityElement()
            .accessibilityLabel("Drawer height")
            .accessibilityValue("\(Int(drawer.height)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(to: drawer.height + 40)
                case .decrement: resize(to: drawer.height - 40)
                @unknown default: break
                }
            }
    }

    private func resize(to height: CGFloat) {
        drawer.height = min(max(height, RedisDrawerModel.minimumHeight), max(maximumHeight, RedisDrawerModel.minimumHeight))
    }
}

/// The panels that show, side by side: the CLI takes the room the others leave (the Command Helper and the Profiler
/// keep widths of their own beside it); a panel on its own takes the whole width.
private struct RedisDrawerPanels: View {
    let drawer: RedisDrawerModel
    let app: AppModel

    var body: some View {
        HStack(spacing: 0) {
            ForEach(drawer.openPanels) { panel in
                if panel != drawer.openPanels.first {
                    Divider()
                }
                RedisDrawerPanelFrame(panel: panel, drawer: drawer) {
                    content(panel)
                }
                .frame(width: fixedWidth(panel))
                .frame(maxWidth: fixedWidth(panel) == nil ? .infinity : nil)
            }
        }
        .background(Theme.surface)
    }

    @ViewBuilder private func content(_ panel: RedisDrawerModel.Panel) -> some View {
        switch panel {
        case .cli: RedisCLIPanel(drawer: drawer, app: app)
        case .commandHelper: RedisCommandHelperPanel(drawer: drawer, app: app)
        case .profiler: RedisProfilerPanel(drawer: drawer, app: app)
        }
    }

    /// The panel that takes the room left over: the CLI when it shows, else the last panel.
    private var flexiblePanel: RedisDrawerModel.Panel? {
        drawer.openPanels.contains(.cli) ? .cli : drawer.openPanels.last
    }

    private func fixedWidth(_ panel: RedisDrawerModel.Panel) -> CGFloat? {
        guard drawer.openPanels.count > 1, panel != flexiblePanel else { return nil }
        return panel == .commandHelper ? 320 : 460
    }
}

/// A panel's frame: its name and a button that hides it, over what the panel shows.
private struct RedisDrawerPanelFrame<Content: View>: View {
    let panel: RedisDrawerModel.Panel
    let drawer: RedisDrawerModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: panel.symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text(panel.title)
                    .font(.db(11.5, .semibold))
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 6)
                IconButton(symbol: "chevron.down", help: "Hide the \(panel.title)", size: 20, iconSize: 10) {
                    drawer.hide(panel)
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(height: 26)
            .background(Theme.bar)
            Divider()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The bar at the very bottom: a button for each panel (lit while it shows), and the connection and logical database
/// the panels follow.
struct RedisDrawerBar: View {
    let drawer: RedisDrawerModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(RedisDrawerModel.Panel.allCases) { panel in
                BarButton(title: panel.title, symbol: panel.symbol, help: (drawer.isShowing(panel) ? "Hide the " : "Show the ") + panel.title,
                          isOn: drawer.isShowing(panel)) {
                    drawer.toggle(panel)
                }
            }
            Spacer(minLength: 8)
            if let connection = drawer.connection {
                ColorDot(color: Theme.connectionColor(connection.color), size: 7)
                Text(connection.name + (drawer.database.map { " · db\($0)" } ?? ""))
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 30)
        .background(Theme.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
    }
}
