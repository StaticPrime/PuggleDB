import CryptoKit
import Foundation

/// Ed25519 signatures (RFC 8032), made from the 64 bytes SHA-512 gives of a secret: of a 32-byte seed, as RFC 8032 makes
/// keys (MariaDB’s parsec sign-in), or of a whole password, as MariaDB’s ed25519 sign-in does. CryptoKit makes keys only
/// from seeds, so it can’t sign for the second.
///
/// Field elements are sixteen signed 16-bit limbs; points are in extended coordinates. Scalar multiplication swaps
/// points by masks, never by branches on secret bits.
enum MariaDBEd25519 {
    typealias Field = SIMD16<Int64>

    /// A point (X:Y:Z:T), with x = X/Z, y = Y/Z and xy = T/Z.
    struct Point {
        var x: Field
        var y: Field
        var z: Field
        var t: Field
    }

    // MARK: Signing

    /// The public key and the signature of `message` for a 32-byte seed (RFC 8032’s private key).
    static func sign(_ message: [UInt8], seed: [UInt8]) -> (publicKey: [UInt8], signature: [UInt8]) {
        sign(message, expandedKey: Array(SHA512.hash(data: seed)))
    }

    /// The public key and the signature of `message` for a password, as MariaDB’s ed25519 plug-in makes them: the key is
    /// SHA-512 of the whole password.
    static func sign(_ message: [UInt8], password: String) -> (publicKey: [UInt8], signature: [UInt8]) {
        sign(message, expandedKey: Array(SHA512.hash(data: Array(password.utf8))))
    }

    /// The public key MariaDB’s ed25519 plug-in keeps for a password.
    static func publicKey(password: String) -> [UInt8] {
        encode(multiplyBase(scalar(of: Array(SHA512.hash(data: Array(password.utf8))))))
    }

    /// The public key for a 32-byte seed.
    static func publicKey(seed: [UInt8]) -> [UInt8] {
        encode(multiplyBase(scalar(of: Array(SHA512.hash(data: seed)))))
    }

    /// Signs with the 64 bytes a secret expands to: the first half, clamped, is the scalar; the second the nonce’s prefix.
    static func sign(_ message: [UInt8], expandedKey: [UInt8]) -> (publicKey: [UInt8], signature: [UInt8]) {
        let secret = scalar(of: expandedKey)
        let publicKey = encode(multiplyBase(secret))
        let nonce = reduce(Array(SHA512.hash(data: Array(expandedKey[32..<64]) + message)))
        let commitment = encode(multiplyBase(nonce))
        let challenge = reduce(Array(SHA512.hash(data: commitment + publicKey + message)))
        var wide = [Int64](repeating: 0, count: 64)
        for index in 0..<32 { wide[index] = Int64(nonce[index]) }
        for i in 0..<32 {
            for j in 0..<32 { wide[i + j] += Int64(challenge[i]) * Int64(secret[j]) }
        }
        return (publicKey, commitment + modL(&wide))
    }

    /// The clamped scalar in the first half of an expanded key.
    private static func scalar(of expandedKey: [UInt8]) -> [UInt8] {
        var scalar = Array(expandedKey[0..<32])
        scalar[0] &= 248
        scalar[31] &= 127
        scalar[31] |= 64
        return scalar
    }

    // MARK: The field, modulo 2^255 - 19

    private static let zero = Field()
    private static let one: Field = { var one = Field(); one[0] = 1; return one }()
    /// 2d, d being the curve’s constant -121665/121666.
    private static let d2: Field = [0xF159, 0x26B2, 0x9B94, 0xEBD6, 0xB156, 0x8283, 0x149A, 0x00E0,
                                    0xD130, 0xEEF3, 0x80F2, 0x198E, 0xFCE7, 0x56DF, 0xD9DC, 0x2406]
    /// The base point’s coordinates.
    private static let baseX: Field = [0xD51A, 0x8F25, 0x2D60, 0xC956, 0xA7B2, 0x9525, 0xC760, 0x692C,
                                       0xDC5C, 0xFDD6, 0xE231, 0xC0A4, 0x53FE, 0xCD6E, 0x36D3, 0x2169]
    private static let baseY: Field = [0x6658, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666,
                                       0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666]

    /// Moves each limb’s overflow into the next, the top limb’s into the first times 38 (2^256 = 38).
    private static func carry(_ value: inout Field) {
        for index in 0..<16 {
            value[index] += 1 << 16
            let overflow = value[index] >> 16
            if index < 15 {
                value[index + 1] += overflow - 1
            } else {
                value[0] += 38 * (overflow - 1)
            }
            value[index] -= overflow << 16
        }
    }

    /// Swaps `first` and `second` when `bit` is 1, by masks.
    private static func swap(_ first: inout Field, _ second: inout Field, _ bit: Int64) {
        let mask = Field(repeating: ~(bit - 1))
        let difference = mask & (first ^ second)
        first ^= difference
        second ^= difference
    }

