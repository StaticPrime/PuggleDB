import Foundation

/// XML laid out for reading in an editor: an element a line, indented two spaces a level. An element that holds text
/// keeps its content exactly as it was, on its line, so nothing that means anything changes; only the white space
/// between elements does, which SQL Server drops when it stores `xml` anyway. Text that doesn’t read as XML, or asks
/// for its white space to be kept (`xml:space`), comes back as it was.
enum SQLServerXMLText {
    /// The XML laid out, or the text as it was.
    static func laidOut(_ text: String) -> String {
        guard !text.contains("xml:space") else { return text }
        let bytes = Array(text.utf8)
        guard let nodes = parse(bytes) else { return text }
        let shown = nodes.filter { !$0.isBlank(in: bytes) }
        guard !shown.contains(where: { if case .text = $0.kind { return true } else { return false } }) else { return text }
        var lines: [String] = []
        for node in shown { render(node, depth: 0, bytes: bytes, into: &lines) }
        return lines.joined(separator: "\n")
    }

    // MARK: Nodes

    /// An element, text, CDATA section, or comment, processing instruction or declaration, by where it is in the bytes.
    private struct Node {
        /// What a node is.
        enum Kind {
            case element(children: [Node], startTagEnd: Int, endTagStart: Int?)
            case text
            case cdata
            /// A comment, processing instruction or declaration.
            case other
        }

        /// What the node is.
        var kind: Kind
        /// Where the node starts and ends in the text’s bytes.
        var range: Range<Int>

        /// Text that’s only white space.
        func isBlank(in bytes: [UInt8]) -> Bool {
            guard case .text = kind else { return false }
            return bytes[range].allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        }
    }

    /// Appends a node’s lines, indented for its depth.
    private static func render(_ node: Node, depth: Int, bytes: [UInt8], into lines: inout [String]) {
        let indent = String(repeating: "  ", count: depth)
        guard case .element(let children, let startTagEnd, let endTagStart) = node.kind, let endTagStart else {
            lines.append(indent + string(bytes[node.range]))
            return
        }
        let holdsText = children.contains { child in
            switch child.kind {
            case .cdata: true
            case .text: !child.isBlank(in: bytes)
            default: false
            }
        }
        let shown = children.filter { !$0.isBlank(in: bytes) }
        if holdsText || shown.isEmpty {
            lines.append(indent + string(bytes[node.range]))
            return
        }
        lines.append(indent + string(bytes[node.range.lowerBound..<startTagEnd]))
        for child in shown { render(child, depth: depth + 1, bytes: bytes, into: &lines) }
        lines.append(indent + string(bytes[endTagStart..<node.range.upperBound]))
    }

    /// UTF-8 bytes as text.
    private static func string(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Parsing

    /// The text’s nodes, or nil when its tags don’t balance.
    private static func parse(_ bytes: [UInt8]) -> [Node]? {
        // Open elements: their start, where their start tag ends, their name and the children so far.
        var stack: [(start: Int, startTagEnd: Int, name: ArraySlice<UInt8>, children: [Node])] = []
        var top: [Node] = []
        var index = 0
        func add(_ node: Node) {
            if stack.isEmpty { top.append(node) } else { stack[stack.count - 1].children.append(node) }
        }
        func find(_ marker: String, from start: Int) -> Int? {
            let pattern = Array(marker.utf8)
            var position = start
            while position + pattern.count <= bytes.count {
                if bytes[position..<position + pattern.count].elementsEqual(pattern) { return position + pattern.count }
                position += 1
            }
            return nil
        }
        func starts(_ marker: String, at position: Int) -> Bool {
            let pattern = Array(marker.utf8)
            return position + pattern.count <= bytes.count && bytes[position..<position + pattern.count].elementsEqual(pattern)
        }

        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "<") else {
                var end = index
                while end < bytes.count, bytes[end] != UInt8(ascii: "<") { end += 1 }
                add(Node(kind: .text, range: index..<end))
                index = end
                continue
            }
            if starts("<!--", at: index) {
                guard let end = find("-->", from: index + 4) else { return nil }
                add(Node(kind: .other, range: index..<end))
                index = end
            } else if starts("<![CDATA[", at: index) {
                guard let end = find("]]>", from: index + 9) else { return nil }
                add(Node(kind: .cdata, range: index..<end))
                index = end
            } else if starts("<?", at: index) {
                guard let end = find("?>", from: index + 2) else { return nil }
                add(Node(kind: .other, range: index..<end))
                index = end
            } else if starts("<!", at: index) {
                guard let end = find(">", from: index + 2) else { return nil }
                add(Node(kind: .other, range: index..<end))
                index = end
            } else if starts("</", at: index) {
                guard let end = find(">", from: index + 2), let open = stack.popLast() else { return nil }
                var nameEnd = end - 1
                while nameEnd > index + 2, bytes[nameEnd - 1] == 0x20 || bytes[nameEnd - 1] == 0x09 || bytes[nameEnd - 1] == 0x0A || bytes[nameEnd - 1] == 0x0D {
                    nameEnd -= 1
                }
                guard bytes[(index + 2)..<nameEnd].elementsEqual(open.name) else { return nil }
                add(Node(kind: .element(children: open.children, startTagEnd: open.startTagEnd, endTagStart: index), range: open.start..<end))
                index = end
            } else {
                // A start tag: up to the '>' outside quotes.
                var position = index + 1
                var quote: UInt8?
                while position < bytes.count {
                    let byte = bytes[position]
                    if let open = quote {
                        if byte == open { quote = nil }
                    } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                        quote = byte
                    } else if byte == UInt8(ascii: ">") {
                        break
                    }
                    position += 1
                }
                guard position < bytes.count else { return nil }
                let end = position + 1
                var nameEnd = index + 1
                while nameEnd < position, ![0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "/"), UInt8(ascii: ">")].contains(bytes[nameEnd]) { nameEnd += 1 }
                guard nameEnd > index + 1 else { return nil }
                if bytes[position - 1] == UInt8(ascii: "/") {
                    add(Node(kind: .element(children: [], startTagEnd: end, endTagStart: nil), range: index..<end))
                } else {
                    stack.append((index, end, bytes[(index + 1)..<nameEnd], []))
                }
                index = end
            }
        }
        return stack.isEmpty ? top : nil
    }
}
