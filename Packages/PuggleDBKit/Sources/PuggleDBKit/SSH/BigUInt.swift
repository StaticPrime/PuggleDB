/// A non-negative integer of any size, with just what SSH needs: Diffie-Hellman's modular exponentiation (with
/// Montgomery multiplication and a fixed window, so its run time doesn't depend on the secret exponent's bits), and
/// the remainders that complete an RSA private key. Limbs are 64-bit, least significant first, with no zero limbs at
/// the top.
struct BigUInt: Hashable, Sendable, Comparable, CustomStringConvertible {
    private(set) var limbs: [UInt64]

    init() {
        limbs = []
    }

    init(_ value: UInt64) {
        limbs = value == 0 ? [] : [value]
    }

    private init(limbs: [UInt64]) {
        self.limbs = limbs
        normalize()
    }

    /// The number a big-endian byte string spells, leading zeros allowed.
    init(bigEndian bytes: some Collection<UInt8>) {
        let raw = Array(bytes)
        var limbs = [UInt64](repeating: 0, count: (raw.count + 7) / 8)
        for (index, byte) in raw.reversed().enumerated() {
            limbs[index / 8] |= UInt64(byte) << (UInt64(index % 8) * 8)
        }
        self.init(limbs: limbs)
    }

    private mutating func normalize() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    var isZero: Bool { limbs.isEmpty }

