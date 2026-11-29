import Foundation

/// One step from a JSON document's root to a value: an object member or an array position.
enum RedisSampleJSONStep: Hashable {
    case key(String)
    case index(Int)
}

/// Where a value sits in a document: the steps from the root.
typealias RedisSampleJSONLocation = [RedisSampleJSONStep]

/// A path into a JSON document: JSONPath (`$`, `$.a.b`, `$.a[0]`, `$["a"]`, `$.a[*]`, `$..a`, `$.a[1:3]`), which
/// can match many values, or the legacy form (`.`, `.a.b`, `a[0]`), which names one.
struct RedisSampleJSONPath: Sendable {
    indirect enum Selector: Sendable {
        case keys([String])
        case indexes([Int])
        case slice(start: Int?, end: Int?, step: Int?)
        case wildcard
        case descendants(Selector)
    }

    let text: String
    /// Written without a leading `$`: one value, errors when it's missing.
    let isLegacy: Bool
    let selectors: [Selector]

    /// The root, as a command without a path means it (the legacy `.`).
    static let legacyRoot = RedisSampleJSONPath(text: ".", isLegacy: true, selectors: [])

    var isRoot: Bool { selectors.isEmpty }

    /// Reads a path, or returns the message Redis's JSON module gives for one it can't read.
    static func parse(_ data: Data) -> Result<RedisSampleJSONPath, RedisSampleJSONParseError> {
        let text = RedisSampleText.string(data)
        var reader = Reader(Array(text.unicodeScalars))
        if text.hasPrefix("$") {
            reader.index = 1
            switch reader.selectors(legacy: false) {
            case .success(let selectors): return .success(RedisSampleJSONPath(text: text, isLegacy: false, selectors: selectors))
            case .failure(let error): return .failure(error)
            }
        }
        if text == "." || text.isEmpty { return .success(RedisSampleJSONPath(text: text, isLegacy: true, selectors: [])) }
        if !text.hasPrefix("."), !text.hasPrefix("[") { reader.implicitDot = true }
        switch reader.selectors(legacy: true) {
        case .success(let selectors): return .success(RedisSampleJSONPath(text: text, isLegacy: true, selectors: selectors))
        case .failure(let error): return .failure(error)
        }
    }

    private struct Reader {
        let scalars: [Unicode.Scalar]
        var index = 0
        var implicitDot = false

        /// A reader over a path's characters.
        init(_ scalars: [Unicode.Scalar]) {
            self.scalars = scalars
        }

        private var current: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

        /// The error for an unexpected character, naming what could come there.
        private func failure(_ expected: String) -> RedisSampleJSONParseError {
            RedisSampleJSONParseError(message: "Error occurred at position \(index), Error at position \(index): expected one of the following: \(expected)")
        }

        /// Whether a character can be part of a dotted member name.
        private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
            !(scalar == "." || scalar == "[" || scalar == "]" || scalar == " " || scalar == "\"" || scalar == "'" || scalar == "," || scalar == "*")
        }

        /// Reads a dotted member name.
        private mutating func name() -> String? {
            let start = index
            while let scalar = current, Self.isNameScalar(scalar) { index += 1 }
            guard index > start else { return nil }
            var text = ""
            text.unicodeScalars.append(contentsOf: scalars[start..<index])
            return text
        }

        /// Reads the steps after the root.
        mutating func selectors(legacy: Bool) -> Result<[Selector], RedisSampleJSONParseError> {
            var result: [Selector] = []
            if implicitDot {
                guard let first = name() else { return .failure(failure("<string>, '*'")) }
                result.append(.keys([first]))
            }
            while let scalar = current {
                if scalar == "." {
                    index += 1
                    var recursive = false
                    if current == "." {
                        guard !legacy else { return .failure(failure("<string>")) }
                        recursive = true
                        index += 1
                    }
                    let selector: Selector
                    if current == "*" {
                        index += 1
                        selector = .wildcard
                    } else if current == "[", recursive {
                        switch bracket() {
                        case .success(let inner): selector = inner
                        case .failure(let error): return .failure(error)
                        }
                    } else if let key = name() {
                        selector = .keys([key])
                    } else if legacy, current == nil, result.isEmpty {
                        break
                    } else {
                        return .failure(failure("<string>, '*'"))
                    }
                    result.append(recursive ? .descendants(selector) : selector)
                } else if scalar == "[" {
                    switch bracket() {
                    case .success(let selector): result.append(selector)
                    case .failure(let error): return .failure(error)
                    }
                } else {
                    return .failure(failure("'.', '['"))
                }
            }
            return .success(result)
        }

