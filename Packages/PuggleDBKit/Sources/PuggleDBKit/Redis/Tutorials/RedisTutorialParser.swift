import Foundation

// MARK: Reading tutorials

/// Reads PuggleDB’s tutorial dialect: pages, then blocks line by line, then the text inside them.
enum RedisTutorialParser {
    static func tutorial(_ markdown: String) -> RedisTutorial {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var pageLines: [[String]] = [[]]
        var fence: String?
        for line in lines {
            // A page break inside a code block is code.
            if let open = fence {
                if isFenceClose(line, opening: open) { fence = nil }
                pageLines[pageLines.count - 1].append(line)
                continue
            }
            if let opening = fenceOpening(line) {
                fence = opening.marker
            } else if isPageBreak(line) {
                pageLines.append([])
                continue
            }
            pageLines[pageLines.count - 1].append(line)
        }
        // Empty pages (a page break at the end, or two in a row) are dropped.
        let parsed = pageLines.map { RedisTutorialBlockParser(lines: $0).blocks() }.filter { !$0.isEmpty }
        let pages = parsed.enumerated().map { index, blocks in
            RedisTutorialPage(id: index, title: firstHeading(blocks) ?? "Page \(index + 1)", blocks: blocks)
        }
        return RedisTutorial(title: pages.first.flatMap { firstHeading($0.blocks) } ?? "", pages: pages)
    }

    private static func firstHeading(_ blocks: [RedisTutorialBlock]) -> String? {
        for block in blocks {
            if case .heading(_, let text) = block { return text.map(\.plainText).joined() }
        }
        return nil
    }

    /// `<!-- page -->` alone on a line, in any case and spacing.
    static func isPageBreak(_ line: String) -> Bool {
        let compact = line.lowercased().filter { !$0.isWhitespace }
        return compact == "<!--page-->"
    }

    /// A code fence’s opening: three or more backquotes or tildes (up to three spaces in), and its info string.
    static func fenceOpening(_ line: String) -> (marker: String, info: String)? {
        let indent = line.prefix { $0 == " " }
        guard indent.count <= 3 else { return nil }
        let rest = line.dropFirst(indent.count)
        guard let first = rest.first, first == "`" || first == "~" else { return nil }
        let marker = rest.prefix { $0 == first }
        guard marker.count >= 3 else { return nil }
        let info = rest.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        if first == "`", info.contains("`") { return nil }
        return (String(marker), info)
    }

    /// Whether a line closes a fence opened with `opening`.
    static func isFenceClose(_ line: String, opening: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = opening.first, line.prefix(while: { $0 == " " }).count <= 3 else { return false }
        return trimmed.count >= opening.count && trimmed.allSatisfy { $0 == first }
    }

    /// A runnable block’s info string: `redis`, then optionally `:[…]` or ` […]` parameters, then the label.
    static func redisFence(_ info: String) -> (parameters: RedisScriptParameters, label: String?)? {
        let lowered = info.lowercased()
        guard lowered.hasPrefix("redis") else { return nil }
        var rest = Substring(info.dropFirst(5))
        guard rest.isEmpty || rest.first == ":" || rest.first == " " || rest.first == "\t" || rest.first == "[" else { return nil }
        if rest.first == ":" { rest = rest.dropFirst() }
        rest = rest.drop { $0 == " " || $0 == "\t" }
        var parameters = RedisScriptParameters()
        if rest.first == "[", let close = rest.firstIndex(of: "]") {
            parameters = RedisScriptParameters.parse(String(rest[rest.index(after: rest.startIndex)..<close])).parameters
            rest = rest[rest.index(after: close)...]
        }
        let label = rest.trimmingCharacters(in: .whitespaces)
        return (parameters, label.isEmpty ? nil : label)
    }
}

/// Reads one page’s (or a list item’s, or a quote’s) lines into blocks.
struct RedisTutorialBlockParser {
    let lines: [String]

