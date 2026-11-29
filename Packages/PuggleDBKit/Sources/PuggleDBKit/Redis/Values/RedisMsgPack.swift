import Foundation

/// MessagePack, read into trees and written from them. Reading covers the whole specification (every integer size
/// up to unsigned 64-bit, both float sizes, strings, binary, arrays, maps and extensions) and the LZ4 extensions .NET
/// apps write (98, an array of LZ4 blocks; 99, one block), which are expanded in place, up to 100 MB. What JSON has no
/// type for is shown with a marker that writing turns back into it: binary as `{"@bin": text}`, an extension as
/// `{"@ext": type, "@data": text}` (the bytes as `RedisTextEscaping.escape` writes them), and a timestamp as
/// `{"@timestamp": "2026-11-28T16:05:09Z"}`.
enum RedisMsgPack {
    /// The most the LZ4 extensions may expand to in one value.
    static let lz4Limit = 100_000_000
    private static let lz4BlockArrayType: Int8 = 98
    private static let lz4BlockType: Int8 = 99

    // MARK: Reading

    /// The value the bytes hold, which must be exactly one MessagePack value.
    static func decode(_ bytes: [UInt8]) throws(RedisFormatProblem) -> RedisJSONNode {
        try RedisFormatStack.decode { (limit) throws(RedisFormatProblem) in
            try decodeWhole(bytes, depth: 0, limit: limit, budget: Budget(remaining: lz4Limit))
        }
    }

    /// What’s left of the LZ4 allowance, shared by every block one value expands.
    private final class Budget {
        var remaining: Int
        init(remaining: Int) { self.remaining = remaining }
    }

    private static func decodeWhole(_ bytes: [UInt8], depth: Int, limit: Int, budget: Budget) throws(RedisFormatProblem) -> RedisJSONNode {
        guard !bytes.isEmpty else { throw RedisFormatProblem("it’s empty") }
        var reader = Reader(input: RedisFormatBytes(bytes), budget: budget, limit: limit)
        let node = try reader.value(depth: depth)
        guard reader.input.isAtEnd else {
            let extra = reader.input.remaining
            throw RedisFormatProblem("there \(extra == 1 ? "is 1 more byte" : "are \(extra) more bytes") after the end of the value")
        }
        return node
    }

    private struct Reader {
        var input: RedisFormatBytes
        let budget: Budget
        /// How deep this reader may go.
        let limit: Int

        mutating func value(depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            try RedisFormatProblem.check(depth: depth, limit: limit)
            let offset = input.index
            let byte = try input.byte()
            switch byte {
            case 0x00...0x7F: return .integer(byte)
            case 0x80...0x8F: return try map(count: Int(byte & 0x0F), depth: depth)
            case 0x90...0x9F: return try array(count: Int(byte & 0x0F), depth: depth)
            case 0xA0...0xBF: return try string(length: Int(byte & 0x1F))
            case 0xC0: return .null
            case 0xC1: throw RedisFormatProblem("byte 0xc1 at offset \(offset) is never used in MessagePack")
            case 0xC2: return .bool(false)
            case 0xC3: return .bool(true)
            case 0xC4, 0xC5, 0xC6:
                let length = Int(try input.bigEndian(1 << Int(byte - 0xC4)))
                return .object([RedisJSONNode.Member("@bin", .string(RedisTextEscaping.escape(Data(try input.take(length)))))])
            case 0xC7, 0xC8, 0xC9:
                let length = Int(try input.bigEndian(1 << Int(byte - 0xC7)))
                return try ext(type: Int8(bitPattern: try input.byte()), length: length, depth: depth)
            case 0xCA: return .float(Float(bitPattern: UInt32(try input.bigEndian(4))))
            case 0xCB: return .float(Double(bitPattern: try input.bigEndian(8)))
            case 0xCC, 0xCD, 0xCE, 0xCF: return .integer(try input.bigEndian(1 << Int(byte - 0xCC)))
            case 0xD0: return .integer(Int8(truncatingIfNeeded: try input.bigEndian(1)))
            case 0xD1: return .integer(Int16(truncatingIfNeeded: try input.bigEndian(2)))
            case 0xD2: return .integer(Int32(truncatingIfNeeded: try input.bigEndian(4)))
            case 0xD3: return .integer(Int64(bitPattern: try input.bigEndian(8)))
            case 0xD4...0xD8:
                let type = Int8(bitPattern: try input.byte())
                return try ext(type: type, length: 1 << Int(byte - 0xD4), depth: depth)
            case 0xD9, 0xDA, 0xDB: return try string(length: Int(try input.bigEndian(1 << Int(byte - 0xD9))))
            case 0xDC, 0xDD: return try array(count: Int(try input.bigEndian(byte == 0xDC ? 2 : 4)), depth: depth)
            case 0xDE, 0xDF: return try map(count: Int(try input.bigEndian(byte == 0xDE ? 2 : 4)), depth: depth)
            default: return .integer(Int8(bitPattern: byte))
            }
        }

