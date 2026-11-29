import Foundation

/// LZ4: the block format, and the frame format around it (with the legacy frame and skippable frames).
enum RedisDecompressLZ4 {
    static let frameMagic: UInt32 = 0x184D_2204
    static let legacyMagic: UInt32 = 0x184C_2102
    /// A legacy frame’s blocks each decompress to at most 8 MiB.
    private static let legacyBlockSize = 8 << 20

    // MARK: Blocks

    /// Decodes one block of the LZ4 block format onto the end of `output`. Matches may reach back to `historyStart`,
    /// earlier output that linked blocks share.
    static func decodeBlock(_ input: UnsafeBufferPointer<UInt8>, into output: inout RedisDecompressOutput,
                            historyStart: Int) throws(RedisDecompressProblem) {
        let end = input.count
        var index = 0
        func length(_ initial: Int) throws(RedisDecompressProblem) -> Int {
            var length = initial
            guard initial == 15 else { return length }
            while true {
                guard index < end else { throw .truncated }
                let byte = input[index]
                index += 1
                length += Int(byte)
                if byte != 255 { return length }
            }
        }
        while index < end {
            let token = input[index]
            index += 1
            let literals = try length(Int(token >> 4))
            guard literals <= end - index else { throw .truncated }
            try output.append(UnsafeBufferPointer(rebasing: input[index..<(index + literals)]))
            index += literals
            // The last sequence has literals only.
            guard index < end else { break }
            guard index + 2 <= end else { throw .truncated }
            let distance = Int(input[index]) | Int(input[index + 1]) << 8
            index += 2
            guard distance > 0, distance <= output.count - historyStart else {
                throw RedisDecompressProblem("a match reaches back before the start of the data")
            }
            let match = try length(Int(token & 15)) + 4
            try output.copyMatch(distance: distance, length: match)
        }
    }

    /// One block on its own that decompresses to `size` bytes, as MessagePack’s LZ4 extensions hold them.
    static func decodeBlock(_ input: ArraySlice<UInt8>, size: Int, limit: Int) throws(RedisDecompressProblem) -> [UInt8] {
        guard size >= 0, size <= limit else { throw .tooLarge(limit) }
        var output = RedisDecompressOutput(limit: size, expected: size)
        var problem: RedisDecompressProblem?
        input.withUnsafeBufferPointer { buffer in
            do throws(RedisDecompressProblem) { try decodeBlock(buffer, into: &output, historyStart: 0) } catch { problem = error }
        }
        if let problem { throw problem == .tooLarge(size) ? RedisDecompressProblem("it decompresses to more than the \(size) bytes it says") : problem }
        guard output.count == size else { throw RedisDecompressProblem("it decompresses to \(output.count) bytes, not the \(size) it says") }
        return Array(output.bytes)
    }

    // MARK: Frames

    /// Decompresses LZ4 frames one after another (legacy frames too), skipping skippable frames.
    static func decompress(_ input: [UInt8], limit: Int) throws(RedisDecompressProblem) -> Data {
        var output = RedisDecompressOutput(limit: limit, expected: min(input.count * 3, limit))
        var index = 0
        var frames = 0
        while index < input.count {
            let magic = UInt32(try RedisDecompressRead.littleEndian(input, at: index, count: 4))
            if magic == frameMagic {
                index = try decodeFrame(input, at: index + 4, into: &output)
            } else if magic & 0xFFFF_FFF0 == 0x184D_2A50 {
                let size = Int(try RedisDecompressRead.littleEndian(input, at: index + 4, count: 4))
                guard size <= input.count - index - 8 else { throw .truncated }
                index += 8 + size
            } else if magic == legacyMagic {
                index = try decodeLegacyFrame(input, at: index + 4, into: &output)
            } else {
                throw RedisDecompressProblem(frames == 0 ? "it doesn’t start with an LZ4 frame" : "there’s data after the last LZ4 frame")
            }
            frames += 1
        }
        guard frames > 0 else { throw RedisDecompressProblem("it’s empty") }
        return output.data()
    }

