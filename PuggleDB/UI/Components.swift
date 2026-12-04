import AppKit
import SwiftUI

/// A round icon button with a hover highlight.
struct IconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 28
    var iconSize: CGFloat = 13
    var tint: Color = Theme.icon
    var isDisabled = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: iconSize, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(hovering && !isDisabled ? Theme.hover : .clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.38 : 1)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A small rounded-rectangle button for the bars inside a tab: an icon, a title or both, with a hover highlight.
struct BarButton: View {
    var title: String?
    var symbol: String?
    var help: String
    var isProminent = false
    var isDisabled = false
    var isOn = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 12, weight: isProminent ? .semibold : .regular))
                }
                // One line always: in a narrow bar a title is cut short rather than broken across lines.
                if let title { Text(title).font(.db(12, isProminent ? .semibold : .regular)).lineLimit(1) }
            }
            .foregroundStyle(isProminent ? Theme.onAccent : (isOn ? Theme.accentText : Theme.textPrimary))
            .padding(.horizontal, title == nil ? 6 : 9)
            .frame(minWidth: 24, minHeight: 24)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(background))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.4 : 1)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(title ?? help)
    }

    private var background: Color {
        if isProminent { return hovering ? Theme.accentFill.opacity(0.88) : Theme.accentFill }
        if isOn { return Theme.selection }
        return hovering && !isDisabled ? Theme.hover : .clear
    }
}

/// A thin vertical line between groups of bar buttons.
struct BarDivider: View {
    var body: some View {
        Rectangle().fill(Theme.divider).frame(width: 1, height: 16)
    }
}

/// A message shown where content would be: an icon, a title, a sentence and an optional button.
struct EmptyStateView: View {
    let symbol: String
    let title: String
    var message: String?
    var buttonTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.textTertiary)
            Text(title)
                .font(.db(15, .semibold))
                .foregroundStyle(Theme.textPrimary)
            if let message {
                Text(message)
                    .font(.db(12.5))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            if let buttonTitle, let action {
                Button(buttonTitle, action: action)
                    .controlSize(.large)
                    .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A colored dot: a connection's color.
struct ColorDot: View {
    let color: Color?
    var size: CGFloat = 9

    var body: some View {
        Circle()
            .fill(color ?? Theme.textTertiary.opacity(0.5))
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
    }
}

extension View {
    func pointingHand() -> some View {
        onHover { inside in
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

/// Closes the sheet (or window) a SwiftUI view is shown in, without depending on which window is key: PuggleDB may not
/// be the active app. Set `window` once the window exists.
@MainActor
final class SheetCloser {
    weak var window: NSWindow?

    func close() {
        guard let window else { return }
        if let parent = window.sheetParent { parent.endSheet(window) } else { window.close() }
    }
}