        private mutating func string(length: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            .string(RedisFormatText.string(try input.take(length)))
        }

        private mutating func array(count: Int, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            guard count <= input.remaining else { throw RedisFormatProblem("an array says it has \(count) elements, more than the bytes left") }
            if count >= 2, let expanded = try lz4BlockArray(count: count, depth: depth) { return expanded }
            var elements: [RedisJSONNode] = []
            elements.reserveCapacity(count)
            for _ in 0..<count { elements.append(try value(depth: depth + 1)) }
            return .array(elements)
        }

        private mutating func map(count: Int, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            guard count <= input.remaining / 2 else { throw RedisFormatProblem("a map says it has \(count) entries, more than the bytes left") }
            var members: [RedisJSONNode.Member] = []
            members.reserveCapacity(count)
            for _ in 0..<count {
                let key = try value(depth: depth + 1)
                members.append(RedisJSONNode.Member(RedisMsgPack.keyText(key), try value(depth: depth + 1)))
            }
            return .object(members)
        }

        private mutating func ext(type: Int8, length: Int, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode {
            let payload = try input.take(length)
            switch type {
            case -1:
                if let date = RedisMsgPack.timestamp(payload) { return .object([RedisJSONNode.Member("@timestamp", .string(date))]) }
                throw RedisFormatProblem("a timestamp extension holds \(length) byte\(length == 1 ? "" : "s"), which no timestamp has")
            case lz4BlockType, lz4BlockArrayType:
                if let expanded = try lz4Block(payload, depth: depth) { return expanded }
            default:
                break
            }
            return .object([RedisJSONNode.Member("@ext", .integer(type)), RedisJSONNode.Member("@data", .string(RedisTextEscaping.escape(Data(payload))))])
        }

        // MARK: LZ4 extensions

        /// An LZ4 block extension (99, and 98 written inline): the size it decompresses to (a MessagePack integer, or 4
        /// big-endian bytes), then the block, which must expand to a MessagePack value. Nil when the payload isn’t that,
        /// and the extension then shows as it is.
        private mutating func lz4Block(_ payload: ArraySlice<UInt8>, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode? {
            let bytes = Array(payload)
            // The size as a MessagePack integer (how .NET writes it), else as 4 big-endian bytes.
            var layouts: [(size: Int, blockStart: Int)] = []
            var sizeReader = RedisFormatBytes(bytes)
            if let size = RedisMsgPack.integer(&sizeReader) { layouts.append((size, sizeReader.index)) }
            if bytes.count >= 5 {
                layouts.append((Int(Int32(bitPattern: UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))), 4))
            }
            for (size, blockStart) in layouts where size > 0 && size <= budget.remaining {
                guard let expanded = try? RedisDecompressLZ4.decodeBlock(bytes[blockStart...], size: size, limit: budget.remaining) else { continue }
                budget.remaining -= size
                if let node = try expand(expanded, depth: depth) { return node }
            }
            return nil
        }

        /// An array whose first element is extension 98 holding each block’s decompressed size, followed by the blocks
        /// as binary: the blocks joined are one MessagePack value. Nil (with nothing read) when the array isn’t that.
        private mutating func lz4BlockArray(count: Int, depth: Int) throws(RedisFormatProblem) -> RedisJSONNode? {
            var lookahead = input
            guard let header = try? lookahead.byte() else { return nil }
            let length: Int
            switch header {
            case 0xC7, 0xC8, 0xC9:
                guard let size = try? lookahead.bigEndian(1 << Int(header - 0xC7)) else { return nil }
                length = Int(size)
            case 0xD4...0xD8: length = 1 << Int(header - 0xD4)
            default: return nil
            }
            guard let type = try? lookahead.byte(), Int8(bitPattern: type) == lz4BlockArrayType,
                  let payload = try? lookahead.take(length) else { return nil }
            var sizesReader = RedisFormatBytes(Array(payload))
            var sizes: [Int] = []
            while !sizesReader.isAtEnd {
                guard let size = RedisMsgPack.integer(&sizesReader), size >= 0 else { return nil }
                sizes.append(size)
            }
            guard sizes.count == count - 1, sizes.reduce(0, +) <= budget.remaining else { return nil }
            var joined: [UInt8] = []
            for size in sizes {
                guard let binHeader = try? lookahead.byte(), (0xC4...0xC6).contains(binHeader),
                      let binLength = try? lookahead.bigEndian(1 << Int(binHeader - 0xC4)),
                      let block = try? lookahead.take(Int(binLength)),
                      let expanded = try? RedisDecompressLZ4.decodeBlock(block, size: size, limit: budget.remaining) else { return nil }
                joined += expanded
            }
            budget.remaining -= joined.count
            guard let node = try expand(joined, depth: depth) else { return nil }
            input = lookahead
            return node
        }

        /// The value expanded LZ4 bytes hold, or nil when they aren’t MessagePack. An expansion counts as several levels
        /// of nesting, since reading one takes several calls.
        private func expand(_ bytes: [UInt8], depth: Int) throws(RedisFormatProblem) -> RedisJSONNode? {
            do {
                return try RedisMsgPack.decodeWhole(bytes, depth: depth + 4, limit: limit, budget: budget)
            } catch {
                if error == .needsDeepStack { throw error }
                return nil
            }
        }
    }

