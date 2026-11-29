import Foundation
import Testing
@testable import PuggleDBKit

/// The Zstandard decoder against the reference encoder’s output: every part of RFC 8878 is reached, and damage is
/// caught.
@Suite("Redis Zstandard", .timeLimit(.minutes(2)))
struct RedisDecompressZstdTests {
    @Test("The samples reach every block, literal and sequence mode of the format: catches a mode no sample ever exercised")
    func everyModeIsExercised() throws {
        let manifest = try RedisFormatFixtures.manifest()
        var total = RedisDecompressZstd.Statistics()
        for (name, sample) in manifest where sample.algorithm == "zstd" && sample.expect == "ok" {
            var statistics = RedisDecompressZstd.Statistics()
            let output = try RedisDecompressZstd.decompress(try RedisFormatFixtures.bytes("Compression/" + name), limit: 1 << 30, statistics: &statistics)
            #expect(RedisFormatFixtures.sha256(output) == sample.sha256, "\(name)")
            for path in Self.counters { total[keyPath: path] += statistics[keyPath: path] }
        }
        for (path, name) in zip(Self.counters, Self.counterNames) {
            #expect(total[keyPath: path] > 0, "no sample exercised \(name)")
        }
    }

    static var counters: [WritableKeyPath<RedisDecompressZstd.Statistics, Int>] { [
        \.frames, \.skippableFrames, \.singleSegmentFrames, \.windowDescriptors, \.checksums, \.rawBlocks, \.rleBlocks, \.compressedBlocks,
        \.rawLiterals, \.rleLiterals, \.compressedLiterals, \.treelessLiterals, \.singleStreamLiterals, \.fourStreamLiterals, \.directWeights,
        \.fseWeights, \.blocksWithoutSequences, \.sequences, \.predefinedTables, \.rleTables, \.compressedTables, \.repeatTables,
        \.repeatOffsets, \.shiftedRepeatOffsets,
    ] }
    static let counterNames = [
        "frames", "skippable frames", "single-segment frames", "window descriptors", "content checksums", "raw blocks", "RLE blocks",
        "compressed blocks", "raw literals", "RLE literals", "Huffman literals", "treeless literals", "single-stream literals",
        "four-stream literals", "directly written Huffman weights", "FSE-compressed Huffman weights", "blocks without sequences", "sequences",
        "predefined tables", "RLE tables", "described FSE tables", "repeated tables", "repeat offsets", "repeat offsets after no literals",
    ]

    @Test("Damage is caught, not decoded into garbage: catches a flipped byte shown as a value")
    func damage() throws {
        let sample = try RedisFormatFixtures.bytes("Compression/text.txt-19.zst")
        var checksum = sample
        checksum[checksum.count - 2] ^= 0x01
        #expect(throws: RedisDecompressProblem("the content checksum doesn’t match")) { try RedisDecompressZstd.decompress(checksum, limit: 1 << 30) }
        #expect(throws: RedisDecompressProblem.self) { try RedisDecompressZstd.decompress(Array(sample.prefix(sample.count / 2)), limit: 1 << 30) }
        var middle = sample
        for index in stride(from: 100, to: middle.count - 100, by: 997) { middle[index] ^= 0x5A }
        #expect(throws: RedisDecompressProblem.self) { try RedisDecompressZstd.decompress(middle, limit: 1 << 30) }
        #expect(throws: RedisDecompressProblem.self) { try RedisDecompressZstd.decompress(sample + [0x01, 0x02, 0x03, 0x04], limit: 1 << 30) }
        // A block of the reserved type 3.
        #expect(throws: RedisDecompressProblem("a block has the reserved type")) {
            try RedisDecompressZstd.decompress([0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x00, 0x07, 0x00, 0x00], limit: 1 << 20)
        }
        #expect(throws: RedisDecompressProblem("it doesn’t start with a Zstandard frame")) { try RedisDecompressZstd.decompress(Array("text".utf8), limit: 100) }
    }

    @Test("Frames that need a dictionary are refused with that reason")
    func dictionaries() throws {
        #expect(throws: RedisDecompressProblem("it was compressed with a dictionary, which PuggleDB doesn’t have")) {
            try RedisDecompressZstd.decompress(try RedisFormatFixtures.bytes("Compression/dictionary.zst"), limit: 1 << 20)
        }
    }

    @Test("Frames made by hand decode: raw and RLE blocks, and skippable frames on their own")
    func handMadeFrames() throws {
        // Single segment, content size 5, one raw last block “hello”.
        let raw: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x05, 0x29, 0x00, 0x00] + Array("hello".utf8)
        #expect(try RedisDecompressZstd.decompress(raw, limit: 100) == Data("hello".utf8))
        // Single segment, content size 4, one RLE last block of “z”.
        let rle: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x04, 0x23, 0x00, 0x00, 0x7A]
        #expect(try RedisDecompressZstd.decompress(rle, limit: 100) == Data("zzzz".utf8))
        // The content size must match what the blocks hold.
        var wrongSize = raw
        wrongSize[5] = 0x06
        #expect(throws: RedisDecompressProblem.self) { try RedisDecompressZstd.decompress(wrongSize, limit: 100) }
        let skippable: [UInt8] = [0x50, 0x2A, 0x4D, 0x18, 0x02, 0x00, 0x00, 0x00, 0xAA, 0xBB]
        #expect(try RedisDecompressZstd.decompress(skippable + raw + skippable, limit: 100) == Data("hello".utf8))
    }
}