        /// Moves past spaces inside brackets.
        private mutating func skipSpaces() {
            while current == " " { index += 1 }
        }

        /// Reads a quoted member name.
        private mutating func quoted() -> String? {
            guard let quote = current, quote == "\"" || quote == "'" else { return nil }
            index += 1
            var text = ""
            while let scalar = current {
                index += 1
                if scalar == quote { return text }
                if scalar == "\\", let next = current {
                    index += 1
                    switch next {
                    case "n": text += "\n"
                    case "t": text += "\t"
                    case "r": text += "\r"
                    default: text.unicodeScalars.append(next)
                    }
                } else {
                    text.unicodeScalars.append(scalar)
                }
            }
            return nil
        }

        /// Reads an integer, with an optional minus sign.
        private mutating func integer() -> Int? {
            let start = index
            if current == "-" { index += 1 }
            while let scalar = current, scalar.properties.numericType != nil, scalar.isASCII { index += 1 }
            var text = ""
            text.unicodeScalars.append(contentsOf: scalars[start..<index])
            guard let value = Int(text) else {
                index = start
                return nil
            }
            return value
        }

        /// Reads a bracketed step: names, positions, a slice or `*`.
        private mutating func bracket() -> Result<Selector, RedisSampleJSONParseError> {
            index += 1
            skipSpaces()
            let expected = "'<string>[,<string>,...]', '<number>', ['start:end:steps'], '*'"
            if current == "*" {
                index += 1
                skipSpaces()
                guard current == "]" else { return .failure(failure("']'")) }
                index += 1
                return .success(.wildcard)
            }
            if current == "\"" || current == "'" {
                var keys: [String] = []
                while true {
                    skipSpaces()
                    guard let key = quoted() else { return .failure(failure(expected)) }
                    keys.append(key)
                    skipSpaces()
                    if current == "," {
                        index += 1
                        continue
                    }
                    guard current == "]" else { return .failure(failure("',', ']'")) }
                    index += 1
                    return .success(.keys(keys))
                }
            }
            var first: Int?
            if current != ":" {
                guard let value = integer() else { return .failure(failure(expected)) }
                first = value
            }
            skipSpaces()
            if current == ":" {
                index += 1
                skipSpaces()
                let end = current == "]" || current == ":" ? nil : integer()
                skipSpaces()
                var step: Int?
                if current == ":" {
                    index += 1
                    skipSpaces()
                    step = current == "]" ? nil : integer()
                }
                skipSpaces()
                guard current == "]" else { return .failure(failure("']'")) }
                index += 1
                return .success(.slice(start: first, end: end, step: step))
            }
            var indexes = [first ?? 0]
            while current == "," {
                index += 1
                skipSpaces()
                guard let value = integer() else { return .failure(failure("'<number>'")) }
                indexes.append(value)
                skipSpaces()
            }
            guard current == "]" else { return .failure(failure("',', ']'")) }
            index += 1
            return .success(.indexes(indexes))
        }
    }

    // MARK: Matching

    /// The locations of every value the path matches, in document order.
    func locations(in root: RedisSampleJSONValue) -> [RedisSampleJSONLocation] {
        var current: [(RedisSampleJSONLocation, RedisSampleJSONValue)] = [([], root)]
        for selector in selectors {
            var next: [(RedisSampleJSONLocation, RedisSampleJSONValue)] = []
            for (location, value) in current { Self.apply(selector, to: value, at: location, into: &next) }
            current = next
        }
        return current.map(\.0)
    }

    /// Adds the values one step selects from a value.
    private static func apply(_ selector: Selector, to value: RedisSampleJSONValue, at location: RedisSampleJSONLocation,
                              into result: inout [(RedisSampleJSONLocation, RedisSampleJSONValue)]) {
        switch selector {
        case .keys(let keys):
            guard case .object(let object) = value else { return }
            for key in keys {
                if let child = object[key] { result.append((location + [.key(key)], child)) }
            }
        case .indexes(let indexes):
            guard case .array(let elements) = value else { return }
            for index in indexes {
                let resolved = index < 0 ? elements.count + index : index
                if resolved >= 0, resolved < elements.count { result.append((location + [.index(resolved)], elements[resolved])) }
            }
        case .slice(let start, let end, let step):
            guard case .array(let elements) = value else { return }
            let count = elements.count
            let stride = step ?? 1
            guard stride > 0 else { return }
            func resolve(_ bound: Int?, _ fallback: Int) -> Int {
                guard let bound else { return fallback }
                return bound < 0 ? max(count + bound, 0) : min(bound, count)
            }
            var position = resolve(start, 0)
            let stop = resolve(end, count)
            while position < stop {
                result.append((location + [.index(position)], elements[position]))
                position += stride
            }
        case .wildcard:
            switch value {
            case .object(let object):
                for member in object.members { result.append((location + [.key(member.key)], member.value)) }
            case .array(let elements):
                for (index, element) in elements.enumerated() { result.append((location + [.index(index)], element)) }
            default:
                break
            }
        case .descendants(let inner):
            apply(inner, to: value, at: location, into: &result)
            switch value {
            case .object(let object):
                for member in object.members { apply(.descendants(inner), to: member.value, at: location + [.key(member.key)], into: &result) }
            case .array(let elements):
                for (index, element) in elements.enumerated() { apply(.descendants(inner), to: element, at: location + [.index(index)], into: &result) }
            default:
                break
            }
        }
    }

    /// Where `JSON.SET` writes: every match, plus a new member when the path ends in one name and its parent is an
    /// object without it. An index past an array's end is an error, as with a real server.
    func setTargets(in root: RedisSampleJSONValue) -> Result<[RedisSampleJSONLocation], RedisSampleJSONParseError> {
        let matches = locations(in: root)
        guard let last = selectors.last else { return .success(matches) }
        let parentPath = RedisSampleJSONPath(text: text, isLegacy: isLegacy, selectors: Array(selectors.dropLast()))
        var targets = matches
        for parent in parentPath.locations(in: root) {
            guard let value = root.value(at: parent[...]) else { continue }
            switch (last, value) {
            case (.keys(let keys), .object(let object)) where keys.count == 1:
                if object[keys[0]] == nil { targets.append(parent + [.key(keys[0])]) }
            case (.indexes(let indexes), .array(let elements)):
                for index in indexes {
                    let resolved = index < 0 ? elements.count + index : index
                    if resolved < 0 || resolved >= elements.count { return .failure(RedisSampleJSONParseError(message: "ERR array index out of range")) }
                }
            default:
                break
            }
        }
        return .success(targets)
    }
}

