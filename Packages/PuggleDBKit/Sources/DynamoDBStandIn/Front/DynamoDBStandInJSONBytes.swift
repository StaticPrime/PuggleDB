import Foundation

/// Edits to a JSON body made on its bytes, leaving every other byte as it was: for the members the front adds to or
/// takes out of data-plane bodies (`ReturnConsumedCapacity`, `ConsumedCapacity`), whose items must reach DynamoDB local
/// and the caller exactly as they were sent.
package enum DynamoDBStandInJSONBytes {
    /// One member of an object: its key as written between the quotes, the whole member (key to the end of the value)
    /// and the value.
    package struct Member: Sendable, Hashable {
        package var key: String
        package var member: Range<Int>
        package var value: Range<Int>
    }

    /// The members of the top-level object in `data`; nil when it isn't an object or isn't well formed.
    package static func members(_ data: Data) -> [Member]? {
        let bytes = [UInt8](data)
        guard let start = skipSpace(bytes, 0), start < bytes.count else { return nil }
        return members(bytes, objectAt: start)
    }

    /// The top-level member `name`'s value, as bytes; nil when there's none.
    package static func value(of name: String, in data: Data) -> Data? {
        guard let member = members(data)?.first(where: { $0.key == name }) else { return nil }
        return Data([UInt8](data)[member.value])
    }

    /// The elements of the top-level array in `data`, each as its bytes; nil when it isn't an array or isn't well formed.
    package static func elements(_ data: Data) -> [Data]? {
        let bytes = Array(data)
        guard let start = skipSpace(bytes, 0), let ranges = elements(bytes, arrayAt: start) else { return nil }
        return ranges.map { Data(bytes[$0]) }
    }

    /// `data` with its top-level member `name` taken out (and the comma beside it); `data` as it was when there's none.
    package static func removing(_ name: String, from data: Data) -> Data {
        var bytes = [UInt8](data)
        guard let start = skipSpace(bytes, 0), start < bytes.count, let found = members(bytes, objectAt: start) else { return data }
        remove(name, from: &bytes, members: found)
        return Data(bytes)
    }

    /// `data` with its top-level member `name` set to the JSON `value`: replaced where it is, else added first.
    package static func setting(_ name: String, to value: Data, in data: Data) -> Data {
        var bytes = [UInt8](data)
        guard let start = skipSpace(bytes, 0), start < bytes.count, let found = members(bytes, objectAt: start) else { return data }
        if let member = found.first(where: { $0.key == name }) {
            bytes.replaceSubrange(member.value, with: [UInt8](value))
        } else {
            var inserted = [UInt8]("\"\(name)\":".utf8) + [UInt8](value)
            if !found.isEmpty { inserted.append(UInt8(ascii: ",")) }
            bytes.insert(contentsOf: inserted, at: start + 1)
        }
        return Data(bytes)
    }

    /// `data` (an object, or an array of objects) with the members `names` taken out of each object.
    package static func removing(members names: Set<String>, fromEach data: Data) -> Data {
        var bytes = [UInt8](data)
        guard let start = skipSpace(bytes, 0), start < bytes.count else { return data }
        let objects: [Int]
        switch bytes[start] {
        case UInt8(ascii: "{"): objects = [start]
        case UInt8(ascii: "["): objects = (elements(bytes, arrayAt: start) ?? []).map(\.lowerBound).filter { bytes[$0] == UInt8(ascii: "{") }
        default: return data
        }
        // From the last object back, so the earlier ones' offsets stay right.
        for object in objects.reversed() {
            for name in names.sorted() {
                guard let current = members(bytes, objectAt: object) else { break }
                if current.contains(where: { $0.key == name }) { remove(name, from: &bytes, members: current) }
            }
        }
        return Data(bytes)
    }

    // MARK: Scanning

    /// Takes out the member `name` of the object whose members are `found`, with the comma that joins it to the next
    /// member (or to the one before, when it's the last).
    private static func remove(_ name: String, from bytes: inout [UInt8], members found: [Member]) {
        guard let index = found.firstIndex(where: { $0.key == name }) else { return }
        let member = found[index]
        if index + 1 < found.count {
            bytes.removeSubrange(member.member.lowerBound..<found[index + 1].member.lowerBound)
        } else if index > 0 {
            bytes.removeSubrange(found[index - 1].member.upperBound..<member.member.upperBound)
        } else {
            bytes.removeSubrange(member.member)
        }
    }

    /// The members of the object that starts at `start`; nil when it isn't one or isn't well formed.
    private static func members(_ bytes: [UInt8], objectAt start: Int) -> [Member]? {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "{") else { return nil }
        var found: [Member] = []
        guard var index = skipSpace(bytes, start + 1) else { return nil }
        if index < bytes.count, bytes[index] == UInt8(ascii: "}") { return found }
        while index < bytes.count {
            guard bytes[index] == UInt8(ascii: "\""), let keyEnd = skipString(bytes, index) else { return nil }
            let key = String(decoding: bytes[(index + 1)..<(keyEnd - 1)], as: UTF8.self)
            guard let colon = skipSpace(bytes, keyEnd), colon < bytes.count, bytes[colon] == UInt8(ascii: ":"),
                  let valueStart = skipSpace(bytes, colon + 1), let valueEnd = skipValue(bytes, valueStart) else { return nil }
            found.append(Member(key: key, member: index..<valueEnd, value: valueStart..<valueEnd))
            guard let next = skipSpace(bytes, valueEnd), next < bytes.count else { return nil }
            if bytes[next] == UInt8(ascii: "}") { return found }
            guard bytes[next] == UInt8(ascii: ","), let following = skipSpace(bytes, next + 1) else { return nil }
            index = following
        }
        return nil
    }

    /// The elements of the array that starts at `start`; nil when it isn't one or isn't well formed.
    private static func elements(_ bytes: [UInt8], arrayAt start: Int) -> [Range<Int>]? {
        guard start < bytes.count, bytes[start] == UInt8(ascii: "[") else { return nil }
        var found: [Range<Int>] = []
        guard var index = skipSpace(bytes, start + 1) else { return nil }
        if index < bytes.count, bytes[index] == UInt8(ascii: "]") { return found }
        while index < bytes.count {
            guard let end = skipValue(bytes, index) else { return nil }
            found.append(index..<end)
            guard let next = skipSpace(bytes, end), next < bytes.count else { return nil }
            if bytes[next] == UInt8(ascii: "]") { return found }
            guard bytes[next] == UInt8(ascii: ","), let following = skipSpace(bytes, next + 1) else { return nil }
            index = following
        }
        return nil
    }

    /// The first index at or after `index` that isn't JSON white space.
    private static func skipSpace(_ bytes: [UInt8], _ index: Int) -> Int? {
        var index = index
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        return index
    }

    /// Where the string that starts at `start` (its opening quote) ends: just past its closing quote.
    private static func skipString(_ bytes: [UInt8], _ start: Int) -> Int? {
        var index = start + 1
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "\\"): index += 2
            case UInt8(ascii: "\""): return index + 1
            default: index += 1
            }
        }
        return nil
    }

    /// Where the value that starts at `start` ends.
    private static func skipValue(_ bytes: [UInt8], _ start: Int) -> Int? {
        guard start < bytes.count else { return nil }
        switch bytes[start] {
        case UInt8(ascii: "\""):
            return skipString(bytes, start)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0
            var index = start
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\""):
                    guard let end = skipString(bytes, index) else { return nil }
                    index = end
                    continue
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    if depth == 0 { return index + 1 }
                default:
                    break
                }
                index += 1
            }
            return nil
        default:
            var index = start
            while index < bytes.count, ![UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                index += 1
            }
            return index > start ? index : nil
        }
    }
}
