import Foundation
import Testing
@testable import PuggleDBKit

/// Decompressing values the way the connection’s compression setting says, with every algorithm decoded against
/// samples its own encoder made.
@Suite("Redis decompression", .timeLimit(.minutes(2)))
struct RedisDecompressorTests {
    static var sampleNames: [String] {
        (try? RedisFormatFixtures.manifest().keys.sorted()) ?? []
    }

    // MARK: Real samples

    @Test("Every sample made by its algorithm’s own encoder decompresses to exactly its original: catches a decoder that drifts from the format",
          arguments: sampleNames)
    func samples(_ name: String) throws {
        let sample = try #require(try RedisFormatFixtures.manifest()[name])
        let compressed = try RedisFormatFixtures.data("Compression/" + name)
        let algorithm = try sample.compression
        if sample.expect == "error" {
            #expect(throws: RedisDecompressError.self) { try RedisDecompressor.decompressed(compressed, with: algorithm) }
            return
        }
        let output = try RedisDecompressor.decompressed(compressed, with: algorithm)
        #expect(output.count == sample.size)
        #expect(RedisFormatFixtures.sha256(output) == sample.sha256)
    }

    @Test("The samples cover every algorithm")
    func sampleCoverage() throws {
        let manifest = try RedisFormatFixtures.manifest()
        #expect(manifest.count >= 50)
        #expect(Set(manifest.values.map(\.algorithm)) == ["gzip", "zstd", "lz4", "snappy", "brotli", "phpGZCompress"])
        let small = try RedisFormatFixtures.data("Compression/small.json")
        for name in ["small.json-19.zst", "small.json.lz4", "small.json-q11.br", "small.json-named.gz", "small.json-6.zlib", "small.json.snappy",
                     "small.json-framed.snappy", "small.json-all-flags.gz"] {
            let sample = try #require(manifest[name])
            #expect(try RedisDecompressor.decompressed(try RedisFormatFixtures.data("Compression/" + name), with: try sample.compression) == small)
        }
        #expect(try RedisDecompressor.decompressed(try RedisFormatFixtures.data("PHP/gzcompress.zlib"), with: .phpGZCompress)
            == Data(String(repeating: "Biscuit the pug naps. ", count: 20).utf8))
    }

    // MARK: Rules

    @Test("Nothing is decompressed when the connection has no compression set: catches values decompressed nobody asked for")
    func noSetting() throws {
        let compressed = try RedisFormatFixtures.data("Compression/small.json.gz")
        let result = RedisDecompressor.decompress(compressed, setting: .none)
        #expect(result.data == compressed)
        #expect(!result.isDecompressed)
        #expect(result.problem == nil)
    }

    @Test("Magic numbers are compared byte for byte, and the value must be longer than its magic: catches LZ4 found in 04 22 4D F0")
    func detection() throws {
        #expect(RedisDecompressor.detectedCompression(try RedisFormatFixtures.data("Compression/small.json.gz")) == .gzip)
        #expect(RedisDecompressor.detectedCompression(try RedisFormatFixtures.data("Compression/small.json-1.zst")) == .zstd)
        #expect(RedisDecompressor.detectedCompression(try RedisFormatFixtures.data("Compression/small.json.lz4")) == .lz4)
        #expect(RedisDecompressor.detectedCompression(try RedisFormatFixtures.data("Compression/text-20k.txt-legacy.lz4")) == .lz4)
        #expect(RedisDecompressor.detectedCompression(Data([0x1F, 0x8B])) == nil)
        #expect(RedisDecompressor.detectedCompression(Data([0x04, 0x22, 0x4D, 0xF0, 0x00])) == nil)
        #expect(RedisDecompressor.detectedCompression(Data([0x28, 0xB5, 0x2F, 0xFD])) == nil)
        #expect(RedisDecompressor.detectedCompression(try RedisFormatFixtures.data("Compression/small.json.snappy")) == nil)
        #expect(RedisDecompressor.detectedCompression(Data()) == nil)
    }

    @Test("A value with another algorithm’s magic number is shown as stored, with the reason: catches GZIP values run through Zstandard")
    func differentMagic() throws {
        let compressed = try RedisFormatFixtures.data("Compression/small.json.gz")
        let result = RedisDecompressor.decompress(compressed, setting: .zstd)
        #expect(result.data == compressed)
        #expect(!result.isDecompressed)
        #expect(result.problem == "The value starts like GZIP data, but the connection decompresses Zstandard, so it’s shown as stored.")
    }

    @Test("A value with the setting’s magic number decompresses, and one that’s damaged is shown as stored with the reason")
    func sameMagic() throws {
        let compressed = try RedisFormatFixtures.data("Compression/small.json-1.zst")
        let result = RedisDecompressor.decompress(compressed, setting: .zstd)
        #expect(result.compression == .zstd)
        #expect(result.data == (try RedisFormatFixtures.data("Compression/small.json")))
        var damaged = [UInt8](compressed)
        damaged[damaged.count - 1] ^= 0xFF
        let failed = RedisDecompressor.decompress(Data(damaged), setting: .zstd)
        #expect(failed.data == Data(damaged))
        #expect(!failed.isDecompressed)
        #expect(failed.problem == "Couldn’t decompress the value as Zstandard: the content checksum doesn’t match.")
    }

    @Test("Without a magic number a value counts as compressed only when it decompresses and changes: catches plain values shown as garbage",
          arguments: [RedisCompression.snappy, .brotli, .phpGZCompress])
    func magicless(_ algorithm: RedisCompression) throws {
        let file = ["snappy": "small.json.snappy", "brotli": "small.json-q11.br", "phpGZCompress": "small.json-6.zlib"][algorithm.rawValue]!
        let compressed = try RedisFormatFixtures.data("Compression/" + file)
        let result = RedisDecompressor.decompress(compressed, setting: algorithm)
        #expect(result.compression == algorithm)
        #expect(result.data == (try RedisFormatFixtures.data("Compression/small.json")))
        for plain in [Data("just text".utf8), Data(#"{"a":1}"#.utf8), Data(), Data([0x00, 0xFF, 0x10])] {
            let shown = RedisDecompressor.decompress(plain, setting: algorithm)
            #expect(shown.data == plain)
            #expect(!shown.isDecompressed)
            #expect(shown.problem == nil)
        }
    }

    @Test("Output stops at the limit: catches a small value that expands to fill memory")
    func decompressionBombs() throws {
        let run = try RedisFormatFixtures.data("Compression/run.bin-3.zst")
        #expect(run.count < 100)
        #expect(try RedisDecompressor.decompressed(run, with: .zstd).count == 200_000)
        for (file, algorithm) in [("run.bin-3.zst", RedisCompression.zstd), ("run.bin.lz4", .lz4), ("run.bin.snappy", .snappy),
                                  ("text-20k.txt.gz", .gzip), ("text-20k.txt-9.zlib", .phpGZCompress), ("text-20k.txt-q11.br", .brotli)] {
            #expect {
                try RedisDecompressor.decompressed(try RedisFormatFixtures.data("Compression/" + file), with: algorithm, limit: 10_000)
            } throws: { error in
                (error as? RedisDecompressError)?.reason.hasPrefix("it would decompress to more than") == true
                    || (error as? RedisDecompressError)?.reason.hasPrefix("it decompresses to more") == true
            }
        }
        // A Zstandard frame that says it holds 1 TiB is refused before anything is written.
        var header: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, 0xE0]
        withUnsafeBytes(of: UInt64(1 << 40).littleEndian) { header += $0 }
        header += [0x01, 0x00, 0x00]
        #expect(throws: RedisDecompressError.self) { try RedisDecompressor.decompressed(Data(header), with: .zstd) }
    }

    @Test("Errors name the algorithm and say what’s wrong")
    func errors() throws {
        #expect {
            try RedisDecompressor.decompressed(Data("plain".utf8), with: .gzip)
        } throws: { error in
            (error as? RedisDecompressError)?.localizedDescription == "Couldn’t decompress the value as GZIP: it’s too short to be GZIP data."
        }
        #expect(throws: RedisDecompressError.self) { try RedisDecompressor.decompressed(Data("plain".utf8), with: .zstd) }
        #expect(throws: RedisDecompressError.self) { try RedisDecompressor.decompressed(Data("plain".utf8), with: .lz4) }
        #expect(try RedisDecompressor.decompressed(Data("plain".utf8), with: .none) == Data("plain".utf8))
    }
}