    func blocks() -> [RedisTutorialBlock] {
        var blocks: [RedisTutorialBlock] = []
        var index = 0
        var paragraph: [String] = []

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            let inlines = RedisTutorialInlineParser.parse(paragraph.joined(separator: "\n"))
            if inlines.count == 1, case .image(let image) = inlines[0] {
                blocks.append(.image(image))
            } else {
                blocks.append(.paragraph(inlines))
            }
            paragraph = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }
            if let opening = RedisTutorialParser.fenceOpening(line) {
                flushParagraph()
                var code: [String] = []
                index += 1
                while index < lines.count, !RedisTutorialParser.isFenceClose(lines[index], opening: opening.marker) {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                let text = code.joined(separator: "\n")
                if let fence = RedisTutorialParser.redisFence(opening.info) {
                    blocks.append(.redis(RedisTutorialCodeBlock(label: fence.label, code: text, parameters: fence.parameters)))
                } else {
                    blocks.append(.code(language: opening.info.split(separator: " ").first.map(String.init) ?? "", text: text))
                }
                continue
            }
            if let heading = Self.heading(line) {
                flushParagraph()
                blocks.append(.heading(level: heading.level, text: RedisTutorialInlineParser.parse(heading.text)))
                index += 1
                continue
            }
            if Self.isRule(line) {
                flushParagraph()
                blocks.append(.rule)
                index += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoted: [String] = []
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    var content = current.dropFirst()
                    if content.first == " " { content = content.dropFirst() }
                    quoted.append(String(content))
                    index += 1
                }
                blocks.append(.quote(RedisTutorialBlockParser(lines: quoted).blocks()))
                continue
            }
            if let marker = Self.listMarker(line) {
                flushParagraph()
                let (list, next) = Self.list(lines, from: index, first: marker)
                blocks.append(list)
                index = next
                continue
            }
            if line.contains("|"), index + 1 < lines.count, Self.isTableDelimiter(lines[index + 1]) {
                flushParagraph()
                let header = Self.cells(line)
                var rows: [[[RedisTutorialInline]]] = []
                index += 2
                while index < lines.count, lines[index].contains("|"), !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(Self.cells(lines[index]).map(RedisTutorialInlineParser.parse))
                    index += 1
                }
                blocks.append(.table(header: header.map(RedisTutorialInlineParser.parse), rows: rows))
                continue
            }
            paragraph.append(line)
            index += 1
        }
        flushParagraph()
        return blocks
    }

    // MARK: Headings, rules and tables

    /// `# Title` to `###### Title`, closing hashes dropped.
    static func heading(_ line: String) -> (level: Int, text: String)? {
        let indent = line.prefix { $0 == " " }
        guard indent.count <= 3 else { return nil }
        let rest = line.dropFirst(indent.count)
        let hashes = rest.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let after = rest.dropFirst(hashes.count)
        guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
        var text = after.trimmingCharacters(in: .whitespaces)
        if let closing = text.range(of: #"\s+#+$"#, options: .regularExpression) {
            text = String(text[..<closing.lowerBound])
        } else if text.allSatisfy({ $0 == "#" }) {
            text = ""
        }
        return (hashes.count, text)
    }

    /// Three or more `-`, `*` or `_` alone on a line.
    static func isRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first } && line.prefix(while: { $0 == " " }).count <= 3
    }

    /// `|---|:--:|` under a table’s header.
    static func isTableDelimiter(_ line: String) -> Bool {
        let cells = self.cells(line)
        return !cells.isEmpty && cells.allSatisfy { cell in
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            return trimmed.count >= 3 && trimmed.allSatisfy { $0 == "-" || $0 == ":" } && trimmed.contains("-")
        }
    }

    /// A table row’s cells, outer pipes dropped (`\|` is a pipe inside a cell).
    static func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|"), !row.hasSuffix("\\|") { row.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in row {
            if escaped {
                current.append(character == "|" ? "|" : "\\" + String(character))
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    // MARK: Lists

    struct ListMarker {
        var ordered: Bool
        var number: Int
        /// The marker character (`-`, `*`, `+`) or the delimiter after the number (`.`, `)`).
        var symbol: Character
        /// Where the item’s text starts.
        var contentIndent: Int
        var text: String
    }

    /// A list item’s marker: `- `, `* `, `+ `, or `1. ` / `1) `, up to three spaces in.
    static func listMarker(_ line: String) -> ListMarker? {
        let indent = line.prefix { $0 == " " }.count
        guard indent <= 3 else { return nil }
        let rest = line.dropFirst(indent)
        if let first = rest.first, "-*+".contains(first) {
            let after = rest.dropFirst()
            guard after.isEmpty || after.first == " " || after.first == "\t" else { return nil }
            if isRule(line) { return nil }
            let spaces = after.prefix { $0 == " " }.count
            return ListMarker(ordered: false, number: 1, symbol: first, contentIndent: indent + 1 + max(1, min(spaces, 4)),
                              text: after.trimmingCharacters(in: .whitespaces))
        }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard (1...9).contains(digits.count), let number = Int(digits) else { return nil }
        let after = rest.dropFirst(digits.count)
        guard let delimiter = after.first, delimiter == "." || delimiter == ")" else { return nil }
        let text = after.dropFirst()
        guard text.isEmpty || text.first == " " || text.first == "\t" else { return nil }
        let spaces = text.prefix { $0 == " " }.count
        return ListMarker(ordered: true, number: number, symbol: delimiter, contentIndent: indent + digits.count + 1 + max(1, min(spaces, 4)),
                          text: text.trimmingCharacters(in: .whitespaces))
    }

    /// A whole list from its first item: items of the same kind, each with the lines indented under it (a nested list,
    /// a code block, more paragraphs), until a line that belongs to neither.
    static func list(_ lines: [String], from start: Int, first: ListMarker) -> (RedisTutorialBlock, Int) {
        var items: [[String]] = []
        var index = start
        var marker = first
        var sawBlank = false
        itemLoop: while true {
            var itemLines = [marker.text]
            index += 1
            var insideFence: String?
            while index < lines.count {
                let line = lines[index]
                let indent = line.prefix { $0 == " " }.count
                if let open = insideFence {
                    if RedisTutorialParser.isFenceClose(String(line.dropFirst(min(indent, marker.contentIndent))), opening: open) { insideFence = nil }
                    itemLines.append(String(line.dropFirst(min(indent, marker.contentIndent))))
                    index += 1
                    continue
                }
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    itemLines.append("")
                    sawBlank = true
                    index += 1
                    continue
                }
                if indent >= marker.contentIndent {
                    let content = String(line.dropFirst(marker.contentIndent))
                    if let opening = RedisTutorialParser.fenceOpening(content) { insideFence = opening.marker }
                    itemLines.append(content)
                    sawBlank = false
                    index += 1
                    continue
                }
                if let next = listMarker(line), next.ordered == first.ordered, next.symbol == first.symbol {
                    items.append(itemLines)
                    marker = next
                    sawBlank = false
                    continue itemLoop
                }
                // A line that isn’t indented continues the item’s paragraph, unless a blank line or another block came first.
                if !sawBlank, heading(line) == nil, listMarker(line) == nil, RedisTutorialParser.fenceOpening(line) == nil,
                   !line.trimmingCharacters(in: .whitespaces).hasPrefix(">"), !isRule(line) {
                    itemLines.append(line.trimmingCharacters(in: .whitespaces))
                    index += 1
                    continue
                }
                break
            }
            items.append(itemLines)
            break
        }
        let parsed = items.map { item -> [RedisTutorialBlock] in
            var trimmed = item
            while trimmed.last?.isEmpty == true { trimmed.removeLast() }
            return RedisTutorialBlockParser(lines: trimmed).blocks()
        }
        return (.list(ordered: first.ordered, start: first.number, items: parsed), index)
    }
}