    /// A MessagePack integer at the reader, or nil (reading nothing) when there isn’t one there.
    private static func integer(_ reader: inout RedisFormatBytes) -> Int? {
        let start = reader.index
        guard let byte = try? reader.byte() else { return nil }
        let value: Int?
        switch byte {
        case 0x00...0x7F: value = Int(byte)
        case 0xE0...0xFF: value = Int(Int8(bitPattern: byte))
        case 0xCC, 0xCD, 0xCE: value = (try? reader.bigEndian(1 << Int(byte - 0xCC))).map { Int($0) }
        case 0xCF: value = (try? reader.bigEndian(8)).flatMap { $0 <= UInt64(Int.max) ? Int($0) : nil }
        case 0xD0: value = (try? reader.bigEndian(1)).map { Int(Int8(truncatingIfNeeded: $0)) }
        case 0xD1: value = (try? reader.bigEndian(2)).map { Int(Int16(truncatingIfNeeded: $0)) }
        case 0xD2: value = (try? reader.bigEndian(4)).map { Int(Int32(truncatingIfNeeded: $0)) }
        case 0xD3: value = (try? reader.bigEndian(8)).map { Int(Int64(bitPattern: $0)) }
        default: value = nil
        }
        if value == nil { reader.index = start }
        return value
    }

    /// The date a timestamp extension holds, in ISO 8601: 4 bytes of seconds, 8 bytes of nanoseconds (30 bits) and
    /// seconds (34 bits), or 12 bytes of nanoseconds (32 bits) and signed seconds (64 bits).
    static func timestamp(_ payload: ArraySlice<UInt8>) -> String? {
        var reader = RedisFormatBytes(Array(payload))
        let seconds: Int64
        let nanoseconds: UInt64
        switch payload.count {
        case 4:
            guard let value = try? reader.bigEndian(4) else { return nil }
            seconds = Int64(value)
            nanoseconds = 0
        case 8:
            guard let value = try? reader.bigEndian(8) else { return nil }
            nanoseconds = value >> 34
            seconds = Int64(value & 0x3_FFFF_FFFF)
        case 12:
            guard let nanos = try? reader.bigEndian(4), let value = try? reader.bigEndian(8) else { return nil }
            nanoseconds = nanos
            seconds = Int64(bitPattern: value)
        default:
            return nil
        }
        guard nanoseconds < 1_000_000_000 else { return nil }
        return RedisFormatDates.iso8601(seconds: seconds, nanoseconds: Int(nanoseconds))
    }

