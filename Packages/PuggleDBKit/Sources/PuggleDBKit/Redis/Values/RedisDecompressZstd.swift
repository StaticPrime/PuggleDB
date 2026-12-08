import Foundation

/// Zstandard (RFC 8878), decoded from scratch: frames one after another (skippable frames skipped), raw, RLE and
/// compressed blocks, raw, RLE, Huffman-coded and treeless literals in one or four streams, FSE-coded sequences in
/// every table mode (predefined, RLE, described, repeated), repeat offsets, window sizes, and the optional content
/// checksum. Frames that need a dictionary are refused.
package enum RedisDecompressZstd {
    static let magic: UInt32 = 0xFD2F_B528
    /// The most a block may hold or decompress to.
    private static let blockMaximum = 128 << 10

    /// What one decompression went through, counted so tests can show every part of the format was exercised.
    struct Statistics: Equatable {
        var frames = 0
        var skippableFrames = 0
        var singleSegmentFrames = 0
        var windowDescriptors = 0
        var checksums = 0
        var rawBlocks = 0
        var rleBlocks = 0
        var compressedBlocks = 0
        var rawLiterals = 0
        var rleLiterals = 0
        var compressedLiterals = 0
        var treelessLiterals = 0
        var singleStreamLiterals = 0
        var fourStreamLiterals = 0
        var directWeights = 0
        var fseWeights = 0
        var blocksWithoutSequences = 0
        var sequences = 0
        var predefinedTables = 0
        var rleTables = 0
        var compressedTables = 0
        var repeatTables = 0
        var repeatOffsets = 0
        var shiftedRepeatOffsets = 0
    }

    package static func decompress(_ input: [UInt8], limit: Int) throws(RedisDecompressProblem) -> Data {
        var statistics = Statistics()
        return try decompress(input, limit: limit, statistics: &statistics)
    }

    static func decompress(_ input: [UInt8], limit: Int, statistics: inout Statistics) throws(RedisDecompressProblem) -> Data {
        var output = RedisDecompressOutput(limit: limit, expected: min(input.count * 4, limit))
        var index = 0
        var frames = 0
        while index < input.count {
            let word = UInt32(try RedisDecompressRead.littleEndian(input, at: index, count: 4))
            if word == magic {
                var frame = Frame(input: input, statistics: statistics)
                index = try frame.decode(from: index + 4, into: &output)
                statistics = frame.statistics
            } else if word & 0xFFFF_FFF0 == 0x184D_2A50 {
                let size = Int(try RedisDecompressRead.littleEndian(input, at: index + 4, count: 4))
                guard size <= input.count - index - 8 else { throw .truncated }
                index += 8 + size
                statistics.skippableFrames += 1
            } else {
                throw RedisDecompressProblem(frames == 0 ? "it doesn’t start with a Zstandard frame" : "there’s data after the last Zstandard frame")
            }
            frames += 1
        }
        guard frames > 0 else { throw RedisDecompressProblem("it’s empty") }
        return output.data()
    }

    // MARK: Frames

    /// One frame being decoded, with what its blocks share: the last Huffman and FSE tables and the repeat offsets.
    private struct Frame {
        let input: [UInt8]
        var statistics: Statistics
        var huffman: RedisDecompressZstdHuffman?
        var literalLengths: RedisDecompressZstdFSE?
        var offsets: RedisDecompressZstdFSE?
        var matchLengths: RedisDecompressZstdFSE?
        var repeats = (1, 4, 8)
        var windowSize = 0
        var frameStart = 0

        init(input: [UInt8], statistics: Statistics) {
            self.input = input
            self.statistics = statistics
        }

        /// Decodes the frame whose header starts at `start` (after the magic number) and returns where it ends.
        mutating func decode(from start: Int, into output: inout RedisDecompressOutput) throws(RedisDecompressProblem) -> Int {
            var index = start
            guard index < input.count else { throw .truncated }
            let descriptor = input[index]
            index += 1
            guard descriptor & 0x08 == 0 else { throw RedisDecompressProblem("its frame header uses a reserved bit") }
            let singleSegment = descriptor & 0x20 != 0
            let hasChecksum = descriptor & 0x04 != 0
            if !singleSegment {
                guard index < input.count else { throw .truncated }
                let window = input[index]
                index += 1
                let base = 1 << (10 + Int(window >> 3))
                windowSize = base + (base / 8) * Int(window & 0x07)
                statistics.windowDescriptors += 1
            }
            let dictionaryWidth = [0, 1, 2, 4][Int(descriptor & 0x03)]
            let dictionary = try RedisDecompressRead.littleEndian(input, at: index, count: dictionaryWidth)
            index += dictionaryWidth
            guard dictionary == 0 else { throw RedisDecompressProblem("it was compressed with a dictionary, which PuggleDB doesn’t have") }
            let sizeWidth = [singleSegment ? 1 : 0, 2, 4, 8][Int(descriptor >> 6)]
            var contentSize: UInt64?
            if sizeWidth > 0 {
                let value = try RedisDecompressRead.littleEndian(input, at: index, count: sizeWidth)
                contentSize = sizeWidth == 2 ? value + 256 : value
                index += sizeWidth
            }
            if singleSegment {
                guard let contentSize, contentSize <= UInt64(Int.max) else { throw .corrupt }
                windowSize = Int(contentSize)
                statistics.singleSegmentFrames += 1
            }
            if let contentSize, contentSize > UInt64(output.limit - output.count) { throw .tooLarge(output.limit) }
            statistics.frames += 1
            frameStart = output.count

            while true {
                let header = Int(try RedisDecompressRead.littleEndian(input, at: index, count: 3))
                index += 3
                let isLast = header & 1 == 1
                let size = header >> 3
                switch header >> 1 & 0x03 {
                case 0:
                    guard size <= input.count - index else { throw .truncated }
                    try output.append(input[index..<(index + size)])
                    index += size
                    statistics.rawBlocks += 1
                case 1:
                    guard index < input.count else { throw .truncated }
                    try output.append(repeating: input[index], count: size)
                    index += 1
                    statistics.rleBlocks += 1
                case 2:
                    guard size <= blockMaximum else { throw RedisDecompressProblem("a block is bigger than Zstandard allows") }
                    guard size <= input.count - index else { throw .truncated }
                    try compressedBlock(index, index + size, into: &output)
                    index += size
                    statistics.compressedBlocks += 1
                default:
                    throw RedisDecompressProblem("a block has the reserved type")
                }
                if isLast { break }
            }
            if hasChecksum {
                let stored = UInt32(try RedisDecompressRead.littleEndian(input, at: index, count: 4))
                index += 4
                guard stored == UInt32(truncatingIfNeeded: RedisDecompressChecksum.xxh64(output.bytes[frameStart...])) else {
                    throw RedisDecompressProblem("the content checksum doesn’t match")
                }
                statistics.checksums += 1
            }
            if let contentSize, UInt64(output.count - frameStart) != contentSize {
                throw RedisDecompressProblem("a frame decompresses to \(output.count - frameStart) bytes, not the \(contentSize) it says")
            }
            return index
        }

        // MARK: Blocks

        private mutating func compressedBlock(_ start: Int, _ end: Int, into output: inout RedisDecompressOutput) throws(RedisDecompressProblem) {
            var index = start
            let literals = try self.literals(&index, end)
            try sequences(index, end, literals: literals, into: &output)
        }

        /// The literals section: its header, then raw bytes, one repeated byte, or Huffman-coded streams.
        private mutating func literals(_ index: inout Int, _ end: Int) throws(RedisDecompressProblem) -> [UInt8] {
            guard index < end else { throw .truncated }
            let first = input[index]
            let type = first & 0x03
            let sizeFormat = first >> 2 & 0x03
            func byte(_ offset: Int) throws(RedisDecompressProblem) -> Int {
                guard index + offset < end else { throw .truncated }
                return Int(input[index + offset])
            }
            if type == 0 || type == 1 {
                let regenerated: Int
                switch sizeFormat {
                case 0, 2:
                    regenerated = Int(first >> 3)
                    index += 1
                case 1:
                    regenerated = Int(first >> 4) + (try byte(1)) << 4
                    index += 2
                default:
                    regenerated = Int(first >> 4) + (try byte(1)) << 4 + (try byte(2)) << 12
                    index += 3
                }
                guard regenerated <= blockMaximum else { throw .corrupt }
                if type == 0 {
                    guard regenerated <= end - index else { throw .truncated }
                    defer { index += regenerated }
                    statistics.rawLiterals += 1
                    return Array(input[index..<(index + regenerated)])
                }
                guard index < end else { throw .truncated }
                defer { index += 1 }
                statistics.rleLiterals += 1
                return [UInt8](repeating: input[index], count: regenerated)
            }

            let regenerated: Int
            let compressed: Int
            var streams = 4
            switch sizeFormat {
            case 0, 1:
                let value = Int(first) | (try byte(1)) << 8 | (try byte(2)) << 16
                regenerated = value >> 4 & 0x3FF
                compressed = value >> 14 & 0x3FF
                if sizeFormat == 0 { streams = 1 }
                index += 3
            case 2:
                let value = Int(first) | (try byte(1)) << 8 | (try byte(2)) << 16 | (try byte(3)) << 24
                regenerated = value >> 4 & 0x3FFF
                compressed = value >> 18 & 0x3FFF
                index += 4
            default:
                let value = Int(first) | (try byte(1)) << 8 | (try byte(2)) << 16 | (try byte(3)) << 24 | (try byte(4)) << 32
                regenerated = value >> 4 & 0x3FFFF
                compressed = value >> 22 & 0x3FFFF
                index += 5
            }
            guard regenerated <= blockMaximum else { throw .corrupt }
            guard compressed <= end - index else { throw .truncated }
            let compressedEnd = index + compressed
            var position = index
            if type == 2 {
                huffman = try huffmanTable(&position, compressedEnd)
                statistics.compressedLiterals += 1
            } else {
                statistics.treelessLiterals += 1
            }
            guard let table = huffman else { throw RedisDecompressProblem("a block reuses a Huffman table that was never described") }
            var literals: [UInt8] = []
            literals.reserveCapacity(regenerated)
            if streams == 1 {
                try table.decode(input, start: position, end: compressedEnd, count: regenerated, into: &literals)
                statistics.singleStreamLiterals += 1
            } else {
                guard compressedEnd - position >= 6 else { throw .truncated }
                let sizes = (0..<3).map { Int(input[position + 2 * $0]) | Int(input[position + 2 * $0 + 1]) << 8 }
                let segment = (regenerated + 3) / 4
                var streamStart = position + 6
                for stream in 0..<4 {
                    let streamEnd = stream < 3 ? streamStart + sizes[stream] : compressedEnd
                    guard streamEnd <= compressedEnd, streamStart <= streamEnd else { throw .corrupt }
                    let count = stream < 3 ? segment : regenerated - 3 * segment
                    guard count >= 0 else { throw .corrupt }
                    try table.decode(input, start: streamStart, end: streamEnd, count: count, into: &literals)
                    streamStart = streamEnd
                }
                statistics.fourStreamLiterals += 1
            }
            index = compressedEnd
            return literals
        }

        /// A Huffman tree description: weights written directly, four bits each, or compressed with FSE.
        private mutating func huffmanTable(_ index: inout Int, _ end: Int) throws(RedisDecompressProblem) -> RedisDecompressZstdHuffman {
            guard index < end else { throw .truncated }
            let header = Int(input[index])
            index += 1
            var weights: [UInt8] = []
            if header >= 128 {
                let count = header - 127
                let byteCount = (count + 1) / 2
                guard byteCount <= end - index else { throw .truncated }
                for symbol in 0..<count {
                    let byte = input[index + symbol / 2]
                    weights.append(symbol % 2 == 0 ? byte >> 4 : byte & 0x0F)
                }
                index += byteCount
                statistics.directWeights += 1
            } else {
                guard header > 0, header <= end - index else { throw .truncated }
                let streamEnd = index + header
                let (table, used) = try RedisDecompressZstdFSE.read(input, start: index, end: streamEnd, maxSymbol: 11, maxAccuracyLog: 6)
                var reader = try RedisDecompressZstdBackwardBits(input, start: index + used, end: streamEnd)
                var first = Int(reader.read(table.accuracyLog))
                var second = Int(reader.read(table.accuracyLog))
                while true {
                    guard weights.count < 255 else { throw RedisDecompressProblem("a Huffman tree description is damaged") }
                    weights.append(table.symbols[first])
                    first = Int(table.baselines[first]) + Int(reader.read(Int(table.bitCounts[first])))
                    if reader.bitsLeft < 0 {
                        weights.append(table.symbols[second])
                        break
                    }
                    weights.append(table.symbols[second])
                    second = Int(table.baselines[second]) + Int(reader.read(Int(table.bitCounts[second])))
                    if reader.bitsLeft < 0 {
                        weights.append(table.symbols[first])
                        break
                    }
                }
                index = streamEnd
                statistics.fseWeights += 1
            }
            guard weights.count <= 255 else { throw RedisDecompressProblem("a Huffman tree description is damaged") }
            return try RedisDecompressZstdHuffman(weights: weights)
        }

        // MARK: Sequences

        /// The sequences section: how many, how each code’s table is given, then the FSE-coded bitstream, executed as
        /// it’s read.
        private mutating func sequences(_ start: Int, _ end: Int, literals: [UInt8], into output: inout RedisDecompressOutput) throws(RedisDecompressProblem) {
            var index = start
            guard index < end else { throw .truncated }
            let first = Int(input[index])
            var count = first
            if first == 0 {
                index += 1
                statistics.blocksWithoutSequences += 1
                try output.append(literals[...])
                return
            } else if first < 128 {
                index += 1
            } else if first < 255 {
                guard index + 1 < end else { throw .truncated }
                count = (first - 128) << 8 + Int(input[index + 1])
                index += 2
            } else {
                guard index + 2 < end else { throw .truncated }
                count = Int(input[index + 1]) + Int(input[index + 2]) << 8 + 0x7F00
                index += 3
            }
            guard index < end else { throw .truncated }
            let modes = input[index]
            index += 1
            guard modes & 0x03 == 0 else { throw RedisDecompressProblem("a block’s compression modes use reserved bits") }
            literalLengths = try table(mode: modes >> 6, previous: literalLengths, predefined: RedisDecompressZstdCodes.literalLengthTable,
                                       maxSymbol: 35, maxAccuracyLog: 9, &index, end)
            offsets = try table(mode: modes >> 4 & 0x03, previous: offsets, predefined: RedisDecompressZstdCodes.offsetTable,
                                maxSymbol: 31, maxAccuracyLog: 8, &index, end)
            matchLengths = try table(mode: modes >> 2 & 0x03, previous: matchLengths, predefined: RedisDecompressZstdCodes.matchLengthTable,
                                     maxSymbol: 52, maxAccuracyLog: 9, &index, end)
            guard let literalTable = literalLengths, let offsetTable = offsets, let matchTable = matchLengths else { throw .corrupt }

            var reader = try RedisDecompressZstdBackwardBits(input, start: index, end: end)
            var literalState = Int(reader.read(literalTable.accuracyLog))
            var offsetState = Int(reader.read(offsetTable.accuracyLog))
            var matchState = Int(reader.read(matchTable.accuracyLog))
            var literalIndex = 0
            for sequence in 0..<count {
                let offsetCode = Int(offsetTable.symbols[offsetState])
                let matchCode = Int(matchTable.symbols[matchState])
                let literalCode = Int(literalTable.symbols[literalState])
                guard offsetCode <= 31, matchCode <= 52, literalCode <= 35 else { throw .corrupt }
                let offsetValue = (1 << offsetCode) + Int(reader.read(offsetCode))
                let matchLength = RedisDecompressZstdCodes.matchLengthBaselines[matchCode] + Int(reader.read(RedisDecompressZstdCodes.matchLengthBits[matchCode]))
                let literalLength = RedisDecompressZstdCodes.literalLengthBaselines[literalCode]
                    + Int(reader.read(RedisDecompressZstdCodes.literalLengthBits[literalCode]))
                if sequence < count - 1 {
                    literalState = Int(literalTable.baselines[literalState]) + Int(reader.read(Int(literalTable.bitCounts[literalState])))
                    matchState = Int(matchTable.baselines[matchState]) + Int(reader.read(Int(matchTable.bitCounts[matchState])))
                    offsetState = Int(offsetTable.baselines[offsetState]) + Int(reader.read(Int(offsetTable.bitCounts[offsetState])))
                }
                guard reader.bitsLeft >= 0 else { throw RedisDecompressProblem("a block’s sequences run past their bitstream") }

                let offset = resolve(offsetValue, literalLength: literalLength)
                guard literalLength <= literals.count - literalIndex else { throw RedisDecompressProblem("a sequence uses more literals than there are") }
                try output.append(literals[literalIndex..<(literalIndex + literalLength)])
                literalIndex += literalLength
                guard offset > 0, offset <= output.count - frameStart else {
                    throw RedisDecompressProblem("a match reaches back further than the data goes")
                }
                guard offset <= windowSize else { throw RedisDecompressProblem("a match reaches back further than the frame’s window") }
                try output.copyMatch(distance: offset, length: matchLength)
            }
            guard reader.bitsLeft == 0 else { throw RedisDecompressProblem("a block’s sequences don’t use up their bitstream") }
            try output.append(literals[literalIndex...])
            statistics.sequences += count
        }

        /// The FSE table for one code, as its mode says.
        private mutating func table(mode: UInt8, previous: RedisDecompressZstdFSE?, predefined: RedisDecompressZstdFSE, maxSymbol: Int,
                                    maxAccuracyLog: Int, _ index: inout Int, _ end: Int) throws(RedisDecompressProblem) -> RedisDecompressZstdFSE {
            switch mode {
            case 0:
                statistics.predefinedTables += 1
                return predefined
            case 1:
                guard index < end else { throw .truncated }
                let symbol = input[index]
                index += 1
                guard Int(symbol) <= maxSymbol else { throw .corrupt }
                statistics.rleTables += 1
                return RedisDecompressZstdFSE(rle: symbol)
            case 2:
                let (table, used) = try RedisDecompressZstdFSE.read(input, start: index, end: end, maxSymbol: maxSymbol, maxAccuracyLog: maxAccuracyLog)
                index += used
                statistics.compressedTables += 1
                return table
            default:
                guard let previous else { throw RedisDecompressProblem("a block repeats a table that was never described") }
                statistics.repeatTables += 1
                return previous
            }
        }

        /// The match offset an offset value stands for, updating the repeat offsets (RFC 8878 §3.1.2.5).
        private mutating func resolve(_ value: Int, literalLength: Int) -> Int {
            guard value <= 3 else {
                let offset = value - 3
                repeats = (offset, repeats.0, repeats.1)
                return offset
            }
            statistics.repeatOffsets += 1
            var slot = value - 1
            if literalLength == 0 {
                slot += 1
                statistics.shiftedRepeatOffsets += 1
            }
            switch slot {
            case 0:
                return repeats.0
            case 1:
                let offset = repeats.1
                repeats = (offset, repeats.0, repeats.2)
                return offset
            case 2:
                let offset = repeats.2
                repeats = (offset, repeats.0, repeats.1)
                return offset
            default:
                let offset = repeats.0 - 1
                repeats = (offset, repeats.0, repeats.1)
                return offset
            }
        }
    }
}
