import Darwin
import Foundation

/// An `inet` or `cidr` value: the address's bytes and its network bits, read from its text ("10.1.2.3",
/// "192.168.0.0/24", "2001:db8::/32").
struct PGNetworkAddress: Comparable {
    /// 4 or 16 bytes.
    var bytes: [UInt8]
    var bits: Int

    var isIPv6: Bool { bytes.count == 16 }

    /// Reads an address as the server does: `inet` wants a whole address (four numbers for IPv4), `cidr` also takes
    /// fewer ("10/8", "10.1/16"). Spaces aren't allowed around it.
    init?(_ text: String, cidr: Bool = false) {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let address = String(parts[0])
        let explicitBits: Int?
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].allSatisfy(\.isASCIIDigit), parts[1].count <= 3, let bits = Int(parts[1]) else { return nil }
            explicitBits = bits
        } else {
            explicitBits = nil
        }
        if address.contains(":") {
            // Only hex digits, colons and an IPv4 tail: no zone (the system's reader takes "%en0", the server doesn't).
            guard address.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { return nil }
            var raw = in6_addr()
            guard address.withCString({ inet_pton(AF_INET6, $0, &raw) }) == 1 else { return nil }
            bytes = withUnsafeBytes(of: &raw) { Array($0) }
            bits = explicitBits ?? 128
            guard bits <= 128 else { return nil }
        } else {
            let octets = address.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count <= 4, cidr || octets.count == 4 else { return nil }
            var values: [UInt8] = []
            for octet in octets {
                guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy(\.isASCIIDigit), let value = Int(octet), value <= 255 else { return nil }
                values.append(UInt8(value))
            }
            bytes = values + Array(repeating: 0, count: 4 - values.count)
            bits = explicitBits ?? (cidr ? PGNetworkAddress.classfulBits(first: values[0], octets: values.count) : 32)
            guard bits <= 32 else { return nil }
        }
    }

    /// The bits a `cidr` without "/n" gets: its old address class's, but at least enough for the numbers written.
    private static func classfulBits(first: UInt8, octets: Int) -> Int {
        let classBits = first >= 240 ? 32 : first >= 224 ? 4 : first >= 192 ? 24 : first >= 128 ? 16 : 8
        return max(classBits, octets * 8)
    }

    /// Whether any bit after the network bits is set (a `cidr` refuses that).
    var hasHostBits: Bool {
        for (index, byte) in bytes.enumerated() {
            let networkBits = min(max(bits - index * 8, 0), 8)
            let hostMask: UInt8 = networkBits == 8 ? 0 : UInt8(0xFF) >> UInt8(networkBits)
            if byte & hostMask != 0 { return true }
        }
        return false
    }

    /// The server's order: IPv4 before IPv6, then the network part, then the shorter mask, then the whole address.
    static func < (lhs: PGNetworkAddress, rhs: PGNetworkAddress) -> Bool {
        if lhs.isIPv6 != rhs.isIPv6 { return !lhs.isIPv6 }
        let network = compareBits(lhs.bytes, rhs.bytes, count: min(lhs.bits, rhs.bits))
        if network != .orderedSame { return network == .orderedAscending }
        if lhs.bits != rhs.bits { return lhs.bits < rhs.bits }
        return compareBits(lhs.bytes, rhs.bytes, count: lhs.bytes.count * 8) == .orderedAscending
    }

    private static func compareBits(_ lhs: [UInt8], _ rhs: [UInt8], count: Int) -> ComparisonResult {
        var remaining = count
        for (left, right) in zip(lhs, rhs) where remaining > 0 {
            let mask: UInt8 = remaining >= 8 ? 0xFF : ~(UInt8(0xFF) >> UInt8(remaining))
            if left & mask != right & mask { return left & mask < right & mask ? .orderedAscending : .orderedDescending }
            remaining -= 8
        }
        return .orderedSame
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// bytea's two text forms: hex ("\x0102ff", what servers send) and the older escape format ("ab\\001\\377").
enum PGByteaText {
    /// The bytes, or nil when the text isn't bytea in either form. Hex digits may have spaces between pairs, as the
    /// server accepts.
    static func bytes(_ text: String) -> Data? {
        let utf8 = Array(text.utf8)
        if utf8.count >= 2, utf8[0] == UInt8(ascii: "\\"), utf8[1] == UInt8(ascii: "x") {
            return hexBytes(utf8[2...])
        }
        return escapedBytes(utf8)
    }

    private static func hexBytes(_ digits: ArraySlice<UInt8>) -> Data? {
        var data = Data(capacity: digits.count / 2)
        var high: Int?
        for byte in digits {
            if high == nil, PGDecimalText.isSpace(byte) { continue }
            guard let value = PGDecimalText.hexValue(byte) else { return nil }
            if let first = high {
                data.append(UInt8(first * 16 + value))
                high = nil
            } else {
                high = value
            }
        }
        return high == nil ? data : nil
    }

    private static func escapedBytes(_ utf8: [UInt8]) -> Data? {
        var data = Data(capacity: utf8.count)
        var index = 0
        while index < utf8.count {
            let byte = utf8[index]
            guard byte == UInt8(ascii: "\\") else {
                data.append(byte)
                index += 1
                continue
            }
            if index + 1 < utf8.count, utf8[index + 1] == UInt8(ascii: "\\") {
                data.append(byte)
                index += 2
                continue
            }
            guard index + 3 < utf8.count,
                  (UInt8(ascii: "0")...UInt8(ascii: "3")).contains(utf8[index + 1]),
                  (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(utf8[index + 2]),
                  (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(utf8[index + 3]) else { return nil }
            let value = (Int(utf8[index + 1]) - 48) * 64 + (Int(utf8[index + 2]) - 48) * 8 + (Int(utf8[index + 3]) - 48)
            data.append(UInt8(value))
            index += 4
        }
        return data
    }

    /// The hex form of `data`, "\x…", cut after `limit` characters with "…".
    static func hex(_ data: Data, limit: Int) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var result: [UInt8] = [UInt8(ascii: "\\"), UInt8(ascii: "x")]
        for byte in data {
            if limit > 0, result.count >= limit { break }
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 0x0F)])
        }
        let text = String(decoding: result, as: UTF8.self)
        return limit > 0 && 2 + data.count * 2 > limit ? String(text.prefix(limit)) + "…" : text
    }
}