// MARK: Text inside blocks

/// Reads the text inside a block: code spans, images, links, `**strong**` and `*emphasis*` (or with underscores),
/// autolinks, backslash escapes and line breaks.
struct RedisTutorialInlineParser {
    private let characters: [Character]

    private init(_ text: String) {
        characters = Array(text)
    }

    static func parse(_ text: String) -> [RedisTutorialInline] {
        merge(RedisTutorialInlineParser(text).parse(0..<Array(text).count))
    }

    /// Joins neighboring text runs.
    private static func merge(_ inlines: [RedisTutorialInline]) -> [RedisTutorialInline] {
        var result: [RedisTutorialInline] = []
        for inline in inlines {
            if case .text(let next) = inline, case .text(let previous)? = result.last {
                result[result.count - 1] = .text(previous + next)
            } else {
                result.append(inline)
            }
        }
        return result
    }

    private func parse(_ range: Range<Int>) -> [RedisTutorialInline] {
        var result: [RedisTutorialInline] = []
        var text = ""
        var index = range.lowerBound
        func flush() {
            if !text.isEmpty { result.append(.text(text)) }
            text = ""
        }
        while index < range.upperBound {
            let character = characters[index]
            switch character {
            case "\\":
                if index + 1 < range.upperBound {
                    let next = characters[index + 1]
                    if next == "\n" {
                        flush()
                        result.append(.lineBreak)
                        index += 2
                        continue
                    }
                    if next.isPunctuation || next.isSymbol {
                        text.append(next)
                        index += 2
                        continue
                    }
                }
                text.append(character)
                index += 1
            case "\n":
                // Two spaces before a line break keep it; otherwise it’s a space.
                if text.hasSuffix("  ") {
                    while text.hasSuffix(" ") { text.removeLast() }
                    flush()
                    result.append(.lineBreak)
                } else {
                    while text.hasSuffix(" ") { text.removeLast() }
                    text.append(" ")
                }
                index += 1
                while index < range.upperBound, characters[index] == " " { index += 1 }
            case "`":
                let run = runLength(of: "`", at: index, limit: range.upperBound)
                if let close = findRun(of: "`", length: run, from: index + run, limit: range.upperBound) {
                    flush()
                    var code = String(characters[(index + run)..<close]).replacingOccurrences(of: "\n", with: " ")
                    if code.hasPrefix(" "), code.hasSuffix(" "), code.count > 2 { code = String(code.dropFirst().dropLast()) }
                    result.append(.code(code))
                    index = close + run
                } else {
                    text += String(repeating: "`", count: run)
                    index += run
                }
            case "!" where index + 1 < range.upperBound && characters[index + 1] == "[":
                if let (label, target, end) = linkParts(at: index + 1, limit: range.upperBound) {
                    flush()
                    let (path, title) = Self.splitTitle(target)
                    result.append(.image(RedisTutorialImage(path: path, alt: plainText(label), title: title)))
                    index = end
                } else {
                    text.append(character)
                    index += 1
                }
            case "[":
                if let (label, target, end) = linkParts(at: index, limit: range.upperBound) {
                    flush()
                    let (url, _) = Self.splitTitle(target)
                    let inner = parse(label)
                    result.append(.link(text: Self.merge(inner), target: RedisTutorialLink(url)))
                    index = end
                } else {
                    text.append(character)
                    index += 1
                }
            case "<":
                if let close = characters[index..<range.upperBound].firstIndex(of: ">") {
                    let inside = String(characters[(index + 1)..<close])
                    if !inside.contains(" "), inside.contains(":"), !inside.hasPrefix("!--") {
                        flush()
                        result.append(.link(text: [.text(inside)], target: RedisTutorialLink(inside)))
                        index = close + 1
                        continue
                    }
                }
                text.append(character)
                index += 1
            case "*", "_":
                let run = runLength(of: character, at: index, limit: range.upperBound)
                let length = min(run, 2)
                let canOpen = index + run < range.upperBound && !characters[index + run].isWhitespace
                    && (character == "*" || index == range.lowerBound || !characters[index - 1].isLetter && !characters[index - 1].isNumber)
                if canOpen, let close = closing(character, length: length, from: index + length, limit: range.upperBound) {
                    flush()
                    let inner = Self.merge(parse((index + length)..<close))
                    result.append(length == 2 ? .strong(inner) : .emphasis(inner))
                    index = close + length
                } else {
                    text.append(character)
                    index += 1
                }
            default:
                text.append(character)
                index += 1
            }
        }
        flush()
        return result
    }

