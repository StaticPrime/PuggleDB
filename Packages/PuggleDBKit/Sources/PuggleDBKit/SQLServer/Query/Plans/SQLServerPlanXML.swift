import Foundation

/// A showplan document read into a tree of elements: local names (whatever namespace prefix they carry), attributes and
/// children in document order. Text between elements is left out (showplans keep everything in attributes), and external
/// entities are never fetched.
struct SQLServerPlanXML {
    /// One element.
    struct Element: Sendable {
        var name: String
        var attributes: [String: String]
        var children: [Element]

        /// An element with its attributes and children.
        init(name: String, attributes: [String: String] = [:], children: [Element] = []) {
            self.name = name
            self.attributes = attributes
            self.children = children
        }

        /// The first child with this name.
        func child(_ name: String) -> Element? {
            children.first { $0.name == name }
        }

        /// Every child with this name, in order.
        func children(_ name: String) -> [Element] {
            children.filter { $0.name == name }
        }

        /// The element at the end of a path of child names.
        func path(_ names: String...) -> Element? {
            var element: Element? = self
            for name in names { element = element?.child(name) }
            return element
        }

        /// Every element with this name below this one, depth first, without looking inside the ones it finds.
        func descendants(_ name: String, stoppingAt stops: Set<String> = []) -> [Element] {
            var found: [Element] = []
            for child in children {
                if child.name == name {
                    found.append(child)
                } else if !stops.contains(child.name) {
                    found += child.descendants(name, stoppingAt: stops)
                }
            }
            return found
        }

        subscript(_ attribute: String) -> String? {
            attributes[attribute]
        }

        /// An attribute as a number; nil when it’s missing or isn’t one.
        func double(_ attribute: String) -> Double? {
            attributes[attribute].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        }

        /// An attribute as a whole number; nil when it’s missing or isn’t one.
        func int(_ attribute: String) -> Int? {
            attributes[attribute].flatMap { text in Int(text) ?? Double(text).flatMap { $0.isFinite ? Int(exactly: $0.rounded()) : nil } }
        }

        /// An attribute as a flag: `1` and `true` are true, `0` and `false` false; nil otherwise.
        func flag(_ attribute: String) -> Bool? {
            switch attributes[attribute]?.lowercased() {
            case "1", "true": true
            case "0", "false": false
            default: nil
            }
        }
    }

    /// Reads a document; throws a sentence when it isn’t XML that can be read.
    static func parse(_ text: String) throws -> Element {
        let builder = Builder()
        let parser = XMLParser(data: Data(text.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        guard parser.parse(), let root = builder.root else {
            let line = parser.lineNumber
            throw SQLServerPlanError("The plan isn’t XML that can be read" + (line > 0 ? " (line \(line))" : "") + ".")
        }
        return root
    }

    /// Builds the tree as the parser reports elements.
    private final class Builder: NSObject, XMLParserDelegate {
        var stack: [Element] = []
        var root: Element?

        /// Starts an element.
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            stack.append(Element(name: elementName, attributes: attributeDict))
        }

        /// Ends the current element, adding it to its parent (or making it the root).
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            guard let element = stack.popLast() else { return }
            if stack.isEmpty {
                root = element
            } else {
                stack[stack.count - 1].children.append(element)
            }
        }
    }
}

/// A plan PuggleDB couldn’t read, in a sentence.
public struct SQLServerPlanError: LocalizedError, Hashable, Sendable {
    /// The sentence that says what’s wrong.
    public var message: String

    /// An error that says `message`.
    public init(_ message: String) {
        self.message = message
    }

    /// The sentence, as errors show it.
    public var errorDescription: String? { message }
}
