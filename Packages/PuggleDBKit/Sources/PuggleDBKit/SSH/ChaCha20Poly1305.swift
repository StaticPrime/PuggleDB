/// The ChaCha20 stream cipher (RFC 8439). SSH's chacha20-poly1305@openssh.com uses its raw keystream, with the
/// original layout: a 64-bit block counter and a 64-bit nonce (the packet's sequence number), which RFC 8439's
/// 32-bit counter and 96-bit nonce express as a nonce of four zero bytes followed by the 64-bit one.
enum ChaCha20 {
    static let keySize = 32
    static let blockSize = 64

    /// XORs `data` with the keystream for `key`, starting at block `counter`. `nonce` is RFC 8439's 12 bytes; the
    /// counter must not pass 2^32 within the data.
    static func xor(_ data: inout [UInt8], key: [UInt8], nonce: [UInt8], counter: UInt32) {
        precondition(nonce.count == 12, "ChaCha20 takes a 12-byte nonce.")
        let blocks = (data.count + blockSize - 1) / blockSize
        precondition(UInt64(counter) + UInt64(blocks) <= 1 << 32, "The ChaCha20 block counter would wrap.")
        let n0 = littleEndianWord(nonce, 0), n1 = littleEndianWord(nonce, 4), n2 = littleEndianWord(nonce, 8)
        xor(&data, key: key, counterAndNonce: (counter, n0, n1, n2))
    }

    /// The keystream block at `counter` for a 12-byte nonce.
    static func block(key: [UInt8], nonce: [UInt8], counter: UInt32) -> [UInt8] {
        var zeros = [UInt8](repeating: 0, count: blockSize)
        xor(&zeros, key: key, nonce: nonce, counter: counter)
        return zeros
    }

    /// The 12-byte nonce for SSH's 64-bit one: four zero bytes, then the sequence number in big-endian order.
    static func sshNonce(sequenceNumber: UInt32) -> [UInt8] {
        let value = UInt64(sequenceNumber)
        return [0, 0, 0, 0] + (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * UInt64($0))) }
    }

    static func littleEndianWord(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    private static func xor(_ data: inout [UInt8], key: [UInt8], counterAndNonce: (UInt32, UInt32, UInt32, UInt32)) {
        precondition(key.count == keySize, "ChaCha20 takes a 32-byte key.")
        let k = (0..<8).map { littleEndianWord(key, $0 * 4) }
        var counter = counterAndNonce.0
        let count = data.count
        data.withUnsafeMutableBufferPointer { buffer in
            var offset = 0
            var stream = [UInt32](repeating: 0, count: 16)
            while offset < count {
                keystream(into: &stream, key: k, counter: counter, n0: counterAndNonce.1, n1: counterAndNonce.2, n2: counterAndNonce.3)
                let length = min(blockSize, count - offset)
                for index in 0..<length {
                    let word = stream[index >> 2]
                    buffer[offset + index] ^= UInt8(truncatingIfNeeded: word >> (UInt32(index & 3) * 8))
                }
                offset += length
                counter &+= 1
            }
        }
    }

    /// One 64-byte block of keystream as 16 words: the 20 rounds, plus the input state.
    private static func keystream(into out: inout [UInt32], key k: [UInt32], counter: UInt32, n0: UInt32, n1: UInt32, n2: UInt32) {
        var x0: UInt32 = 0x6170_7865, x1: UInt32 = 0x3320_646E, x2: UInt32 = 0x7962_2D32, x3: UInt32 = 0x6B20_6574
        var x4 = k[0], x5 = k[1], x6 = k[2], x7 = k[3], x8 = k[4], x9 = k[5], x10 = k[6], x11 = k[7]
        var x12 = counter, x13 = n0, x14 = n1, x15 = n2
        for _ in 0..<10 {
            quarterRound(&x0, &x4, &x8, &x12)
            quarterRound(&x1, &x5, &x9, &x13)
            quarterRound(&x2, &x6, &x10, &x14)
            quarterRound(&x3, &x7, &x11, &x15)
            quarterRound(&x0, &x5, &x10, &x15)
            quarterRound(&x1, &x6, &x11, &x12)
            quarterRound(&x2, &x7, &x8, &x13)
            quarterRound(&x3, &x4, &x9, &x14)
        }
        out[0] = x0 &+ 0x6170_7865
        out[1] = x1 &+ 0x3320_646E
        out[2] = x2 &+ 0x7962_2D32
        out[3] = x3 &+ 0x6B20_6574
        out[4] = x4 &+ k[0]
        out[5] = x5 &+ k[1]
        out[6] = x6 &+ k[2]
        out[7] = x7 &+ k[3]
        out[8] = x8 &+ k[4]
        out[9] = x9 &+ k[5]
        out[10] = x10 &+ k[6]
        out[11] = x11 &+ k[7]
        out[12] = x12 &+ counter
        out[13] = x13 &+ n0
        out[14] = x14 &+ n1
        out[15] = x15 &+ n2
    }

    @inline(__always)
    private static func quarterRound(_ a: inout UInt32, _ b: inout UInt32, _ c: inout UInt32, _ d: inout UInt32) {
        a &+= b; d ^= a; d = d << 16 | d >> 16
        c &+= d; b ^= c; b = b << 12 | b >> 20
        a &+= b; d ^= a; d = d << 8 | d >> 24
        c &+= d; b ^= c; b = b << 7 | b >> 25
    }
}

