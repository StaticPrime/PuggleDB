/// Generated code before it's laid out: text, places where a line may break, and groups that stay
/// on one line when they fit the width and break at their own places when they don't. It's the
/// classic pretty-printer design, so a short document stays on one line and a long one gets one
/// field per line, at any depth, in every language's own bracket style.
indirect enum CodeLayout: Sendable {
    case text(String)
    /// A place to break: `flat` when its group stays on one line, a new line at the current
    /// indentation when the group breaks.
    case line(flat: String)
    /// Always a new line. A group holding one never stays on one line.
    case hardLine
    /// Lines inside are indented `levels` more, or fewer when negative.
    case nest(Int, CodeLayout)
    /// On one line when it fits, broken at its own lines when not. Groups inside decide for themselves.
    case group(CodeLayout)
    case concat([CodeLayout])
    /// Text that depends on the enclosing group: `broken` when it breaks, such as a trailing comma,
    /// and `flat` when it stays on one line.
    case choice(broken: String, flat: String)
    /// Writes nothing; text after it doesn't count toward whether a group before it fits. The
    /// shell's cursor methods follow `find(…)` on its last line, and shouldn't make it break.
    case fitsBoundary

    /// Nothing when the group stays on one line.
    static let softLine = CodeLayout.line(flat: "")
    /// A space when the group stays on one line.
    static let spaceLine = CodeLayout.line(flat: " ")
    static let empty = CodeLayout.concat([])

    /// The layout with every group on one line. A hard line stays a line break.
    var flatText: String {
        switch self {
        case .text(let text): text
        case .line(let flat): flat
        case .hardLine: "\n"
        case .nest(_, let inner), .group(let inner): inner.flatText
        case .concat(let parts): parts.map(\.flatText).joined()
        case .choice(_, let flat): flat
        case .fitsBoundary: ""
        }
    }

    static func + (lhs: CodeLayout, rhs: CodeLayout) -> CodeLayout {
        .concat([lhs, rhs])
    }

    static func + (lhs: CodeLayout, rhs: String) -> CodeLayout {
        .concat([lhs, .text(rhs)])
    }

    static func + (lhs: String, rhs: CodeLayout) -> CodeLayout {
        .concat([.text(lhs), rhs])
    }

    /// `items` separated by `separator` and a line, as in `a, b, c`. A trailing separator, when
    /// `trailing` holds, appears only when the group breaks.
    static func separated(_ items: [CodeLayout], separator: String = ",", trailing: Bool = false) -> CodeLayout {
        var parts: [CodeLayout] = []
        for (index, item) in items.enumerated() {
            if index > 0 { parts.append(contentsOf: [.text(separator), .spaceLine]) }
            parts.append(item)
        }
        if trailing, !items.isEmpty { parts.append(.choice(broken: separator, flat: "")) }
        return .concat(parts)
    }

    /// `open`, the items, `close`: `{ a: 1, b: 2 }` on one line, or one item per line indented one
    /// level, with `close` back at the opening line's indentation. `padded` puts a space inside the
    /// brackets on one line (`{ a: 1 }` rather than `[1, 2]`). Empty, it's just `open` and `close`.
    static func bracketed(
        _ open: String,
        _ items: [CodeLayout],
        _ close: String,
        padded: Bool = false,
        trailingComma: Bool = false
    ) -> CodeLayout {
        guard !items.isEmpty else { return .text(open + close) }
        let edge: CodeLayout = padded ? .spaceLine : .softLine
        return .group(.concat([
            .text(open),
            .nest(1, .concat([edge, .separated(items, trailing: trailingComma)])),
            edge,
            .text(close),
        ]))
    }
}

/// Lays out a `CodeLayout` as text: each group goes on one line if it fits in what's left of the
/// width (counting the text after it up to the next place a line may break), and breaks otherwise.
struct CodeRenderer: Sendable {
    /// The line width groups must fit in.
    var width: Int
    /// One level of indentation: spaces, or a tab for Go.
    var indentUnit: String
    /// How wide one level counts as, for a tab.
    var indentColumns: Int

    init(width: Int, indentUnit: String) {
        self.width = width
        self.indentUnit = indentUnit
        indentColumns = indentUnit == "\t" ? 4 : indentUnit.count
    }