    private func runLength(of character: Character, at index: Int, limit: Int) -> Int {
        var end = index
        while end < limit, characters[end] == character { end += 1 }
        return end - index
    }

    /// Where a run of exactly `length` of a character starts, from `start`.
    private func findRun(of character: Character, length: Int, from start: Int, limit: Int) -> Int? {
        var index = start
        while index < limit {
            if characters[index] == character {
                let run = runLength(of: character, at: index, limit: limit)
                if run == length { return index }
                index += run
            } else {
                index += 1
            }
        }
        return nil
    }

    /// The closing delimiter for emphasis: the same character `length` times, not after a space, and for `_` not
    /// inside a word.
    private func closing(_ character: Character, length: Int, from start: Int, limit: Int) -> Int? {
        var index = start
        while index < limit {
            if characters[index] == "`", let close = findRun(of: "`", length: runLength(of: "`", at: index, limit: limit),
                                                            from: index + runLength(of: "`", at: index, limit: limit), limit: limit) {
                index = close + runLength(of: "`", at: close, limit: limit)
                continue
            }
            if characters[index] == "\\" {
                index += 2
                continue
            }
            if characters[index] == character {
                let run = runLength(of: character, at: index, limit: limit)
                let afterSpace = characters[index - 1].isWhitespace
                let beforeWord = index + run < limit && (characters[index + run].isLetter || characters[index + run].isNumber)
                if run >= length, !afterSpace, index > start, character == "*" || !beforeWord {
                    // A longer run closes at its end, so `***a***` nests.
                    return index + run - length
                }
                index += run
                continue
            }
            index += 1
        }
        return nil
    }

