import Foundation

/// `hierarchyid`: a path like `/1/3.5/-2/`, held as a bit string of levels. Each number has a prefix that picks its
/// range, then its offset in that range with fixed “anti-ambiguity” bits mixed in, then one bit: 1 when a slash follows
/// it, 0 when a dot does (then the number is stored one higher). Zero bits pad the last byte. The root `/` is empty.
enum TDSHierarchyID {
    /// One of the thirteen ranges a level’s number can fall in.
    private struct Range {
        /// The prefix bits that pick the range.
        let prefix: [Bool]
        /// The offset’s layout: `.` for a bit of the offset (most significant first), `0` and `1` for fixed bits.
        let pattern: [UInt8]
        let low: Int64
        let high: Int64

        init(_ prefix: String, _ pattern: String, _ low: Int64, _ high: Int64) {
            self.prefix = prefix.map { $0 == "1" }
            self.pattern = Array(pattern.utf8)
            self.low = low
            self.high = high
        }

        /// How many bits of the pattern carry the offset.
        var valueBits: Int { pattern.filter { $0 == UInt8(ascii: ".") }.count }
    }

    /// The ranges, from the most negative numbers to the most positive.
    private static let ranges: [Range] = [
        Range("000100", "..............0.....................0......0...0.1...", -281_479_271_682_120, -4_294_971_465),
        Range("000101", "...................0......0...0.1...", -4_294_971_464, -4_169),
        Range("000110", ".....0...0.1...", -4_168, -73),
        Range("0010", "..0.1...", -72, -9),
        Range("00111", "...", -8, -1),
        Range("01", "..", 0, 3),
        Range("100", "..", 4, 7),
        Range("101", "...", 8, 15),
        Range("110", "..0.1...", 16, 79),
        Range("1110", "...0...0.1...", 80, 1_103),
        Range("11110", ".....0...0.1...", 1_104, 5_199),
        Range("111110", "...................0......0...0.1...", 5_200, 4_294_972_495),
        Range("111111", "..............0.....................0......0...0.1...", 4_294_972_496, 281_479_271_683_151),
    ]

    /// The most bytes a value takes.
    static let maximumLength = 892

    // MARK: Bytes to a path

    /// The path the bytes hold (`/` for none); nil when they aren’t a hierarchyid’s.
    static func path(_ bytes: UnsafeRawBufferPointer) -> String? {
        let bitCount = bytes.count * 8
        func bit(_ index: Int) -> Bool { bytes[index >> 3] & (0x80 >> UInt8(index & 7)) != 0 }
        var lastSetBit = -1
        for index in stride(from: bitCount - 1, through: 0, by: -1) where bit(index) {
            lastSetBit = index
            break
        }
        var text = "/"
        var position = 0
        var label = ""
        while position <= lastSetBit {
            guard let range = ranges.first(where: { range in
                position + range.prefix.count <= bitCount && range.prefix.indices.allSatisfy { bit(position + $0) == range.prefix[$0] }
            }) else { return nil }
            position += range.prefix.count
            guard position + range.pattern.count + 1 <= bitCount else { return nil }
            var offset: Int64 = 0
            for symbol in range.pattern {
                let value = bit(position)
                position += 1
                switch symbol {
                case UInt8(ascii: "."): offset = offset << 1 | (value ? 1 : 0)
                case UInt8(ascii: "1"): guard value else { return nil }
                default: guard !value else { return nil }
                }
            }
            let isReal = bit(position)
            position += 1
            let number = range.low + offset
            label += String(isReal ? number : number - 1)
            if isReal {
                text += label + "/"
                label = ""
            } else {
                label += "."
            }
        }
        return label.isEmpty ? text : nil
    }

    // MARK: A path to bytes

    /// The bytes for a path (`/`, `/1/`, `/1/3.5/-2/`), or a sentence about why it isn’t one.
    static func bytes(_ text: String) -> Result<[UInt8], SQLServerValueError> {
        let path = text.trimmingCharacters(in: .whitespaces)
        let problem = SQLServerValueError("“\(text)” isn’t a hierarchyid path: write it like / for the root, /1/ or /1/3.5/-2/.")
        guard path.hasPrefix("/"), path.hasSuffix("/") else { return .failure(problem) }
        var bits: [Bool] = []
        for label in path.dropFirst().dropLast().split(separator: "/", omittingEmptySubsequences: false) where !(path == "/" && label.isEmpty) {
            let numbers = label.split(separator: ".", omittingEmptySubsequences: false)
            guard !label.isEmpty else { return .failure(problem) }
            for (index, numberText) in numbers.enumerated() {
                guard !numberText.hasPrefix("+"), let number = Int64(numberText) else { return .failure(problem) }
                let isLast = index == numbers.count - 1
                let (stored, overflow) = number.addingReportingOverflow(isLast ? 0 : 1)
                guard !overflow, let range = ranges.first(where: { $0.low <= stored && stored <= $0.high }) else {
                    return .failure(SQLServerValueError("“\(text)” isn’t a hierarchyid path: \(numberText) is outside the numbers a level can hold."))
                }
                bits += range.prefix
                let offset = UInt64(stored - range.low)
                var remaining = range.valueBits
                for symbol in range.pattern {
                    switch symbol {
                    case UInt8(ascii: "."):
                        remaining -= 1
                        bits.append(offset >> UInt64(remaining) & 1 == 1)
                    case UInt8(ascii: "1"): bits.append(true)
                    default: bits.append(false)
                    }
                }
                bits.append(isLast)
            }
        }
        var bytes = [UInt8](repeating: 0, count: (bits.count + 7) / 8)
        for (index, value) in bits.enumerated() where value { bytes[index >> 3] |= 0x80 >> UInt8(index & 7) }
        guard bytes.count <= maximumLength else {
            return .failure(SQLServerValueError("“\(text)” is too deep for a hierarchyid, which takes at most \(maximumLength) bytes."))
        }
        return .success(bytes)
    }

    // MARK: Order

    /// Orders two paths the way SQL Server does, depth first: a node before its children, `/1/` before `/1.1/` before
    /// `/2/`. Nil when either isn’t a path.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard case .success(let left) = bytes(lhs), case .success(let right) = bytes(rhs) else { return nil }
        for (l, r) in zip(left, right) where l != r { return l < r ? .orderedAscending : .orderedDescending }
        return left.count == right.count ? .orderedSame : left.count < right.count ? .orderedAscending : .orderedDescending
    }
}
