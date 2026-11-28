import CommonCrypto
import CryptoKit
import Foundation

/// The ciphers PuggleDB's SSH client speaks, most preferred first: AES-GCM (hardware-accelerated through CryptoKit),
/// ChaCha20-Poly1305, then AES in counter mode with an HMAC.
enum SSHCipher: String, Hashable, Sendable, CaseIterable {
    case aes256GCM = "aes256-gcm@openssh.com"
    case aes128GCM = "aes128-gcm@openssh.com"
    case chaCha20Poly1305 = "chacha20-poly1305@openssh.com"
    case aes256CTR = "aes256-ctr"
    case aes128CTR = "aes128-ctr"

    var keySize: Int {
        switch self {
        case .aes256GCM, .aes256CTR: 32
        case .aes128GCM, .aes128CTR: 16
        case .chaCha20Poly1305: 64
        }
    }

    var ivSize: Int {
        switch self {
        case .aes256GCM, .aes128GCM: 12
        case .chaCha20Poly1305: 0
        case .aes256CTR, .aes128CTR: 16
        }
    }

    /// What packets are padded to a multiple of.
    var blockSize: Int { self == .chaCha20Poly1305 ? 8 : 16 }

    /// Ciphers that authenticate the packet themselves, so no MAC is negotiated for them.
    var isAuthenticated: Bool { self != .aes256CTR && self != .aes128CTR }

    /// Open to the Terrapin prefix-truncation attack when the server doesn't do strict key exchange.
    var needsStrictKeyExchange: Bool { self == .chaCha20Poly1305 }
}

/// The MACs PuggleDB's SSH client speaks, for the counter-mode ciphers. Encrypt-then-MAC comes first.
enum SSHMAC: String, Hashable, Sendable, CaseIterable {
    case hmacSHA256ETM = "hmac-sha2-256-etm@openssh.com"
    case hmacSHA512ETM = "hmac-sha2-512-etm@openssh.com"
    case hmacSHA256 = "hmac-sha2-256"
    case hmacSHA512 = "hmac-sha2-512"

    var keySize: Int { isSHA512 ? 64 : 32 }
    var tagSize: Int { isSHA512 ? 64 : 32 }
    var isSHA512: Bool { self == .hmacSHA512 || self == .hmacSHA512ETM }

    /// The MAC covers the encrypted packet, and the length travels unencrypted.
    var isEncryptThenMAC: Bool { self == .hmacSHA256ETM || self == .hmacSHA512ETM }

    /// Encrypt-then-MAC is open to the Terrapin attack when the server doesn't do strict key exchange.
    var needsStrictKeyExchange: Bool { isEncryptThenMAC }

    /// HMAC over the packet's sequence number and `bytes`.
    func authenticationCode(key: SymmetricKey, sequenceNumber: UInt32, _ bytes: UnsafeRawBufferPointer) -> [UInt8] {
        let number: [UInt8] = [UInt8(truncatingIfNeeded: sequenceNumber >> 24), UInt8(truncatingIfNeeded: sequenceNumber >> 16),
                               UInt8(truncatingIfNeeded: sequenceNumber >> 8), UInt8(truncatingIfNeeded: sequenceNumber)]
        if isSHA512 {
            var hmac = HMAC<SHA512>(key: key)
            hmac.update(data: number)
            hmac.update(data: bytes)
            return Array(hmac.finalize())
        }
        var hmac = HMAC<SHA256>(key: key)
        hmac.update(data: number)
        hmac.update(data: bytes)
        return Array(hmac.finalize())
    }
}

/// AES in counter mode (RFC 4344): the keystream of a 128-bit big-endian counter, continued from one call to the
/// next, so a direction's packets share one stream. Encrypting and decrypting are the same operation.
///
/// The counter is kept here and its blocks encrypted with AES-ECB, because CommonCrypto's own counter mode carries
/// only within the low 64 bits, where SSH's counter carries through all 128.
///
/// Not `Sendable`: it wraps a CommonCrypto context, which one owner (a direction of one SSH connection) uses.
final class AESCounterMode {
    /// Keystream made at once: up to 32 KiB, a full packet's worth.
    private static let maximumBlocks = 2048

    private let cryptor: CCCryptorRef
    private var counter: [UInt8]
    private var keystream: [UInt8] = []
    private var used = 0