    /// A map key as an object member’s name: a string as it is, a scalar as its JSON text, a container as compact JSON.
    static func keyText(_ key: RedisJSONNode) -> String {
        switch key {
        case .string(let text): text
        case .number(let text): text
        default: key.compactText
        }
    }

    // MARK: Writing

    /// The MessagePack bytes for a tree, in the smallest encoding of each value, as MessagePack writers do: unsigned
    /// types for numbers from 0 up and signed ones below, 64-bit floats for numbers with a fraction or an exponent (and
    /// `NaN` and the infinities), the shortest string, array, map, binary and extension headers, and the shortest
    /// timestamp that holds a time. Throws for a whole number that doesn’t fit in 64 bits, and for a marker whose bytes
    /// or date can’t be read.
    static func encode(_ node: RedisJSONNode) throws(RedisFormatError) -> Data {
        let write = { @Sendable () throws(RedisFormatError) -> Data in
            var output: [UInt8] = []
            try RedisMsgPack.write(node, to: &output)
            return Data(output)
        }
        return node.depth <= RedisFormatStack.shallowDepth ? try write() : try RedisFormatStack.onLargeStack(write)
    }

    private static func write(_ node: RedisJSONNode, to output: inout [UInt8]) throws(RedisFormatError) {
        switch node {
        case .null: output.append(0xC0)
        case .bool(let value): output.append(value ? 0xC3 : 0xC2)
        case .number(let text): try writeNumber(text, to: &output)
        case .string(let text):
            let utf8 = Array(text.utf8)
            try writeHeader(count: utf8.count, fixed: 0xA0, fixedLimit: 31, sizes: [(0xFF, 0xD9, 1), (0xFFFF, 0xDA, 2), (0xFFFF_FFFF, 0xDB, 4)],
                            to: &output)
            output += utf8
        case .array(let elements):
            try writeHeader(count: elements.count, fixed: 0x90, fixedLimit: 15, sizes: [(0xFFFF, 0xDC, 2), (0xFFFF_FFFF, 0xDD, 4)], to: &output)
            for element in elements { try write(element, to: &output) }
        case .object(let members):
            if try writeMarker(members, to: &output) { return }
            try writeHeader(count: members.count, fixed: 0x80, fixedLimit: 15, sizes: [(0xFFFF, 0xDE, 2), (0xFFFF_FFFF, 0xDF, 4)], to: &output)
            for member in members {
                try write(.string(member.key), to: &output)
                try write(member.value, to: &output)
            }
        }
    }

    /// Writes what a marker stands for (binary, an extension or a timestamp), or returns false for an ordinary object.
    private static func writeMarker(_ members: [RedisJSONNode.Member], to output: inout [UInt8]) throws(RedisFormatError) -> Bool {
        func bytes(_ text: String, _ marker: String) throws(RedisFormatError) -> [UInt8] {
            guard let data = RedisTextEscaping.unescape(text) else {
                throw RedisFormatError(format: .messagePack, reason: "the \(marker) text has a backslash that doesn’t start \\\\ or \\xHH")
            }
            return [UInt8](data)
        }
        switch members.map(\.key) {
        case ["@bin"]:
            guard case .string(let text) = members[0].value else { return false }
            let data = try bytes(text, "@bin")
            if data.count <= 0xFF {
                output += [0xC4, UInt8(data.count)]
            } else if data.count <= 0xFFFF {
                output.append(0xC5)
                appendBigEndian(UInt64(data.count), width: 2, to: &output)
            } else {
                output.append(0xC6)
                appendBigEndian(UInt64(data.count), width: 4, to: &output)
            }
            output += data
            return true
        case ["@ext", "@data"]:
            guard case .number(let typeText) = members[0].value, let type = Int8(typeText), case .string(let text) = members[1].value else { return false }
            try writeExtension(type: type, try bytes(text, "@data"), to: &output)
            return true
        case ["@timestamp"]:
            guard case .string(let text) = members[0].value else { return false }
            guard let (seconds, nanoseconds) = RedisFormatDates.parseISO8601(text) else {
                throw RedisFormatError(format: .messagePack, reason: "“\(text)” isn’t a date like 2026-11-28T16:05:09Z")
            }
            var payload: [UInt8] = []
            if nanoseconds == 0, (0...0xFFFF_FFFF).contains(seconds) {
                appendBigEndian(UInt64(seconds), width: 4, to: &payload)
            } else if (0...0x3_FFFF_FFFF).contains(seconds) {
                appendBigEndian(UInt64(nanoseconds) << 34 | UInt64(seconds), width: 8, to: &payload)
            } else {
                appendBigEndian(UInt64(nanoseconds), width: 4, to: &payload)
                appendBigEndian(UInt64(bitPattern: seconds), width: 8, to: &payload)
            }
            try writeExtension(type: -1, payload, to: &output)
            return true
        default:
            return false
        }
    }