    /// `[label](target)` from the `[`: the label’s range, the target, and where the link ends.
    private func linkParts(at open: Int, limit: Int) -> (Range<Int>, String, Int)? {
        var depth = 0
        var index = open
        var closeBracket: Int?
        while index < limit {
            switch characters[index] {
            case "\\": index += 1
            case "[": depth += 1
            case "]":
                depth -= 1
                if depth == 0 { closeBracket = index }
            default: break
            }
            if closeBracket != nil { break }
            index += 1
        }
        guard let closeBracket, closeBracket + 1 < limit, characters[closeBracket + 1] == "(" else { return nil }
        var parenDepth = 0
        index = closeBracket + 1
        while index < limit {
            if characters[index] == "(" { parenDepth += 1 }
            if characters[index] == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    let target = String(characters[(closeBracket + 2)..<index]).trimmingCharacters(in: .whitespaces)
                    return ((open + 1)..<closeBracket, target, index + 1)
                }
            }
            index += 1
        }
        return nil
    }

    /// A link target and its optional `"title"`.
    private static func splitTitle(_ target: String) -> (String, String?) {
        var url = target
        var title: String?
        if let quote = target.firstIndex(of: "\""), target.hasSuffix("\""), quote < target.index(before: target.endIndex) {
            title = String(target[target.index(after: quote)..<target.index(before: target.endIndex)])
            url = target[..<quote].trimmingCharacters(in: .whitespaces)
        }
        if url.hasPrefix("<"), url.hasSuffix(">") { url = String(url.dropFirst().dropLast()) }
        return (url, title)
    }

    /// A label’s text without its formatting, for an image’s alt text.
    private func plainText(_ range: Range<Int>) -> String {
        parse(range).map(\.plainText).joined()
    }
}