    private static func multiply(_ a: Field, _ b: Field) -> Field {
        var product = SIMD32<Int64>()
        for i in 0..<16 {
            for j in 0..<16 { product[i + j] += a[i] * b[j] }
        }
        var result = Field()
        for index in 0..<16 { result[index] = product[index] + (index < 15 ? 38 * product[index + 16] : 0) }
        carry(&result)
        carry(&result)
        return result
    }

    /// The inverse, as the value to the power p - 2.
    private static func invert(_ value: Field) -> Field {
        var result = value
        for bit in stride(from: 253, through: 0, by: -1) {
            result = multiply(result, result)
            if bit != 2 && bit != 4 { result = multiply(result, value) }
        }
        return result
    }

    /// The fully reduced value, in 32 little-endian bytes.
    private static func pack(_ value: Field) -> [UInt8] {
        var reduced = value
        carry(&reduced)
        carry(&reduced)
        carry(&reduced)
        for _ in 0..<2 {
            var less = Field()
            less[0] = reduced[0] - 0xFFED
            for index in 1..<15 {
                less[index] = reduced[index] - 0xFFFF - ((less[index - 1] >> 16) & 1)
                less[index - 1] &= 0xFFFF
            }
            less[15] = reduced[15] - 0x7FFF - ((less[14] >> 16) & 1)
            let borrow = (less[15] >> 16) & 1
            less[14] &= 0xFFFF
            swap(&reduced, &less, 1 - borrow)
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in 0..<16 {
            bytes[2 * index] = UInt8(truncatingIfNeeded: reduced[index])
            bytes[2 * index + 1] = UInt8(truncatingIfNeeded: reduced[index] >> 8)
        }
        return bytes
    }

    // MARK: Points

    private static func add(_ p: Point, _ q: Point) -> Point {
        let a = multiply(p.y &- p.x, q.y &- q.x)
        let b = multiply(p.x &+ p.y, q.x &+ q.y)
        let c = multiply(multiply(p.t, q.t), d2)
        var d = multiply(p.z, q.z)
        d = d &+ d
        let e = b &- a
        let f = d &- c
        let g = d &+ c
        let h = b &+ a
        return Point(x: multiply(e, f), y: multiply(h, g), z: multiply(g, f), t: multiply(e, h))
    }

    private static func swap(_ p: inout Point, _ q: inout Point, _ bit: Int64) {
        swap(&p.x, &q.x, bit)
        swap(&p.y, &q.y, bit)
        swap(&p.z, &q.z, bit)
        swap(&p.t, &q.t, bit)
    }

    /// The base point times a 32-byte little-endian scalar, every bit taking the same steps.
    private static func multiplyBase(_ scalar: [UInt8]) -> Point {
        var result = Point(x: zero, y: one, z: one, t: zero)
        var base = Point(x: baseX, y: baseY, z: one, t: multiply(baseX, baseY))
        for index in stride(from: 255, through: 0, by: -1) {
            let bit = Int64((scalar[index / 8] >> (index & 7)) & 1)
            swap(&result, &base, bit)
            base = add(base, result)
            result = add(result, result)
            swap(&result, &base, bit)
        }
        return result
    }

    /// The point’s 32 bytes: y, with x’s lowest bit in the top bit.
    private static func encode(_ point: Point) -> [UInt8] {
        let inverse = invert(point.z)
        var bytes = pack(multiply(point.y, inverse))
        bytes[31] ^= (pack(multiply(point.x, inverse))[0] & 1) << 7
        return bytes
    }

    // MARK: Scalars, modulo the group’s order

    /// The group’s order L = 2^252 + 27742317777372353535851937790883648493, little-endian.
    private static let order: [Int64] = [0xED, 0xD3, 0xF5, 0x5C, 0x1A, 0x63, 0x12, 0x58, 0xD6, 0x9C, 0xF7, 0xA2, 0xDE, 0xF9, 0xDE, 0x14,
                                         0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10]

    /// 64 bytes, little-endian, modulo L.
    private static func reduce(_ bytes: [UInt8]) -> [UInt8] {
        var wide = bytes.map { Int64($0) }
        return modL(&wide)
    }

    /// A number in 64 byte-sized (but possibly larger) limbs, modulo L, in 32 bytes.
    private static func modL(_ x: inout [Int64]) -> [UInt8] {
        for i in stride(from: 63, through: 32, by: -1) {
            var carry: Int64 = 0
            var j = i - 32
            while j < i - 12 {
                x[j] += carry - 16 * x[i] * order[j - (i - 32)]
                carry = (x[j] + 128) >> 8
                x[j] -= carry << 8
                j += 1
            }
            x[j] += carry
            x[i] = 0
        }
        var carry: Int64 = 0
        for j in 0..<32 {
            x[j] += carry - (x[31] >> 4) * order[j]
            carry = x[j] >> 8
            x[j] &= 255
        }
        for j in 0..<32 { x[j] -= carry * order[j] }
        var result = [UInt8](repeating: 0, count: 32)
        for i in 0..<32 {
            x[i + 1] += x[i] >> 8
            result[i] = UInt8(truncatingIfNeeded: x[i] & 255)
        }
        return result
    }
}