    /// An extension in its shortest form: fixext for 1, 2, 4, 8 and 16 bytes, else ext 8, 16 or 32.
    private static func writeExtension(type: Int8, _ data: [UInt8], to output: inout [UInt8]) throws(RedisFormatError) {
        switch data.count {
        case 1: output.append(0xD4)
        case 2: output.append(0xD5)
        case 4: output.append(0xD6)
        case 8: output.append(0xD7)
        case 16: output.append(0xD8)
        case 0...0xFF: output += [0xC7, UInt8(data.count)]
        case 0...0xFFFF:
            output.append(0xC8)
            appendBigEndian(UInt64(data.count), width: 2, to: &output)
        default:
            output.append(0xC9)
            appendBigEndian(UInt64(data.count), width: 4, to: &output)
        }
        output.append(UInt8(bitPattern: type))
        output += data
    }

    private static func writeHeader(count: Int, fixed: UInt8, fixedLimit: Int, sizes: [(Int, UInt8, Int)],
                                    to output: inout [UInt8]) throws(RedisFormatError) {
        if count <= fixedLimit {
            output.append(fixed | UInt8(count))
            return
        }
        for (limit, marker, width) in sizes where count <= limit {
            output.append(marker)
            appendBigEndian(UInt64(count), width: width, to: &output)
            return
        }
        throw RedisFormatError(format: .messagePack, kind: .unrepresentable, reason: "a value is too long for MessagePack")
    }

    private static func writeNumber(_ text: String, to output: inout [UInt8]) throws(RedisFormatError) {
        let isFloat = text.contains { $0 == "." || $0 == "e" || $0 == "E" } || text == "NaN" || text.hasSuffix("Infinity")
        if isFloat {
            let value: Double
            switch text {
            case "NaN": value = .nan
            case "Infinity": value = .infinity
            case "-Infinity": value = -.infinity
            default: value = Double(text) ?? .nan
            }
            output.append(0xCB)
            appendBigEndian(value.bitPattern, width: 8, to: &output)
            return
        }
        if let unsigned = UInt64(text) {
            switch unsigned {
            case 0...0x7F: output.append(UInt8(unsigned))
            case 0x80...0xFF: output += [0xCC, UInt8(unsigned)]
            case 0x100...0xFFFF:
                output.append(0xCD)
                appendBigEndian(unsigned, width: 2, to: &output)
            case 0x1_0000...0xFFFF_FFFF:
                output.append(0xCE)
                appendBigEndian(unsigned, width: 4, to: &output)
            default:
                output.append(0xCF)
                appendBigEndian(unsigned, width: 8, to: &output)
            }
            return
        }
        guard let signed = Int64(text) else {
            let size = text.hasPrefix("-") ? "small" : "big"
            throw RedisFormatError(format: .messagePack, kind: .unrepresentable,
                                   reason: "\(text) is too \(size) for MessagePack, whose whole numbers have at most 64 bits")
        }
        let bits = UInt64(bitPattern: signed)
        switch signed {
        case 0...: output.append(UInt8(signed))
        case -32 ..< 0: output.append(UInt8(truncatingIfNeeded: signed))
        case Int64(Int8.min)...: output += [0xD0, UInt8(truncatingIfNeeded: signed)]
        case Int64(Int16.min)...:
            output.append(0xD1)
            appendBigEndian(bits, width: 2, to: &output)
        case Int64(Int32.min)...:
            output.append(0xD2)
            appendBigEndian(bits, width: 4, to: &output)
        default:
            output.append(0xD3)
            appendBigEndian(bits, width: 8, to: &output)
        }
    }

    private static func appendBigEndian(_ value: UInt64, width: Int, to output: inout [UInt8]) {
        for shift in stride(from: (width - 1) * 8, through: 0, by: -8) { output.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) }
    }
}
