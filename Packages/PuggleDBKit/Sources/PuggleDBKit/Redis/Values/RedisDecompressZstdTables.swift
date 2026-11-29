import Foundation

// MARK: Bit streams

/// A Zstandard bitstream read backward: written forward, it’s read from its last byte, whose highest set bit marks
/// where the data begins, down toward its first. Reading past the first byte gives zeros, which the format relies on
/// at the very end of Huffman and FSE streams; `bitsLeft` going negative shows it happened.
struct RedisDecompressZstdBackwardBits {
    private let bytes: [UInt8]
    private let start: Int
    private let end: Int
    /// The bits not yet read, counted from the stream’s first bit.
    private(set) var bitsLeft: Int

    init(_ bytes: [UInt8], start: Int, end: Int) throws(RedisDecompressProblem) {
        guard start < end, end <= bytes.count else { throw RedisDecompressProblem("a bitstream is empty") }
        let last = bytes[end - 1]
        guard last != 0 else { throw RedisDecompressProblem("a bitstream doesn’t end with its marker bit") }
        self.bytes = bytes
        self.start = start
        self.end = end
        bitsLeft = (end - 1 - start) * 8 + (7 - last.leadingZeroBitCount)
    }

    /// Reads `count` bits (at most 56), most recent first, as a number.
    mutating func read(_ count: Int) -> UInt64 {
        guard count > 0 else { return 0 }
        bitsLeft -= count
        return bits(at: bitsLeft, count: count)
    }

    /// The next `count` bits without reading them.
    func peek(_ count: Int) -> UInt64 {
        bits(at: bitsLeft - count, count: count)
    }

    mutating func skip(_ count: Int) {
        bitsLeft -= count
    }

    /// `count` bits starting at bit `position` of the stream (zeros below its first bit).
    private func bits(at position: Int, count: Int) -> UInt64 {
        if position < 0 {
            let available = count + position
            return available > 0 ? bits(at: 0, count: available) << UInt64(-position) : 0
        }
        let first = start + position >> 3
        let shift = position & 7
        var value: UInt64 = 0
        let last = min(end, first + 8)
        var index = last - 1
        while index >= first {
            value = value << 8 | UInt64(bytes[index])
            index -= 1
        }
        value >>= UInt64(shift)
        if count + shift > 64, first + 8 < end {
            value |= UInt64(bytes[first + 8]) << UInt64(64 - shift)
        }
        return count >= 64 ? value : value & ((1 << UInt64(count)) - 1)
    }
}

/// A bitstream read forward, least significant bit first, as FSE table descriptions are written. Reading past the end
/// gives zeros; `isOverrun` says whether that happened.
struct RedisDecompressZstdForwardBits {
    private let bytes: [UInt8]
    private let start: Int
    private let end: Int
    private(set) var position = 0

    init(_ bytes: [UInt8], start: Int, end: Int) {
        self.bytes = bytes
        self.start = start
        self.end = end
    }

    mutating func read(_ count: Int) -> Int {
        var value = 0
        for offset in 0..<count {
            let bit = position + offset
            let index = start + bit >> 3
            if index < end, bytes[index] >> UInt8(bit & 7) & 1 == 1 { value |= 1 << offset }
        }
        position += count
        return value
    }

    mutating func rewind(_ count: Int) {
        position -= count
    }

    var isOverrun: Bool { start + (position + 7) >> 3 > end }

    /// The whole bytes read, counting a partly read byte.
    var bytesRead: Int { (position + 7) >> 3 }
}

// MARK: FSE

/// A finite state entropy decoding table: for each state, its symbol, how many bits the next state needs, and the
/// baseline they’re added to.
struct RedisDecompressZstdFSE: Equatable {
    var accuracyLog: Int
    var symbols: [UInt8]
    var bitCounts: [UInt8]
    var baselines: [Int32]

    /// The table for normalized probabilities, `-1` meaning “less than one”, as RFC 8878 §4.1.1 spreads them.
    init(probabilities: [Int], accuracyLog: Int) throws(RedisDecompressProblem) {
        let size = 1 << accuracyLog
        var symbols = [UInt8](repeating: 0, count: size)
        var highThreshold = size - 1
        for (symbol, probability) in probabilities.enumerated() where probability == -1 {
            symbols[highThreshold] = UInt8(symbol)
            highThreshold -= 1
        }
        let step = (size >> 1) + (size >> 3) + 3
        let mask = size - 1
        var position = 0
        for (symbol, probability) in probabilities.enumerated() where probability > 0 {
            for _ in 0..<probability {
                symbols[position] = UInt8(symbol)
                repeat { position = (position + step) & mask } while position > highThreshold
            }
        }
        guard position == 0 else { throw RedisDecompressProblem("an FSE table doesn’t add up") }
        var next = probabilities.map { $0 == -1 ? 1 : $0 }
        var bitCounts = [UInt8](repeating: 0, count: size)
        var baselines = [Int32](repeating: 0, count: size)
        for index in 0..<size {
            let symbol = Int(symbols[index])
            let state = next[symbol]
            next[symbol] += 1
            let bits = accuracyLog - (Int.bitWidth - 1 - state.leadingZeroBitCount)
            bitCounts[index] = UInt8(bits)
            baselines[index] = Int32((state << bits) - size)
        }
        self.accuracyLog = accuracyLog
        self.symbols = symbols
        self.bitCounts = bitCounts
        self.baselines = baselines
    }

    /// A table that always gives one symbol (RLE mode), which reads no bits.
    init(rle symbol: UInt8) {
        accuracyLog = 0
        symbols = [symbol]
        bitCounts = [0]
        baselines = [0]
    }

