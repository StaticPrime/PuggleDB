import Foundation

/// Document paths as people type them in the builder and read them in the item views: names joined by dots and list
/// positions in brackets (`address.city`, `items[0].sku`). A name with a dot, a bracket or a double quote in it, or with
/// spaces at either end, is written in double quotes with each quote doubled (`"first.name"`), so every path has one
/// text and every text one path.
///
/// This is for people only: requests never carry it. The expression writer aliases every name, whatever it holds.
public enum DynamoDBPathText {
    /// The path's text: `address.city`, `items[0]`, `"order.date"`.
    public static func text(_ path: DynamoDBAttributePath) -> String {
        var text = ""
        for (offset, element) in path.elements.enumerated() {
            switch element {
            case .name(let name):
                if offset > 0 { text += "." }
                text += quotedIfNeeded(name)
            case .index(let index):
                text += "[\(index)]"
            }
        }
        return text
    }

    /// A name as a path's text writes it: bare, or in double quotes when it would read as more than one step.
    public static func quotedIfNeeded(_ name: String) -> String {
        let needsQuotes = name.isEmpty || name.contains { $0 == "." || $0 == "[" || $0 == "]" || $0 == "\"" }
            || name.first?.isWhitespace == true || name.last?.isWhitespace == true
        guard needsQuotes else { return name }
        return "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// The path a text writes; nil when it's empty or doesn't read: a step with no name, a position that isn't a whole
    /// number, a quote left open, more than 32 dereferences.
    public static func path(_ text: String) -> DynamoDBAttributePath? {
        let characters = Array(text.trimmingCharacters(in: .whitespaces))
        guard !characters.isEmpty else { return nil }
        var elements: [DynamoDBAttributePath.Element] = []
        var index = 0
        var expectsName = true
        while index < characters.count {
            if expectsName {
                guard let (name, next) = readName(characters, from: index) else { return nil }
                elements.append(.name(name))
                index = next
                expectsName = false
                continue
            }
            switch characters[index] {
            case ".":
                index += 1
                expectsName = true
            case "[":
                guard let close = characters[index...].firstIndex(of: "]") else { return nil }
                let digits = String(characters[(index + 1)..<close]).trimmingCharacters(in: .whitespaces)
                guard !digits.isEmpty, digits.allSatisfy(\.isASCIIDigit), let position = Int(digits) else { return nil }
                elements.append(.index(position))
                index = close + 1
            default:
                return nil
            }
        }
        guard !expectsName, let path = DynamoDBAttributePath(elements: elements),
              path.dereferenceCount <= DynamoDBAttributePath.maximumDereferences else { return nil }
        return path
    }

    /// A name at `start`: quoted, or bare up to the next dot or bracket. Nil for an empty name or an open quote.
    private static func readName(_ characters: [Character], from start: Int) -> (String, Int)? {
        guard start < characters.count else { return nil }
        if characters[start] == "\"" {
            var name = ""
            var index = start + 1
            while index < characters.count {
                if characters[index] == "\"" {
                    if index + 1 < characters.count, characters[index + 1] == "\"" {
                        name.append("\"")
                        index += 2
                        continue
                    }
                    return name.isEmpty ? nil : (name, index + 1)
                }
                name.append(characters[index])
                index += 1
            }
            return nil
        }
        var index = start
        while index < characters.count, characters[index] != ".", characters[index] != "[", characters[index] != "]" {
            index += 1
        }
        let name = String(characters[start..<index]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty || name.contains("\"") ? nil : (name, index)
    }
}