    /// Decodes a frame whose descriptor starts at `start` (after the magic number) and returns where it ends.
    private static func decodeFrame(_ input: [UInt8], at start: Int, into output: inout RedisDecompressOutput) throws(RedisDecompressProblem) -> Int {
        guard start + 2 <= input.count else { throw .truncated }
        let flags = input[start]
        let blockDescriptor = input[start + 1]
        guard flags >> 6 == 1 else { throw RedisDecompressProblem("it’s a version of the LZ4 frame format PuggleDB doesn’t know") }
        guard flags & 0x02 == 0, blockDescriptor & 0x8F == 0 else { throw RedisDecompressProblem("its frame descriptor uses reserved bits") }
        let independentBlocks = flags & 0x20 != 0
        let blockChecksums = flags & 0x10 != 0
        let hasContentSize = flags & 0x08 != 0
        let contentChecksum = flags & 0x04 != 0
        let hasDictionary = flags & 0x01 != 0
        let maxBlockSize: Int
        switch blockDescriptor >> 4 & 0x07 {
        case 4: maxBlockSize = 64 << 10
        case 5: maxBlockSize = 256 << 10
        case 6: maxBlockSize = 1 << 20
        case 7: maxBlockSize = 4 << 20
        default: throw RedisDecompressProblem("its block size isn’t one LZ4 allows")
        }
        var index = start + 2
        var contentSize: UInt64?
        if hasContentSize {
            contentSize = try RedisDecompressRead.littleEndian(input, at: index, count: 8)
            index += 8
        }
        if hasDictionary { throw RedisDecompressProblem("it was compressed with a dictionary, which PuggleDB doesn’t have") }
        guard index < input.count else { throw .truncated }
        let headerChecksum = UInt8(truncatingIfNeeded: RedisDecompressChecksum.xxh32(input[start..<index]) >> 8)
        guard headerChecksum == input[index] else { throw RedisDecompressProblem("its frame descriptor’s checksum doesn’t match") }
        index += 1

        let frameStart = output.count
        while true {
            let word = UInt32(try RedisDecompressRead.littleEndian(input, at: index, count: 4))
            index += 4
            if word == 0 { break }
            let isStored = word & 0x8000_0000 != 0
            let size = Int(word & 0x7FFF_FFFF)
            guard size <= maxBlockSize else { throw RedisDecompressProblem("a block is bigger than the frame allows") }
            guard size <= input.count - index else { throw .truncated }
            let block = input[index..<(index + size)]
            if isStored {
                try output.append(block)
            } else {
                var problem: RedisDecompressProblem?
                let blockStart = output.count
                block.withUnsafeBufferPointer { buffer in
                    do throws(RedisDecompressProblem) {
                        try decodeBlock(buffer, into: &output, historyStart: independentBlocks ? blockStart : frameStart)
                    } catch {
                        problem = error
                    }
                }
                if let problem { throw problem }
                guard output.count - blockStart <= maxBlockSize else { throw RedisDecompressProblem("a block decompresses to more than the frame allows") }
            }
            index += size
            if blockChecksums {
                let stored = UInt32(try RedisDecompressRead.littleEndian(input, at: index, count: 4))
                guard stored == RedisDecompressChecksum.xxh32(block) else { throw RedisDecompressProblem("a block’s checksum doesn’t match") }
                index += 4
            }
        }
        if contentChecksum {
            let stored = UInt32(try RedisDecompressRead.littleEndian(input, at: index, count: 4))
            guard stored == RedisDecompressChecksum.xxh32(output.bytes[frameStart...]) else {
                throw RedisDecompressProblem("the content checksum doesn’t match")
            }
            index += 4
        }
        if let contentSize, UInt64(output.count - frameStart) != contentSize {
            throw RedisDecompressProblem("it decompresses to \(output.count - frameStart) bytes, not the \(contentSize) its frame says")
        }
        return index
    }

    /// Decodes a legacy frame’s blocks, which run until the data ends or another frame starts.
    private static func decodeLegacyFrame(_ input: [UInt8], at start: Int, into output: inout RedisDecompressOutput) throws(RedisDecompressProblem) -> Int {
        var index = start
        while index + 4 <= input.count {
            let size = UInt32(try RedisDecompressRead.littleEndian(input, at: index, count: 4))
            if size == frameMagic || size == legacyMagic || size & 0xFFFF_FFF0 == 0x184D_2A50 { break }
            index += 4
            guard Int(size) <= input.count - index else { throw .truncated }
            var problem: RedisDecompressProblem?
            let blockStart = output.count
            input[index..<(index + Int(size))].withUnsafeBufferPointer { buffer in
                do throws(RedisDecompressProblem) { try decodeBlock(buffer, into: &output, historyStart: blockStart) } catch { problem = error }
            }
            if let problem { throw problem }
            guard output.count - blockStart <= legacyBlockSize else { throw .corrupt }
            index += Int(size)
        }
        guard index == input.count || index + 4 <= input.count else { throw .truncated }
        return index
    }
}