/// The Poly1305 one-time authenticator (RFC 8439, section 2.5), with 26-bit limbs so every product fits in 64 bits.
/// Its run time depends only on the message's length.
enum Poly1305 {
    static let keySize = 32
    static let tagSize = 16

    static func tag(for message: some Collection<UInt8>, key: [UInt8]) -> [UInt8] {
        precondition(key.count == keySize, "Poly1305 takes a 32-byte key.")
        let word = { (offset: Int) -> UInt32 in ChaCha20.littleEndianWord(key, offset) }
        let r0 = word(0) & 0x3FF_FFFF
        let r1 = (word(3) >> 2) & 0x3FF_FF03
        let r2 = (word(6) >> 4) & 0x3FF_C0FF
        let r3 = (word(9) >> 6) & 0x3F0_3FFF
        let r4 = (word(12) >> 8) & 0x00F_FFFF
        let s1 = r1 * 5, s2 = r2 * 5, s3 = r3 * 5, s4 = r4 * 5
        var h0: UInt32 = 0, h1: UInt32 = 0, h2: UInt32 = 0, h3: UInt32 = 0, h4: UInt32 = 0

        let bytes = Array(message)
        var block = [UInt8](repeating: 0, count: 16)
        var offset = 0
        while offset < bytes.count {
            let length = min(16, bytes.count - offset)
            for index in 0..<16 { block[index] = index < length ? bytes[offset + index] : 0 }
            // A full block gets 2^128 added; a short last one gets a 1 byte after its end instead.
            let highBit: UInt32 = length == 16 ? 1 << 24 : 0
            if length < 16 { block[length] = 1 }
            let t0 = ChaCha20.littleEndianWord(block, 0), t1 = ChaCha20.littleEndianWord(block, 3)
            let t2 = ChaCha20.littleEndianWord(block, 6), t3 = ChaCha20.littleEndianWord(block, 9)
            let t4 = ChaCha20.littleEndianWord(block, 12)
            h0 &+= t0 & 0x3FF_FFFF
            h1 &+= (t1 >> 2) & 0x3FF_FFFF
            h2 &+= (t2 >> 4) & 0x3FF_FFFF
            h3 &+= (t3 >> 6) & 0x3FF_FFFF
            h4 &+= (t4 >> 8) | highBit

            let d0 = UInt64(h0) * UInt64(r0) + UInt64(h1) * UInt64(s4) + UInt64(h2) * UInt64(s3) + UInt64(h3) * UInt64(s2) + UInt64(h4) * UInt64(s1)
            var d1 = UInt64(h0) * UInt64(r1) + UInt64(h1) * UInt64(r0) + UInt64(h2) * UInt64(s4) + UInt64(h3) * UInt64(s3) + UInt64(h4) * UInt64(s2)
            var d2 = UInt64(h0) * UInt64(r2) + UInt64(h1) * UInt64(r1) + UInt64(h2) * UInt64(r0) + UInt64(h3) * UInt64(s4) + UInt64(h4) * UInt64(s3)
            var d3 = UInt64(h0) * UInt64(r3) + UInt64(h1) * UInt64(r2) + UInt64(h2) * UInt64(r1) + UInt64(h3) * UInt64(r0) + UInt64(h4) * UInt64(s4)
            var d4 = UInt64(h0) * UInt64(r4) + UInt64(h1) * UInt64(r3) + UInt64(h2) * UInt64(r2) + UInt64(h3) * UInt64(r1) + UInt64(h4) * UInt64(r0)

            var carry = d0 >> 26
            h0 = UInt32(truncatingIfNeeded: d0 & 0x3FF_FFFF)
            d1 += carry; carry = d1 >> 26; h1 = UInt32(truncatingIfNeeded: d1 & 0x3FF_FFFF)
            d2 += carry; carry = d2 >> 26; h2 = UInt32(truncatingIfNeeded: d2 & 0x3FF_FFFF)
            d3 += carry; carry = d3 >> 26; h3 = UInt32(truncatingIfNeeded: d3 & 0x3FF_FFFF)
            d4 += carry; carry = d4 >> 26; h4 = UInt32(truncatingIfNeeded: d4 & 0x3FF_FFFF)
            // 2^130 ≡ 5 (mod p): what carried past the top wraps around times five.
            let wrapped = UInt64(h0) + carry * 5
            h0 = UInt32(truncatingIfNeeded: wrapped & 0x3FF_FFFF)
            h1 &+= UInt32(truncatingIfNeeded: wrapped >> 26)
            offset += length
        }

        // Fully carry h, then subtract p = 2^130 - 5 once if h ≥ p, choosing by mask.
        var c = h1 >> 26; h1 &= 0x3FF_FFFF
        h2 &+= c; c = h2 >> 26; h2 &= 0x3FF_FFFF
        h3 &+= c; c = h3 >> 26; h3 &= 0x3FF_FFFF
        h4 &+= c; c = h4 >> 26; h4 &= 0x3FF_FFFF
        h0 &+= c &* 5; c = h0 >> 26; h0 &= 0x3FF_FFFF
        h1 &+= c

        var g0 = h0 &+ 5; c = g0 >> 26; g0 &= 0x3FF_FFFF
        var g1 = h1 &+ c; c = g1 >> 26; g1 &= 0x3FF_FFFF
        var g2 = h2 &+ c; c = g2 >> 26; g2 &= 0x3FF_FFFF
        var g3 = h3 &+ c; c = g3 >> 26; g3 &= 0x3FF_FFFF
        var g4 = h4 &+ c &- (1 << 26)

        var mask = (g4 >> 31) &- 1
        g0 &= mask; g1 &= mask; g2 &= mask; g3 &= mask; g4 &= mask
        mask = ~mask
        h0 = (h0 & mask) | g0
        h1 = (h1 & mask) | g1
        h2 = (h2 & mask) | g2
        h3 = (h3 & mask) | g3
        h4 = (h4 & mask) | g4

        // h mod 2^128, plus the key's second half.
        let w0 = h0 | h1 << 26
        let w1 = h1 >> 6 | h2 << 20
        let w2 = h2 >> 12 | h3 << 14
        let w3 = h3 >> 18 | h4 << 8
        var f = UInt64(w0) + UInt64(word(16))
        let o0 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w1) + UInt64(word(20)) + (f >> 32)
        let o1 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w2) + UInt64(word(24)) + (f >> 32)
        let o2 = UInt32(truncatingIfNeeded: f)
        f = UInt64(w3) + UInt64(word(28)) + (f >> 32)
        let o3 = UInt32(truncatingIfNeeded: f)
        return [o0, o1, o2, o3].flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) } }
    }
}