    /// Reads a table description (RFC 8878 §4.1.1) forward from `start`, and how many bytes it took.
    static func read(_ bytes: [UInt8], start: Int, end: Int, maxSymbol: Int, maxAccuracyLog: Int) throws(RedisDecompressProblem) -> (RedisDecompressZstdFSE, Int) {
        var reader = RedisDecompressZstdForwardBits(bytes, start: start, end: end)
        let accuracyLog = 5 + reader.read(4)
        guard accuracyLog <= maxAccuracyLog else { throw RedisDecompressProblem("an FSE table’s accuracy is higher than allowed") }
        var remaining = 1 << accuracyLog
        var probabilities: [Int] = []
        while remaining > 0, probabilities.count <= maxSymbol {
            let bits = (Int.bitWidth - 1 - (remaining + 1).leadingZeroBitCount) + 1
            var value = reader.read(bits)
            let lowerMask = (1 << (bits - 1)) - 1
            let threshold = (1 << bits) - 1 - (remaining + 1)
            if value & lowerMask < threshold {
                reader.rewind(1)
                value &= lowerMask
            } else if value > lowerMask {
                value -= threshold
            }
            let probability = value - 1
            remaining -= abs(probability)
            probabilities.append(probability)
            if probability == 0 {
                var repeats = reader.read(2)
                while true {
                    for _ in 0..<repeats where probabilities.count <= maxSymbol { probabilities.append(0) }
                    guard repeats == 3 else { break }
                    repeats = reader.read(2)
                }
            }
        }
        guard remaining == 0, probabilities.count <= maxSymbol + 1, !reader.isOverrun else {
            throw RedisDecompressProblem("an FSE table description is damaged")
        }
        return (try RedisDecompressZstdFSE(probabilities: probabilities, accuracyLog: accuracyLog), reader.bytesRead)
    }
}

// MARK: Huffman

/// A Huffman decoding table indexed by the next `maxBits` bits: each entry’s symbol and code length.
struct RedisDecompressZstdHuffman {
    var maxBits: Int
    var symbols: [UInt8]
    var lengths: [UInt8]

    /// The table for the weights of every symbol but the last, whose weight is what makes the total a power of two
    /// (RFC 8878 §4.2.1).
    init(weights given: [UInt8]) throws(RedisDecompressProblem) {
        var total = 0
        for weight in given where weight > 0 {
            guard weight <= 11 else { throw RedisDecompressProblem("a Huffman weight is too big") }
            total += 1 << (Int(weight) - 1)
        }
        guard total > 0 else { throw RedisDecompressProblem("a Huffman table has no symbols") }
        let maxBits = Int.bitWidth - total.leadingZeroBitCount
        let remainder = (1 << maxBits) - total
        guard maxBits <= 11, remainder > 0, remainder & (remainder - 1) == 0 else {
            throw RedisDecompressProblem("a Huffman table’s weights don’t add up")
        }
        let weights = given + [UInt8(Int.bitWidth - remainder.leadingZeroBitCount)]
        let size = 1 << maxBits
        var symbols = [UInt8](repeating: 0, count: size)
        var lengths = [UInt8](repeating: 0, count: size)
        var position = 0
        for weight in 1...maxBits {
            for (symbol, symbolWeight) in weights.enumerated() where Int(symbolWeight) == weight {
                let span = 1 << (weight - 1)
                guard position + span <= size else { throw RedisDecompressProblem("a Huffman table’s weights don’t add up") }
                for index in position..<(position + span) {
                    symbols[index] = UInt8(symbol)
                    lengths[index] = UInt8(maxBits + 1 - weight)
                }
                position += span
            }
        }
        guard position == size else { throw RedisDecompressProblem("a Huffman table’s weights don’t add up") }
        self.maxBits = maxBits
        self.symbols = symbols
        self.lengths = lengths
    }

    /// Decodes `count` symbols from one backward stream, which they must use up exactly.
    func decode(_ bytes: [UInt8], start: Int, end: Int, count: Int, into output: inout [UInt8]) throws(RedisDecompressProblem) {
        guard count > 0 else {
            guard start == end else { throw RedisDecompressProblem("a Huffman stream has data but no symbols") }
            return
        }
        var reader = try RedisDecompressZstdBackwardBits(bytes, start: start, end: end)
        for _ in 0..<count {
            let index = Int(reader.peek(maxBits))
            output.append(symbols[index])
            reader.skip(Int(lengths[index]))
        }
        guard reader.bitsLeft == 0 else { throw RedisDecompressProblem("a Huffman stream doesn’t end where its symbols do") }
    }
}

// MARK: Constants

enum RedisDecompressZstdCodes {
    static let literalLengthBaselines: [Int] = Array(0...15) + [16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]
    static let literalLengthBits: [Int] = Array(repeating: 0, count: 16) + [1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
    static let matchLengthBaselines: [Int] = Array(3...34) + [35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387,
                                                               32771, 65539]
    static let matchLengthBits: [Int] = Array(repeating: 0, count: 32) + [1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]

    static let literalLengthDefaults = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1]
    static let matchLengthDefaults = [1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
                                      1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1]
    static let offsetDefaults = [1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1]

    // The predefined tables never fail to build: their probabilities are the specification’s own.
    static let literalLengthTable = try! RedisDecompressZstdFSE(probabilities: literalLengthDefaults, accuracyLog: 6)
    static let matchLengthTable = try! RedisDecompressZstdFSE(probabilities: matchLengthDefaults, accuracyLog: 6)
    static let offsetTable = try! RedisDecompressZstdFSE(probabilities: offsetDefaults, accuracyLog: 5)
}
