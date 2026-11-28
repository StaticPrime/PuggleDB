import CryptoKit
import Foundation

/// Why a received packet can't be used. Every one of them ends the connection.
enum SSHPacketError: Error, Hashable, Sendable {
    /// The packet's length is out of range or doesn't fit the cipher's block size.
    case invalidLength(Int)
    /// The padding length is under 4 bytes or longer than the packet.
    case invalidPadding
    /// The MAC or the AEAD tag didn't match: the packet was changed on the way, or the keys disagree.
    case integrityFailure
    /// A packet with no message in it.
    case emptyPacket
}

/// The binary packet protocol's sending half (RFC 4253, section 6): wraps a payload in its length and padding,
/// encrypts it with the direction's protection, and counts sequence numbers and traffic for rekeying.
///
///     uint32    packet_length   (everything after it, not the MAC)
///     byte      padding_length  (4 or more)
///     byte[n1]  payload
///     byte[n2]  random padding  (to a multiple of the block size)
///     byte[m]   mac or tag
struct SSHPacketSealer {
    private(set) var sequenceNumber: UInt32 = 0
    private var protection = SSHPacketProtection.none
    /// Bytes and packets sent with the current keys, for rekeying.
    private(set) var bytesWithKeys: UInt64 = 0
    private(set) var packetsWithKeys: UInt64 = 0

    /// Switches to new keys after sending NEWKEYS. Strict key exchange also restarts the sequence numbers.
    mutating func switchProtection(to protection: SSHPacketProtection, resettingSequenceNumber: Bool) {
        self.protection = protection
        if resettingSequenceNumber { sequenceNumber = 0 }
        bytesWithKeys = 0
        packetsWithKeys = 0
    }

    mutating func seal(_ payload: [UInt8]) -> [UInt8] {
        let blockSize = protection.blockSize
        let covered = (protection.excludesLengthFromBlocks ? 0 : 4) + 1 + payload.count
        var padding = blockSize - covered % blockSize
        if padding < 4 { padding += blockSize }
        let packetLength = 1 + payload.count + padding
        var packet = [UInt8]()
        packet.reserveCapacity(4 + packetLength + protection.trailerSize)
        packet.append(UInt8(truncatingIfNeeded: packetLength >> 24))
        packet.append(UInt8(truncatingIfNeeded: packetLength >> 16))
        packet.append(UInt8(truncatingIfNeeded: packetLength >> 8))
        packet.append(UInt8(truncatingIfNeeded: packetLength))
        packet.append(UInt8(padding))
        packet.append(contentsOf: payload)
        packet.append(contentsOf: secureRandomBytes(padding))

        switch protection {
        case .none:
            break
        case .counterMode(let cipher, let mac, let macKey):
            if mac.isEncryptThenMAC {
                cipher.apply(&packet, range: 4..<packet.count)
                let code = packet.withUnsafeBytes { mac.authenticationCode(key: macKey, sequenceNumber: sequenceNumber, $0) }
                packet.append(contentsOf: code)
            } else {
                let code = packet.withUnsafeBytes { mac.authenticationCode(key: macKey, sequenceNumber: sequenceNumber, $0) }
                cipher.apply(&packet, range: 0..<packet.count)
                packet.append(contentsOf: code)
            }
        case .gcm(let key, let nonce):
            let header = Array(packet[0..<4])
            // Sealing with a 12-byte nonce and a valid key can't fail.
            let box = try! AES.GCM.seal(packet[4...], using: key, nonce: try! AES.GCM.Nonce(data: nonce), authenticating: header)
            packet = header + Array(box.ciphertext) + Array(box.tag)
            protection = .gcm(key: key, nonce: SSHPacketProtection.nextGCMNonce(nonce))
        case .chaChaPoly(let mainKey, let headerKey):
            let nonce = ChaCha20.sshNonce(sequenceNumber: sequenceNumber)
            var length = Array(packet[0..<4])
            ChaCha20.xor(&length, key: headerKey, nonce: nonce, counter: 0)
            var body = Array(packet[4...])
            ChaCha20.xor(&body, key: mainKey, nonce: nonce, counter: 1)
            let encrypted = length + body
            let tag = Poly1305.tag(for: encrypted, key: SSHPacketProtection.polyKey(mainKey: mainKey, sequenceNumber: sequenceNumber))
            packet = encrypted + tag
        }
        sequenceNumber &+= 1
        bytesWithKeys &+= UInt64(packet.count)
        packetsWithKeys &+= 1
        return packet
    }
}

/// The binary packet protocol's receiving half: collects bytes as they arrive and yields each payload once its whole
/// packet is there and has passed the integrity check. Lengths are checked before anything is allocated for them.
struct SSHPacketOpener {
    /// The longest packet accepted: room for the 32 KiB payloads SSH requires and the larger ones servers send.
    static let maximumPacketLength = 256 * 1024

    private(set) var sequenceNumber: UInt32 = 0
    private var protection = SSHPacketProtection.none
    private var buffer: [UInt8] = []
    private var start = 0
    /// For encrypt-and-MAC counter mode: the packet's length, once its first block is decrypted in place.
    private var pendingLength: Int?
    private(set) var bytesWithKeys: UInt64 = 0
    private(set) var packetsWithKeys: UInt64 = 0

    /// Bytes received but not yet part of a packet that was read.
    var bufferedCount: Int { buffer.count - start }

    mutating func switchProtection(to protection: SSHPacketProtection, resettingSequenceNumber: Bool) {
        precondition(pendingLength == nil, "Keys can't change in the middle of a packet.")
        self.protection = protection
        if resettingSequenceNumber { sequenceNumber = 0 }
        bytesWithKeys = 0
        packetsWithKeys = 0
    }

