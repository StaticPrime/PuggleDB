import Foundation

/// DAX's order-preserving encoding of a decimal number: how a sort key of type N is written inside a DAX key, so keys
/// compare in byte order the way their numbers do.
///
/// The encoding depends on how a number is written (`100` and `1E2` encode differently), so PuggleDB always encodes the
/// number the way DynamoDB writes it back (`DynamoDBNumber.canonicalText`): the same item has the same key bytes whoever
/// typed it, and DAX's cache finds it again.
enum DAXLexDecimal {
    /// The powers of ten a decoded number may have (exclusive): a `DynamoDBNumber` holds no larger one, and DynamoDB's
    /// own range (1E-130 to 1E126) is far inside it.
    static let largestExponent = 100_000

    /// The bytes for a number, from its value as DynamoDB writes it.
    static func encode(_ number: DynamoDBNumber) -> [UInt8] {
        guard !number.isZero else { return [0x80] }
        // DynamoDB writes whole numbers out in full, so their trailing zeros are digits; a fraction has none.
        var unscaled = number.digits
        if number.exponent > unscaled.count {
            unscaled += repeatElement(0, count: number.exponent - unscaled.count)
        }
        return encode(negative: number.isNegative, digits: unscaled, exponent: number.exponent)
    }

    /// The bytes for ±0.d₁d₂…dₙ × 10^exponent, where `digits` (0–9 each, the first not zero) are written as they are,
    /// trailing zeros included.
    static func encode(negative: Bool, digits: [UInt8], exponent: Int) -> [UInt8] {
        guard !digits.isEmpty else { return [0x80] }
        var bytes: [UInt8] = []
        let wide = UInt32(bitPattern: Int32(truncatingIfNeeded: exponent))
        switch (negative, exponent) {
        case (false, -62..<62): bytes.append(UInt8(0xC0 + exponent))
        case (false, 62...): bytes.append(0xFE); appendBigEndian(wide ^ 0x8000_0000, to: &bytes)
        case (false, _): bytes.append(0x81); appendBigEndian(wide ^ 0x8000_0000, to: &bytes)
        case (true, -62..<62): bytes.append(UInt8(0x3F - exponent))
        case (true, 62...): bytes.append(0x01); appendBigEndian(wide ^ 0x7FFF_FFFF, to: &bytes)
        case (true, _): bytes.append(0x7E); appendBigEndian(wide ^ 0x7FFF_FFFF, to: &bytes)
        }

        // Digits in groups of three, the last padded with zeros; the terminator says how many padding digits there are.
        var padded = digits
        let terminator: Int
        switch digits.count % 3 {
        case 0: terminator = 2
        case 1: padded += [0, 0]; terminator = 0
        default: padded += [0]; terminator = 1
        }
        var codes: [Int] = []
        codes.reserveCapacity(padded.count / 3 + 1)
        for start in stride(from: 0, to: padded.count, by: 3) {
            let group = Int(padded[start]) * 100 + Int(padded[start + 1]) * 10 + Int(padded[start + 2])
            codes.append(negative ? 1011 - group : group + 12)
        }
        codes.append(negative ? 1023 - terminator : terminator)

        // Ten bits a code, most significant bit first, the last byte padded with zero bits.
        var pending: UInt32 = 0
        var pendingBits = 0
        for code in codes {
            pending = pending << 10 | UInt32(code)
            pendingBits += 10
            while pendingBits >= 8 {
                pendingBits -= 8
                bytes.append(UInt8(truncatingIfNeeded: pending >> UInt32(pendingBits)))
            }
            pending &= (1 << UInt32(pendingBits)) - 1
        }
        if pendingBits > 0 {
            bytes.append(UInt8(truncatingIfNeeded: pending << UInt32(8 - pendingBits)))
        }
        return bytes
    }

    /// The number encoded at the start of `bytes`, or nil when they aren't an encoded number. Bytes after it are ignored.
    static func decode(_ bytes: some Collection<UInt8>) -> DynamoDBNumber? {
        let bytes = Array(bytes)
        guard let first = bytes.first else { return nil }
        if first == 0x80 { return DynamoDBNumber(0) }
        let negative = first < 0x80
        var index = 1
        let exponent: Int
        switch first {
        case 0xFE, 0x81, 0x01, 0x7E:
            guard bytes.count >= 5 else { return nil }
            let wide = bytes[1...4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            exponent = Int(Int32(bitPattern: wide ^ (negative ? 0x7FFF_FFFF : 0x8000_0000)))
            index = 5
        default:
            exponent = negative ? 0x3F - Int(first) : Int(first) - 0xC0
        }

        guard abs(exponent) < largestExponent else { return nil }

        // Read ten-bit codes until the terminator.
        var digits: [UInt8] = []
        var bitPosition = index * 8
        while true {
            guard bitPosition + 10 <= bytes.count * 8 else { return nil }
            var code = 0
            for bit in bitPosition..<bitPosition + 10 {
                code = code << 1 | Int(bytes[bit / 8] >> (7 - UInt8(bit % 8)) & 1)
            }
            bitPosition += 10
            let isTerminator = negative ? code > 1011 : code < 12
            if isTerminator {
                let padding = 2 - (negative ? 1023 - code : code)
                guard (0...2).contains(padding), digits.count >= 3 else { return nil }
                digits.removeLast(padding)
                break
            }
            let group = negative ? 1011 - code : code - 12
            guard (0...999).contains(group) else { return nil }
            digits += [UInt8(group / 100), UInt8(group / 10 % 10), UInt8(group % 10)]
        }
        guard !digits.isEmpty else { return nil }
        let digitText = String(decoding: digits.map { $0 + UInt8(ascii: "0") }, as: UTF8.self)
        return DynamoDBNumber((negative ? "-" : "") + "0." + digitText + "E" + String(exponent))?.canonical
    }

    private static func appendBigEndian(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes += [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }
}