    /// The number of bits up to the highest one set; 0 for zero.
    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return limbs.count * 64 - top.leadingZeroBitCount
    }

    func bit(_ index: Int) -> Bool {
        let limb = index / 64
        guard limb < limbs.count else { return false }
        return limbs[limb] >> UInt64(index % 64) & 1 == 1
    }

    /// The big-endian bytes without leading zeros (empty for zero).
    var bigEndianBytes: [UInt8] {
        bigEndianBytes(count: (bitWidth + 7) / 8)
    }

    /// The big-endian bytes left-padded with zeros to `count`. The number must fit.
    func bigEndianBytes(count: Int) -> [UInt8] {
        precondition(count * 8 >= bitWidth, "The number doesn't fit in \(count) bytes.")
        var bytes = [UInt8](repeating: 0, count: count)
        for index in 0..<min(count, limbs.count * 8) {
            bytes[count - 1 - index] = UInt8(truncatingIfNeeded: limbs[index / 8] >> (UInt64(index % 8) * 8))
        }
        return bytes
    }

    var description: String { "0x" + bigEndianBytes.map { String($0, radix: 16).leftPadded(to: 2) }.joined() }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        compare(lhs.limbs, rhs.limbs) < 0
    }

    private static func compare(_ a: [UInt64], _ b: [UInt64]) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        for index in stride(from: a.count - 1, through: 0, by: -1) where a[index] != b[index] {
            return a[index] < b[index] ? -1 : 1
        }
        return 0
    }

    // MARK: Arithmetic

    static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        var result = [UInt64](repeating: 0, count: max(lhs.limbs.count, rhs.limbs.count) + 1)
        var carry: UInt64 = 0
        for index in 0..<result.count - 1 {
            let a = index < lhs.limbs.count ? lhs.limbs[index] : 0
            let b = index < rhs.limbs.count ? rhs.limbs[index] : 0
            let (sum1, overflow1) = a.addingReportingOverflow(b)
            let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
            result[index] = sum2
            carry = (overflow1 ? 1 : 0) + (overflow2 ? 1 : 0)
        }
        result[result.count - 1] = carry
        return BigUInt(limbs: result)
    }

    /// `lhs - rhs`; `rhs` must not be larger.
    static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(rhs <= lhs, "BigUInt subtraction would go below zero.")
        var result = lhs.limbs
        var borrow: UInt64 = 0
        for index in 0..<result.count {
            let b = index < rhs.limbs.count ? rhs.limbs[index] : 0
            let (difference1, underflow1) = result[index].subtractingReportingOverflow(b)
            let (difference2, underflow2) = difference1.subtractingReportingOverflow(borrow)
            result[index] = difference2
            borrow = (underflow1 ? 1 : 0) + (underflow2 ? 1 : 0)
        }
        return BigUInt(limbs: result)
    }

    static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        guard !lhs.isZero, !rhs.isZero else { return BigUInt() }
        var result = [UInt64](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            for j in 0..<rhs.limbs.count {
                let (high, low) = lhs.limbs[i].multipliedFullWidth(by: rhs.limbs[j])
                let (sum1, overflow1) = result[i + j].addingReportingOverflow(low)
                let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
                result[i + j] = sum2
                carry = high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
            }
            result[i + rhs.limbs.count] = carry
        }
        return BigUInt(limbs: result)
    }

    /// The remainder of `lhs / rhs`, by binary long division: slow for huge numbers, but only used on key material
    /// a few thousand bits long, once.
    static func % (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(!rhs.isZero, "BigUInt division by zero.")
        guard lhs >= rhs else { return lhs }
        var remainder = BigUInt()
        for index in stride(from: lhs.bitWidth - 1, through: 0, by: -1) {
            remainder.shiftLeftOne(insertingBit: lhs.bit(index))
            if remainder >= rhs { remainder = remainder - rhs }
        }
        return remainder
    }

    private mutating func shiftLeftOne(insertingBit bit: Bool) {
        var carry: UInt64 = bit ? 1 : 0
        for index in limbs.indices {
            let next = limbs[index] >> 63
            limbs[index] = limbs[index] << 1 | carry
            carry = next
        }
        if carry != 0 { limbs.append(carry) }
    }

    // MARK: Modular exponentiation

    /// `self^exponent mod modulus` for an odd modulus above 1, with Montgomery multiplication and a fixed 4-bit
    /// window whose table lookups touch every entry. The run time depends on the exponent's length, not its bits.
    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        precondition(modulus.bit(0) && modulus > BigUInt(1), "Montgomery exponentiation needs an odd modulus above 1.")
        let montgomery = Montgomery(modulus: modulus)
        let base = montgomery.enter(self % modulus)
        var table = [montgomery.one]
        for index in 1..<16 { table.append(montgomery.multiply(table[index - 1], base)) }
        var result = montgomery.one
        let windows = (exponent.bitWidth + 3) / 4
        for window in stride(from: windows - 1, through: 0, by: -1) {
            for _ in 0..<4 { result = montgomery.multiply(result, result) }
            var digit = 0
            for bitIndex in 0..<4 where exponent.bit(window * 4 + bitIndex) { digit |= 1 << bitIndex }
            result = montgomery.multiply(result, Self.select(table, digit))
        }
        return montgomery.leave(result)
    }

    /// The table entry at `index`, reading every entry so the access pattern doesn't reveal the index.
    private static func select(_ table: [[UInt64]], _ index: Int) -> [UInt64] {
        var selected = [UInt64](repeating: 0, count: table[0].count)
        for (position, entry) in table.enumerated() {
            let mask = UInt64(0) &- UInt64(position == index ? 1 : 0)
            for limb in selected.indices { selected[limb] |= entry[limb] & mask }
        }
        return selected
    }

    /// Montgomery arithmetic modulo an odd number: values are kept as `a·R mod n`, with R = 2^(64·k).
    private struct Montgomery {
        let modulus: [UInt64]
        /// -n⁻¹ mod 2^64.
        let inverse: UInt64
        /// R² mod n, to bring numbers in.
        let rSquared: [UInt64]
        /// R mod n: 1 in Montgomery form.
        let one: [UInt64]

        init(modulus value: BigUInt) {
            modulus = value.limbs
            let count = modulus.count
            // Newton's iteration for n⁻¹ mod 2^64: each step doubles the correct low bits.
            var x: UInt64 = 1
            for _ in 0..<7 { x = x &* (2 &- modulus[0] &* x) }
            inverse = 0 &- x
            var r = BigUInt()
            r.limbs = [UInt64](repeating: 0, count: count) + [1]
            one = Self.padded((r % value).limbs, count)
            var r2 = BigUInt()
            r2.limbs = [UInt64](repeating: 0, count: 2 * count) + [1]
            rSquared = Self.padded((r2 % value).limbs, count)
        }

        static func padded(_ limbs: [UInt64], _ count: Int) -> [UInt64] {
            limbs + [UInt64](repeating: 0, count: count - limbs.count)
        }

        func enter(_ value: BigUInt) -> [UInt64] {
            multiply(Self.padded(value.limbs, modulus.count), rSquared)
        }

        func leave(_ value: [UInt64]) -> BigUInt {
            var unit = [UInt64](repeating: 0, count: modulus.count)
            unit[0] = 1
            return BigUInt(limbs: multiply(value, unit))
        }

        /// a·b·R⁻¹ mod n (CIOS), for a, b < n.
        func multiply(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
            let count = modulus.count
            var t = [UInt64](repeating: 0, count: count + 2)
            for i in 0..<count {
                var carry: UInt64 = 0
                for j in 0..<count {
                    let (high, low) = a[j].multipliedFullWidth(by: b[i])
                    let (sum1, overflow1) = t[j].addingReportingOverflow(low)
                    let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
                    t[j] = sum2
                    carry = high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
                }
                let (top, topOverflow) = t[count].addingReportingOverflow(carry)
                t[count] = top
                t[count + 1] = topOverflow ? 1 : 0

                let m = t[0] &* inverse
                let (firstHigh, firstLow) = m.multipliedFullWidth(by: modulus[0])
                let (_, firstOverflow) = t[0].addingReportingOverflow(firstLow)
                carry = firstHigh &+ (firstOverflow ? 1 : 0)
                for j in 1..<count {
                    let (high, low) = m.multipliedFullWidth(by: modulus[j])
                    let (sum1, overflow1) = t[j].addingReportingOverflow(low)
                    let (sum2, overflow2) = sum1.addingReportingOverflow(carry)
                    t[j - 1] = sum2
                    carry = high &+ (overflow1 ? 1 : 0) &+ (overflow2 ? 1 : 0)
                }
                let (sum, overflow) = t[count].addingReportingOverflow(carry)
                t[count - 1] = sum
                t[count] = t[count + 1] &+ (overflow ? 1 : 0)
            }
            // t < 2n here; subtract n once when t ≥ n, choosing the result by mask.
            var reduced = [UInt64](repeating: 0, count: count)
            var borrow: UInt64 = 0
            for j in 0..<count {
                let (difference1, underflow1) = t[j].subtractingReportingOverflow(modulus[j])
                let (difference2, underflow2) = difference1.subtractingReportingOverflow(borrow)
                reduced[j] = difference2
                borrow = (underflow1 ? 1 : 0) + (underflow2 ? 1 : 0)
            }
            // t ≥ n exactly when the top limb absorbs the borrow.
            let keepsReduced = t[count] >= borrow
            let mask = UInt64(0) &- UInt64(keepsReduced ? 1 : 0)
            var result = [UInt64](repeating: 0, count: count)
            for j in 0..<count { result[j] = (reduced[j] & mask) | (t[j] & ~mask) }
            return result
        }
    }
}

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}
