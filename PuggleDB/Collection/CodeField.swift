import AppKit
import PuggleDBKit
import SwiftUI

/// Colors shell-syntax text as it's typed: keys, strings, numbers, `$operators`, constructors such as `ObjectId(…)`,
/// and `true`, `false` and `null`.
enum ShellHighlighter {
    private static let rules: [(NSRegularExpression, NSColor)] = {
        let patterns: [(String, NSColor)] = [
            (#"\b(?:ObjectId|ISODate|NumberLong|NumberInt|NumberDecimal|NumberDouble|UUID|BinData|Timestamp|MinKey|MaxKey|RegExp|BSONRegExp|Code|DBPointer|DBRef|Date|new)\b"#, Theme.objectIdNS),
            (#"\b(?:true|false)\b"#, Theme.boolNS),
            (#"\b(?:null|undefined)\b"#, Theme.nullNS),
            (#"(?<![\w$.])-?(?:\d+\.?\d*(?:[eE][+-]?\d+)?|Infinity|NaN)\b"#, Theme.numberNS),
            (#"\$[A-Za-z_][\w]*"#, Theme.accentNS),
            (#"(?m)(?<=[{,]|^)\s*[A-Za-z_$][\w$.]*(?=\s*:)"#, Theme.keyNS),
            (#""(?:[^"\\\n]|\\.)*"?|'(?:[^'\\\n]|\\.)*'?"#, Theme.stringNS),
            (#"//[^\n]*|/\*[\s\S]*?(?:\*/|$)"#, NSColor.tertiaryLabelColor),
        ]
        return patterns.compactMap { pattern, color in (try? NSRegularExpression(pattern: pattern)).map { ($0, color) } }
    }()

    static func highlight(_ storage: NSTextStorage, font: NSFont) {
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: whole)
        let text = storage.string
        for (pattern, color) in rules {
            for match in pattern.matches(in: text, range: whole) {
                storage.addAttribute(.foregroundColor, value: color, range: match.range)
            }
        }
        storage.endEditing()
    }
}

/// A one-line-or-more code field for the query bar: shell syntax colored as it's typed, brackets and quotes closed
/// for you, Return runs the query (Shift-Return adds a line), and it grows to fit what's typed (up to `maxLines`).
struct CodeField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var maxLines = 6
    var hasError = false
    var accessibilityLabel: String
    var onSubmit: () -> Void
    var onEdit: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> CodeFieldContainer {
        let container = CodeFieldContainer(maxLines: maxLines)
        container.textView.delegate = context.coordinator
        container.textView.placeholder = placeholder
        container.textView.onSubmit = { context.coordinator.parent.onSubmit() }
        container.textView.setAccessibilityLabel(accessibilityLabel)
        container.textView.string = text
        ShellHighlighter.highlight(container.textView.textStorage!, font: container.textView.font ?? Theme.codeFont(12))
        return container
    }

    func updateNSView(_ container: CodeFieldContainer, context: Context) {
        context.coordinator.parent = self
        container.textView.placeholder = placeholder
        container.hasError = hasError
        if container.textView.string != text {
            container.textView.string = text
            ShellHighlighter.highlight(container.textView.textStorage!, font: container.textView.font ?? Theme.codeFont(12))
            container.invalidateIntrinsicContentSize()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeField

        init(_ parent: CodeField) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? CodeTextView else { return }
            ShellHighlighter.highlight(textView.textStorage!, font: textView.font ?? Theme.codeFont(12))
            parent.text = textView.string
            parent.onEdit()
            (textView.enclosingScrollView?.superview as? CodeFieldContainer)?.invalidateIntrinsicContentSize()
        }
    }
}

/// The code field's border, and its height: one line, growing to `maxLines` before it scrolls.
final class CodeFieldContainer: NSView {
    let textView = CodeTextView()
    private let scroll = NSScrollView()
    private let maxLines: Int
    var hasError = false { didSet { needsDisplay = true } }

    init(maxLines: Int) {
        self.maxLines = maxLines
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        textView.font = Theme.codeFont(12)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let lineHeight = (textView.font?.boundingRectForFont.height ?? 15).rounded(.up)
        var lines = 1
        if let layoutManager = textView.layoutManager, let container = textView.textContainer {
            layoutManager.ensureLayout(for: container)
            let height = layoutManager.usedRect(for: container).height
            lines = max(1, Int((height / max(lineHeight, 1)).rounded()))
        }
        return NSSize(width: NSView.noIntrinsicMetric, height: CGFloat(min(lines, maxLines)) * lineHeight + 9)
    }

    override func updateLayer() {
        layer?.backgroundColor = Theme.surfaceNS.cgColor
        let focused = window?.firstResponder === textView
        layer?.borderColor = (hasError ? Theme.dangerNS : (focused ? Theme.accentNS : NSColor.separatorColor)).cgColor
        layer?.borderWidth = focused || hasError ? 1.5 : 1
    }

    override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        needsDisplay = true
    }
}

/// The code field's text view: a placeholder while empty, Return to run, and brackets and quotes closed as they're typed.
final class CodeTextView: NSTextView {
    var placeholder = ""
    var onSubmit: () -> Void = {}

    override func becomeFirstResponder() -> Bool {
        defer { (enclosingScrollView?.superview as? CodeFieldContainer)?.needsDisplay = true }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        defer { (enclosingScrollView?.superview as? CodeFieldContainer)?.needsDisplay = true }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.intersection([.shift, .option]).isEmpty {
            onSubmit()
            return
        }
        super.keyDown(with: event)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let typed = string as? String, typed.count == 1, let character = typed.first else {
            return super.insertText(string, replacementRange: replacementRange)
        }
        let pairs: [Character: Character] = ["{": "}", "[": "]", "(": ")", "\"": "\"", "'": "'"]
        let text = self.string as NSString
        let caret = selectedRange().location
        let next = caret < text.length ? Character(UnicodeScalar(text.character(at: caret)) ?? " ") : " "
        // Typing a closer that's already next just steps over it.
        if pairs.values.contains(character), next == character, selectedRange().length == 0 {
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            return
        }
        if let closer = pairs[character], selectedRange().length == 0, next.isWhitespace || "}]),".contains(next) || caret >= text.length {
            super.insertText(String(character) + String(closer), replacementRange: replacementRange)
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? Theme.codeFont(12), .foregroundColor: NSColor.placeholderTextColor]
        (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height), withAttributes: attributes)
    }
}