    private struct Frame {
        var level: Int
        var broken: Bool
        var layout: CodeLayout
    }

    /// The text of `layout`, which starts at `level`'s indentation. The first line isn't indented
    /// (the caller writes that indentation); later lines are. Lines never end in spaces.
    func render(_ layout: CodeLayout, level: Int) -> String {
        var output = ""
        var column = level * indentColumns
        var stack = [Frame(level: level, broken: true, layout: layout)]
        while let frame = stack.popLast() {
            switch frame.layout {
            case .text(let text):
                output += text
                column += text.count
            case .concat(let parts):
                for part in parts.reversed() {
                    stack.append(Frame(level: frame.level, broken: frame.broken, layout: part))
                }
            case .nest(let levels, let inner):
                stack.append(Frame(level: frame.level + levels, broken: frame.broken, layout: inner))
            case .group(let inner):
                let flat = Frame(level: frame.level, broken: false, layout: inner)
                if !frame.broken || fits(flat, before: stack, in: width - column) {
                    stack.append(flat)
                } else {
                    stack.append(Frame(level: frame.level, broken: true, layout: inner))
                }
            case .line(let flatText):
                if frame.broken {
                    newLine(&output, &column, level: frame.level)
                } else {
                    output += flatText
                    column += flatText.count
                }
            case .hardLine:
                newLine(&output, &column, level: frame.level)
            case .choice(let broken, let flat):
                let text = frame.broken ? broken : flat
                output += text
                column += text.count
            case .fitsBoundary:
                break
            }
        }
        return output
    }

    private func newLine(_ output: inout String, _ column: inout Int, level: Int) {
        while output.last == " " { output.removeLast() }
        let indentation = String(repeating: indentUnit, count: max(level, 0))
        output += "\n" + indentation
        column = max(level, 0) * indentColumns
    }

    /// Whether `next`, laid out on one line, fits in `remaining` columns together with the text
    /// that follows it on the same line: the frames still to come in `rest`, up to their first line.
    private func fits(_ next: Frame, before rest: [Frame], in remaining: Int) -> Bool {
        var remaining = remaining
        var pending = [next]
        var restIndex = rest.count
        while remaining >= 0 {
            let frame: Frame
            if let last = pending.popLast() {
                frame = last
            } else if restIndex > 0 {
                restIndex -= 1
                frame = rest[restIndex]
            } else {
                return true
            }
            switch frame.layout {
            case .text(let text):
                remaining -= text.count
            case .concat(let parts):
                for part in parts.reversed() {
                    pending.append(Frame(level: frame.level, broken: frame.broken, layout: part))
                }
            case .nest(_, let inner), .group(let inner):
                pending.append(Frame(level: frame.level, broken: frame.broken, layout: inner))
            case .line(let flatText):
                if frame.broken { return true }
                remaining -= flatText.count
            case .hardLine:
                // A hard line ends the line after the group, but can't be inside a one-line group.
                return frame.broken
            case .choice(let broken, let flat):
                remaining -= (frame.broken ? broken : flat).count
            case .fitsBoundary:
                return true
            }
        }
        return false
    }
}

/// A program being written line by line: fixed lines at an indentation level, and laid-out
/// statements that may span several lines.
struct CodeProgram {
    let renderer: CodeRenderer
    private var lines: [String] = []

    init(renderer: CodeRenderer) {
        self.renderer = renderer
    }

    /// One line at `level`; an empty string is a blank line.
    mutating func line(_ text: String = "", _ level: Int = 0) {
        lines.append(text.isEmpty ? "" : indentation(level) + text)
    }

    /// A statement laid out from `level`, its continuation lines indented by the layout.
    mutating func statement(_ layout: CodeLayout, _ level: Int = 0) {
        lines.append(indentation(level) + renderer.render(layout, level: level))
    }

    /// Comment lines, each starting with `marker` (`//` or `#`).
    mutating func comments(_ texts: [String], marker: String, _ level: Int = 0) {
        for text in texts { line(marker + " " + text, level) }
    }

    /// The program, ending in a new line.
    var text: String { lines.joined(separator: "\n") + "\n" }

    private func indentation(_ level: Int) -> String {
        String(repeating: renderer.indentUnit, count: level)
    }
}