    mutating func append(_ bytes: some Collection<UInt8>) {
        if start > 0, start >= buffer.count / 2 {
            buffer.removeSubrange(0..<start)
            start = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// The next payload, or nil until more bytes arrive.
    mutating func next() throws(SSHPacketError) -> [UInt8]? {
        let available = buffer.count - start
        guard available >= 4 else { return nil }
        let blockSize = protection.blockSize
        let trailer = protection.trailerSize
        let packetLength: Int
        switch protection {
        case .none:
            packetLength = try checkedLength(clearLengthAt: start, alignedWith: blockSize, includingLength: true)
        case .counterMode(let cipher, let mac, _) where !mac.isEncryptThenMAC:
            if let pendingLength {
                packetLength = pendingLength
            } else {
                guard available >= blockSize else { return nil }
                cipher.apply(&buffer, range: start..<start + blockSize)
                let length = try checkedLength(clearLengthAt: start, alignedWith: blockSize, includingLength: true)
                guard 4 + length >= blockSize else { throw .invalidLength(length) }
                pendingLength = length
                packetLength = length
            }
        case .counterMode, .gcm:
            packetLength = try checkedLength(clearLengthAt: start, alignedWith: blockSize, includingLength: false)
        case .chaChaPoly(_, let headerKey):
            var length = Array(buffer[start..<start + 4])
            ChaCha20.xor(&length, key: headerKey, nonce: ChaCha20.sshNonce(sequenceNumber: sequenceNumber), counter: 0)
            packetLength = try Self.checkedLength(Self.bigEndianLength(length, 0), alignedWith: blockSize, includingLength: false)
        }
        let total = 4 + packetLength + trailer
        guard available >= total else { return nil }

        let packetEnd = start + 4 + packetLength
        switch protection {
        case .none:
            break
        case .counterMode(let cipher, let mac, let macKey):
            if mac.isEncryptThenMAC {
                // The MAC covers the encrypted packet, so it's checked before anything is decrypted.
                guard macMatches(mac, macKey, packetEnd: packetEnd, trailer: trailer) else { throw .integrityFailure }
                cipher.apply(&buffer, range: start + 4..<packetEnd)
            } else {
                cipher.apply(&buffer, range: start + blockSize..<packetEnd)
                pendingLength = nil
                guard macMatches(mac, macKey, packetEnd: packetEnd, trailer: trailer) else { throw .integrityFailure }
            }
        case .gcm(let key, let nonce):
            let opened: Data
            do {
                let box = try AES.GCM.SealedBox(
                    nonce: AES.GCM.Nonce(data: nonce), ciphertext: buffer[start + 4..<packetEnd], tag: buffer[packetEnd..<packetEnd + trailer]
                )
                opened = try AES.GCM.open(box, using: key, authenticating: buffer[start..<start + 4])
            } catch {
                throw .integrityFailure
            }
            buffer.replaceSubrange(start + 4..<packetEnd, with: opened)
            protection = .gcm(key: key, nonce: SSHPacketProtection.nextGCMNonce(nonce))
        case .chaChaPoly(let mainKey, _):
            let polyKey = SSHPacketProtection.polyKey(mainKey: mainKey, sequenceNumber: sequenceNumber)
            let expected = Poly1305.tag(for: buffer[start..<packetEnd], key: polyKey)
            guard constantTimeEquals(expected, buffer[packetEnd..<packetEnd + trailer]) else { throw .integrityFailure }
            var body = Array(buffer[start + 4..<packetEnd])
            ChaCha20.xor(&body, key: mainKey, nonce: ChaCha20.sshNonce(sequenceNumber: sequenceNumber), counter: 1)
            buffer.replaceSubrange(start + 4..<packetEnd, with: body)
        }

        let padding = Int(buffer[start + 4])
        guard padding >= 4, padding < packetLength else { throw .invalidPadding }
        let payloadLength = packetLength - 1 - padding
        guard payloadLength > 0 else { throw .emptyPacket }
        let payload = Array(buffer[start + 5..<start + 5 + payloadLength])
        start += total
        sequenceNumber &+= 1
        bytesWithKeys &+= UInt64(total)
        packetsWithKeys &+= 1
        return payload
    }

    /// Whether the MAC after the packet matches the one computed over the packet as the buffer now holds it.
    private func macMatches(_ mac: SSHMAC, _ key: SymmetricKey, packetEnd: Int, trailer: Int) -> Bool {
        buffer.withUnsafeBytes { raw in
            let expected = mac.authenticationCode(key: key, sequenceNumber: sequenceNumber, UnsafeRawBufferPointer(rebasing: raw[start..<packetEnd]))
            return constantTimeEquals(expected, UnsafeRawBufferPointer(rebasing: raw[packetEnd..<packetEnd + trailer]))
        }
    }

    /// The unencrypted length at `offset`, checked against the limits and the block size. With `includingLength`, the
    /// 4 length bytes count toward the block alignment (as they do when the whole packet is encrypted).
    private func checkedLength(clearLengthAt offset: Int, alignedWith blockSize: Int, includingLength: Bool) throws(SSHPacketError) -> Int {
        try Self.checkedLength(Self.bigEndianLength(buffer, offset), alignedWith: blockSize, includingLength: includingLength)
    }

    private static func checkedLength(_ length: Int, alignedWith blockSize: Int, includingLength: Bool) throws(SSHPacketError) -> Int {
        guard length >= 5, length <= maximumPacketLength else { throw .invalidLength(length) }
        guard (length + (includingLength ? 4 : 0)) % blockSize == 0 else { throw .invalidLength(length) }
        return length
    }

    private static func bigEndianLength(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
    }
}