    init(key: [UInt8], counter: [UInt8]) throws(SSHWireError) {
        guard [16, 24, 32].contains(key.count), counter.count == kCCBlockSizeAES128 else {
            throw SSHWireError("an AES key or counter has the wrong length")
        }
        var created: CCCryptorRef?
        let status = CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key, key.count, nil, &created)
        guard status == kCCSuccess, let created else { throw SSHWireError("AES couldn’t start (\(status))") }
        cryptor = created
        self.counter = counter
    }

    deinit {
        CCCryptorRelease(cryptor)
    }

    /// XORs the next `buffer.count` bytes of keystream into `buffer`.
    func apply(_ buffer: UnsafeMutableRawBufferPointer) {
        var offset = 0
        while offset < buffer.count {
            if used == keystream.count { refill(bytesNeeded: buffer.count - offset) }
            let count = min(keystream.count - used, buffer.count - offset)
            keystream.withUnsafeBytes { stream in
                for index in 0..<count { buffer[offset + index] ^= stream[used + index] }
            }
            offset += count
            used += count
        }
    }

    func apply(_ bytes: inout [UInt8], range: Range<Int>) {
        bytes.withUnsafeMutableBytes { buffer in
            apply(UnsafeMutableRawBufferPointer(rebasing: buffer[range]))
        }
    }

    /// Encrypts the next counter blocks, enough for `bytesNeeded` (within the batch limit).
    private func refill(bytesNeeded: Int) {
        let blocks = min(max((bytesNeeded + 15) / 16, 1), Self.maximumBlocks)
        var input = [UInt8](repeating: 0, count: blocks * 16)
        for block in 0..<blocks {
            input.replaceSubrange(block * 16..<block * 16 + 16, with: counter)
            Self.increment(&counter)
        }
        keystream = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = CCCryptorUpdate(cryptor, input, input.count, &keystream, keystream.count, &moved)
        // AES-ECB over whole blocks on a valid context can't fail; a failure would mean memory corruption.
        precondition(status == kCCSuccess && moved == input.count, "AES failed (\(status)).")
        used = 0
    }

    /// Adds one to a big-endian counter, carrying through every byte and wrapping to zero.
    static func increment(_ counter: inout [UInt8]) {
        for index in counter.indices.reversed() {
            counter[index] &+= 1
            if counter[index] != 0 { return }
        }
    }
}

/// How one direction of an SSH connection protects its packets: nothing until the first NEWKEYS, then the
/// negotiated cipher, with its MAC when the cipher doesn't authenticate.
///
/// Not `Sendable`: counter mode keeps a CommonCrypto context, and GCM a counter, that one direction owns.
enum SSHPacketProtection {
    case none
    /// AES-CTR with an HMAC, encrypt-and-MAC or encrypt-then-MAC.
    case counterMode(AESCounterMode, mac: SSHMAC, macKey: SymmetricKey)
    /// AES-GCM as RFC 5647 adapts it: the length is authenticated but not encrypted, and the nonce's last 8 bytes
    /// count packets.
    case gcm(key: SymmetricKey, nonce: [UInt8])
    /// chacha20-poly1305@openssh.com: the length encrypted with the second key, the packet with the first, and a
    /// Poly1305 tag keyed from the first key's stream.
    case chaChaPoly(mainKey: [UInt8], headerKey: [UInt8])

    /// Protection for keys derived from a key exchange.
    init(cipher: SSHCipher, mac: SSHMAC?, key: [UInt8], iv: [UInt8], macKey: [UInt8]) throws(SSHWireError) {
        guard key.count == cipher.keySize, iv.count == cipher.ivSize else { throw SSHWireError("derived keys have the wrong length") }
        switch cipher {
        case .aes256GCM, .aes128GCM:
            self = .gcm(key: SymmetricKey(data: key), nonce: iv)
        case .chaCha20Poly1305:
            self = .chaChaPoly(mainKey: Array(key[0..<32]), headerKey: Array(key[32..<64]))
        case .aes256CTR, .aes128CTR:
            guard let mac, macKey.count == mac.keySize else { throw SSHWireError("a counter-mode cipher needs a MAC") }
            self = .counterMode(try AESCounterMode(key: key, counter: iv), mac: mac, macKey: SymmetricKey(data: macKey))
        }
    }

    var blockSize: Int {
        switch self {
        case .none, .chaChaPoly: 8
        case .counterMode, .gcm: 16
        }
    }

    /// The bytes after the packet: the MAC or the tag.
    var trailerSize: Int {
        switch self {
        case .none: 0
        case .counterMode(_, let mac, _): mac.tagSize
        case .gcm, .chaChaPoly: 16
        }
    }

    /// Whether the 4-byte length is left out of the padding calculation: it travels unencrypted (encrypt-then-MAC,
    /// GCM) or is encrypted on its own (ChaCha20-Poly1305).
    var excludesLengthFromBlocks: Bool {
        switch self {
        case .none: false
        case .counterMode(_, let mac, _): mac.isEncryptThenMAC
        case .gcm, .chaChaPoly: true
        }
    }
}

extension SSHPacketProtection {
    /// GCM's nonce after one packet: the 64-bit invocation counter in its last 8 bytes goes up by one.
    static func nextGCMNonce(_ nonce: [UInt8]) -> [UInt8] {
        var next = nonce
        var index = 11
        while index >= 4 {
            next[index] &+= 1
            if next[index] != 0 { break }
            index -= 1
        }
        return next
    }

    /// The ChaCha20-Poly1305 tag key for a packet: the first 32 bytes of the main key's block 0.
    static func polyKey(mainKey: [UInt8], sequenceNumber: UInt32) -> [UInt8] {
        Array(ChaCha20.block(key: mainKey, nonce: ChaCha20.sshNonce(sequenceNumber: sequenceNumber), counter: 0)[0..<32])
    }
}
