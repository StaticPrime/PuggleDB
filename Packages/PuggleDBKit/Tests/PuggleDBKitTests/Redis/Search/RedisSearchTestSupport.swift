import Foundation
import Testing
@testable import PuggleDBKit

// Shared by the Redis search suites.

/// Replies captured from real servers (`Fixtures/RedisSearch`): Redis 8.12 (search 8.12), a Redis 7.4 with search 2.10
/// (files ending `-v2`, for the formats before Redis 8), and a three-node Redis 8.12 cluster (`cluster-…`). Each reply
/// is kept as the raw bytes the server sent, in RESP2 (`.resp2`) and RESP3 (`.resp3`); `commands.txt`,
/// `commands-v2.txt` and `commands-cluster.txt` list the command behind each.
enum RedisSearchFixtures {
    /// Both protocols, for parameterized tests.
    static let protocols = [2, 3]

    /// The reply in a fixture, decoded.
    static func reply(_ name: String, _ protocolVersion: Int) throws -> RedisValue {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "resp\(protocolVersion)", subdirectory: "Fixtures/RedisSearch"),
                               "No fixture \(name).resp\(protocolVersion)")
        var decoder = RedisSearchRESPDecoder(bytes: Array(try Data(contentsOf: url)))
        let value = try decoder.decode()
        #expect(decoder.isAtEnd, "\(name).resp\(protocolVersion) has bytes after its reply")
        return value
    }

    /// The command behind a fixture, from the commands files.
    static func command(_ name: String) throws -> RedisCommand {
        for file in ["commands", "commands-v2", "commands-cluster"] {
            guard let url = Bundle.module.url(forResource: file, withExtension: "txt", subdirectory: "Fixtures/RedisSearch") else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            for line in text.split(separator: "\n") where line.hasPrefix(name + ": ") {
                return RedisCommand(arguments: try RedisCommandLine.split(String(line.dropFirst(name.count + 2))))
            }
        }
        Issue.record("No command for fixture \(name)")
        return RedisCommand("PING")
    }
}

/// Reads the RESP2 and RESP3 bytes in the fixtures into replies.
struct RedisSearchRESPDecoder {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    let bytes: [UInt8]
    var position = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { position >= bytes.count }

    private mutating func line() throws -> String {
        var end = position
        while end + 1 < bytes.count, !(bytes[end] == 0x0D && bytes[end + 1] == 0x0A) { end += 1 }
        guard end + 1 < bytes.count else { throw Failure(description: "A line isn’t ended at \(position).") }
        let text = String(decoding: bytes[position..<end], as: UTF8.self)
        position = end + 2
        return text
    }

    private mutating func blob(_ length: Int) throws -> Data {
        guard length >= 0, position + length + 2 <= bytes.count else { throw Failure(description: "A string runs past the end at \(position).") }
        let data = Data(bytes[position..<(position + length)])
        position += length + 2
        return data
    }

    mutating func decode() throws -> RedisValue {
        guard position < bytes.count else { throw Failure(description: "The reply ends early.") }
        let type = bytes[position]
        position += 1
        let header = try line()
        switch type {
        case UInt8(ascii: "+"): return .simple(header)
        case UInt8(ascii: "-"): return .error(RedisError(message: header))
        case UInt8(ascii: ":"): return .integer(Int64(header) ?? 0)
        case UInt8(ascii: "$"):
            let length = Int(header) ?? -1
            return length < 0 ? .null : .bulk(try blob(length))
        case UInt8(ascii: "*"), UInt8(ascii: "~"), UInt8(ascii: ">"):
            let count = Int(header) ?? -1
            if count < 0 { return .null }
            var values: [RedisValue] = []
            for _ in 0..<count { values.append(try decode()) }
            return type == UInt8(ascii: "*") ? .array(values) : type == UInt8(ascii: "~") ? .set(values) : .push(values)
        case UInt8(ascii: "%"):
            var pairs: [RedisPair] = []
            for _ in 0..<(Int(header) ?? 0) { pairs.append(RedisPair(key: try decode(), value: try decode())) }
            return .map(pairs)
        case UInt8(ascii: "|"):
            for _ in 0..<(Int(header) ?? 0) { _ = try decode(); _ = try decode() }
            return try decode()
        case UInt8(ascii: "_"): return .null
        case UInt8(ascii: ","):
            switch header {
            case "inf": return .double(.infinity)
            case "-inf": return .double(-.infinity)
            default: return .double(Double(header) ?? .nan)
            }
        case UInt8(ascii: "#"): return .boolean(header == "t")
        case UInt8(ascii: "("): return .bigNumber(header)
        case UInt8(ascii: "="):
            let data = try blob(Int(header) ?? 0)
            let text = String(decoding: data, as: UTF8.self)
            return .verbatim(format: String(text.prefix(3)), text: String(text.dropFirst(4)))
        case UInt8(ascii: "!"):
            return .error(RedisError(message: String(decoding: try blob(Int(header) ?? 0), as: UTF8.self)))
        default:
            throw Failure(description: "Unknown reply type \(Character(Unicode.Scalar(type))).")
        }
    }
}

extension RedisSearchFixtures {
    /// The sample dogs’ query vector used in the fixtures’ KNN searches.
    static let queryVector: [Float] = [0.82, 0.71, 0.58, 0.41, 0.88, 0.39, 0.79, 0.52]

    /// A FLOAT32 blob of numbers, little-endian.
    static func blob(_ numbers: [Float]) -> Data {
        var data = Data()
        for number in numbers { withUnsafeBytes(of: number.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }
}