// MARK: Reading and changing values by location

extension RedisSampleJSONObject {
    /// Changes a member's value in place (without moving it); nil when there's no such member.
    mutating func modify<T>(_ key: String, _ body: (inout RedisSampleJSONValue) -> T) -> T? {
        guard self[key] != nil else { return nil }
        var value = self[key] ?? .null
        let result = body(&value)
        self[key] = value
        return result
    }
}

extension RedisSampleJSONValue {
    /// The value at a location, nil when it isn't there.
    func value(at location: ArraySlice<RedisSampleJSONStep>) -> RedisSampleJSONValue? {
        guard let step = location.first else { return self }
        switch (step, self) {
        case (.key(let key), .object(let object)): return object[key]?.value(at: location.dropFirst())
        case (.index(let index), .array(let elements)) where elements.indices.contains(index):
            return elements[index].value(at: location.dropFirst())
        default: return nil
        }
    }

    /// Runs `body` on the value at `location`, or on a new member at its end when `creating`; false when it isn't
    /// there.
    @discardableResult
    mutating func update(at location: ArraySlice<RedisSampleJSONStep>, creating: Bool = false,
                         _ body: (inout RedisSampleJSONValue) -> Void) -> Bool {
        guard let step = location.first else {
            body(&self)
            return true
        }
        let rest = location.dropFirst()
        switch (step, self) {
        case (.key(let key), .object(var object)):
            self = .null
            defer { self = .object(object) }
            if rest.isEmpty, creating, object[key] == nil {
                var value = RedisSampleJSONValue.null
                body(&value)
                object[key] = value
                return true
            }
            return object.modify(key) { $0.update(at: rest, creating: creating, body) } ?? false
        case (.index(let index), .array(var elements)) where elements.indices.contains(index):
            self = .null
            defer { self = .array(elements) }
            return elements[index].update(at: rest, creating: creating, body)
        default:
            return false
        }
    }

    /// Removes the value at `location` (not the root); false when it isn't there.
    @discardableResult
    mutating func remove(at location: ArraySlice<RedisSampleJSONStep>) -> Bool {
        guard let last = location.last else { return false }
        var removed = false
        update(at: location.dropLast()) { parent in
            switch (last, parent) {
            case (.key(let key), .object(var object)):
                guard object[key] != nil else { return }
                parent = .null
                object[key] = nil
                parent = .object(object)
                removed = true
            case (.index(let index), .array(var elements)) where elements.indices.contains(index):
                parent = .null
                elements.remove(at: index)
                parent = .array(elements)
                removed = true
            default:
                break
            }
        }
        return removed
    }
}
