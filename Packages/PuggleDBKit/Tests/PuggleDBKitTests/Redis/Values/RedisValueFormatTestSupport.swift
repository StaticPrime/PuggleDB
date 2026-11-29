import CryptoKit
import Foundation
import Testing
@testable import PuggleDBKit

/// The fixtures the value format and decompression suites read, in `Fixtures/RedisValues`. Every file was made by the
/// format’s own encoder, run in Docker by `Fixtures/RedisValues/Sources/make-fixtures.sh`, whose sources sit next to it:
///
/// - `Compression/`: samples compressed by the Zstandard, LZ4 and Brotli command-line encoders (several levels,
///   linked and independent LZ4 blocks, block and content checksums, legacy LZ4 frames, a Zstandard frame without its
///   content size and one that needs a dictionary), Python’s `gzip` and `zlib` modules (plus a GZIP header with every
///   optional field, made by hand around a real DEFLATE stream), and a Snappy package (raw and framed).
///   `manifest.json` names each file’s algorithm and the size and SHA-256 of what it decompresses to; the originals
///   of 4 KiB or less sit next to them. The inputs are text, random bytes, a run of one byte, four-symbol noise, and
///   two shapes made to push Zstandard into RLE sequence tables and RLE literals.
/// - `Pickle/`: one dictionary of every kind of value, pickled with protocols 0 to 5 by Python 3.13, a recursive
///   list, a string, and a framed protocol 5 list.
/// - `MessagePack/`: Python’s MessagePack package’s output, including 32-bit floats, an extension, timestamps of
///   each size, every header size, and the two LZ4 extensions .NET apps write (built around real LZ4 blocks).
/// - `Protobuf/`: messages the Protocol Buffers compiler encoded from `Sources/kennel.txt` with the schema in
///   `Sources/kennel.proto` (every wire type, nested and repeated messages, packed numbers, a map).
/// - `PHP/`: PHP 8.4’s `serialize` of scalars, arrays, objects with each visibility, an enum case, a custom-serialized
///   object and references; `floats.txt` lists 4,000 doubles with PHP’s text for each, and `json.txt` JSON texts
///   with PHP’s serialization of their decoded arrays.
/// - `Java/`: Java 21’s `ObjectOutputStream` writing the objects in `Sources/Fixtures.java`.
enum RedisFormatFixtures {
    static var directory: URL {
        get throws {
            try #require(Bundle.module.url(forResource: "RedisValues", withExtension: nil, subdirectory: "Fixtures"))
        }
    }

    static func data(_ path: String) throws -> Data {
        try Data(contentsOf: try directory.appendingPathComponent(path))
    }

    static func bytes(_ path: String) throws -> [UInt8] {
        [UInt8](try data(path))
    }

    static func text(_ path: String) throws -> String {
        String(decoding: try data(path), as: UTF8.self)
    }

    /// One compressed sample and what it decompresses to.
    struct Sample: Decodable {
        var algorithm: String
        var expect: String
        var size: Int
        var sha256: String

        var compression: RedisCompression {
            get throws { try #require(RedisCompression(rawValue: algorithm)) }
        }
    }

    /// The compressed samples by file name.
    static func manifest() throws -> [String: Sample] {
        try JSONDecoder().decode([String: Sample].self, from: try data("Compression/manifest.json"))
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A reproducible pseudo-random source for round-trip tests (a 64-bit linear congruential generator), so a failure
/// shows up the same way every run.
struct RedisFormatTestRandom: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }

    mutating func bytes(_ count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8.random(in: 0...255, using: &self) }
    }
}

extension RedisFormattedValue {
    /// The tree, when the value read as one.
    var tree: RedisJSONNode? {
        if case .tree(let node) = content { node } else { nil }
    }

    /// The text, when the value shows as text.
    var text: String? {
        if case .text(let text) = content { text } else { nil }
    }
}

extension RedisJSONNode {
    /// The node a path of keys and indexes leads to (“owner.name”, “toys.1”).
    func at(_ path: String) -> RedisJSONNode? {
        var node: RedisJSONNode? = self
        for part in path.split(separator: ".") {
            if let index = Int(part), case .array? = node {
                node = node?[index]
            } else {
                node = node?[String(part)]
            }
        }
        return node
    }
}
