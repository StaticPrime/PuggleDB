import AppKit
import PuggleDBKit
import SwiftUI

// MARK: Types

/// How the Browser shows a key's type: its short label and its color, the same in the key list, the tree, the type
/// filter and a key's header. Module types the Kit has no name for (an array's `array`) are kept here too.
enum RedisTypeStyle {
    /// `TYPE`'s answer for Redis 8.8's arrays (the module types' editor's constant).
    static var arrayType: RedisKeyType { RedisModuleTypeEditor.arrayType }

    /// The types the type filter offers, in its order, for a server's capabilities (module types only when the server
    /// has them; arrays when it has them, which `hasArrays` says).
    static func filterTypes(for capabilities: RedisCapabilities, hasArrays: Bool) -> [RedisKeyType] {
        var types: [RedisKeyType] = [.hash, .list, .set, .sortedSet, .string, .stream]
        if capabilities.json { types.append(.json) }
        if capabilities.timeSeries { types.append(.timeSeries) }
        if capabilities.vectorSets { types.append(.vectorSet) }
        if hasArrays { types.append(arrayType) }
        if capabilities.probabilistic { types += [.bloomFilter, .cuckooFilter, .countMinSketch, .topK, .tDigest] }
        if capabilities.graph { types.append(.graph) }
        return types
    }

    /// A type as `TYPE` names it (`hash`, `zset`, `ReJSON-RL`) or as people do (`json`, `sorted set`, `TimeSeries`), in
    /// any case and with or without spaces and hyphens; a name PuggleDB doesn't know is taken as `TYPE` would write it.
    /// Nil for an empty name. Tutorials' links and the launch options name types this way.
    static func type(named name: String) -> RedisKeyType? {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return nil }
        func folded(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let known = RedisKeyType.filterable + [arrayType]
        return known.first { folded($0.rawValue) == folded(wanted) || folded($0.displayName) == folded(wanted) } ?? RedisKeyType(rawValue: wanted)
    }

    /// The badge's label: "Hash", "Sorted Set", "JSON"; a type PuggleDB doesn't know shows as `TYPE` wrote it.
    static func label(_ type: RedisKeyType?) -> String {
        guard let type else { return "…" }
        switch type {
        case .countMinSketch: return "Count-Min"
        case .bloomFilter: return "Bloom"
        case .cuckooFilter: return "Cuckoo"
        case arrayType: return "Array"
        default: return type.displayName
        }
    }

    /// The type's name in a sentence: "hash", "sorted set", "JSON document".
    static func noun(_ type: RedisKeyType) -> String {
        switch type {
        case .string: "string"
        case .hash: "hash"
        case .list: "list"
        case .set: "set"
        case .sortedSet: "sorted set"
        case .stream: "stream"
        case .json: "JSON document"
        case .timeSeries: "time series"
        case .vectorSet: "vector set"
        case .graph: "graph"
        case .bloomFilter: "Bloom filter"
        case .cuckooFilter: "cuckoo filter"
        case .countMinSketch: "count-min sketch"
        case .topK: "top-k list"
        case .tDigest: "t-digest"
        case arrayType: "array"
        default: type.displayName
        }
    }

    /// The type's color, light and dark: its words read at 4.5:1 or more on its badge's tint.
    static func colorNS(_ type: RedisKeyType?) -> NSColor {
        let (light, dark): (UInt32, UInt32) = switch type {
        case .string?: (0x187232, 0x81C995)
        case .hash?: (0x175FC3, 0x8AB4F8)
        case .list?: (0x955200, 0xFDD663)
        case .set?: (0x8430CE, 0xD7AEFB)
        case .sortedSet?: (0xBB1758, 0xFF8BCB)
        case .stream?: (0x006D77, 0x78D9EC)
        case .json?: (0xA94109, 0xFCAD70)
        case .timeSeries?: (0x3949AB, 0x9FA8DA)
        case .vectorSet?: (0x6D4C41, 0xD7B8AA)
        case arrayType?: (0x446E25, 0xC5E1A5)
        case .bloomFilter?, .cuckooFilter?, .countMinSketch?, .topK?, .tDigest?: (0x4F6773, 0xB0BEC5)
        case .graph?: (0x00695C, 0x80CBC4)
        default: (0x5F646A, 0xA2A8AD)
        }
        return Theme.dynamicNS(light: light, dark: dark)
    }

    static func color(_ type: RedisKeyType?) -> Color { Color(nsColor: colorNS(type)) }

    /// A colored dot for a menu item (menus draw template images in their text color, so this one isn't one).
    static func dot(_ type: RedisKeyType?, size: CGFloat = 9) -> NSImage {
        let color = colorNS(type)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// A key's type as a small colored capsule: "Hash", "String"…
struct RedisKeyTypeCapsule: View {
    let type: RedisKeyType?
    var minWidth: CGFloat = 0

    var body: some View {
        Text(RedisTypeStyle.label(type))
            .font(.db(10.5, .semibold))
            .foregroundStyle(RedisTypeStyle.color(type))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .frame(minWidth: minWidth)
            .background(Capsule().fill(RedisTypeStyle.color(type).opacity(0.14)))
            .accessibilityLabel(type.map { "Type: " + $0.displayName } ?? "Type not read yet")
    }
}

// MARK: Numbers and times

/// How the Browser writes what it knows about a key: times to live, lengths and memory.
enum RedisBrowserText {
    /// A time to live in the list's column: "No limit", "2 h", "45 s"; "Gone" for a key that expired; "" while unknown.
    static func ttl(_ ttl: RedisTTL?) -> String {
        switch ttl {
        case .persistent?: "No limit"
        case .missing?: "Gone"
        case .expires?: duration(seconds: ttl?.seconds ?? 0, short: true)
        case nil: ""
        }
    }

    /// A time to live as a sentence's part: "1,800 seconds (30 min)", "no limit".
    static func ttlDetail(_ ttl: RedisTTL?) -> String {
        switch ttl {
        case .persistent?: return "No limit"
        case .missing?: return "Expired"
        case .expires?:
            let seconds = ttl?.seconds ?? 0
            return "\(seconds.formatted()) s" + (seconds >= 60 ? " (\(duration(seconds: seconds, short: false)))" : "")
        case nil: return "–"
        }
    }

    /// A duration with its largest unit ("3 h") or two of them ("3 h 20 min").
    static func duration(seconds: Int64, short: Bool) -> String {
        let units: [(Int64, String)] = [(86_400, "d"), (3_600, "h"), (60, "min"), (1, "s")]
        var remaining = max(seconds, 0)
        var parts: [String] = []
        for (size, name) in units where remaining >= size || (size == 1 && parts.isEmpty) {
            let count = remaining / size
            remaining -= count * size
            parts.append("\(count.formatted()) \(name)")
            if short || parts.count == 2 { break }
        }
        return parts.joined(separator: " ")
    }

    /// A length as the list shows it: "1,204"; "" while unknown.
    static func length(_ length: Int?) -> String {
        length.map { $0.formatted() } ?? ""
    }

    /// A length with what it counts, for a key's header: "9 fields", "1 member", "2,048 bytes".
    static func lengthDetail(_ length: Int?, type: RedisKeyType?) -> String {
        guard let length else { return "–" }
        let (one, many): (String, String) = switch type {
        case .string?: ("byte", "bytes")
        case .hash?: ("field", "fields")
        case .list?, .vectorSet?: ("element", "elements")
        case .set?, .sortedSet?: ("member", "members")
        case .stream?: ("entry", "entries")
        case .json?: ("top-level value", "top-level values")
        case .timeSeries?: ("sample", "samples")
        default: ("item", "items")
        }
        return "\(length.formatted()) \(length == 1 ? one : many)"
    }

    /// Memory as the list shows it: "1.2 KB"; "–" when it wasn't measured.
    static func memory(_ usage: RedisKeyMemoryUsage?) -> String {
        guard let bytes = usage?.bytes else { return usage == nil || usage == .notRequested ? "" : "–" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    /// Why memory shows as “–”, for its tooltip.
    static func memoryHelp(_ usage: RedisKeyMemoryUsage?) -> String {
        switch usage {
        case .bytes(let bytes)?: "\(bytes.formatted()) bytes, measured with MEMORY USAGE … SAMPLES 0."
        case .tooLarge?: "Not measured: the key holds too many elements to measure without holding up the server."
        case .skippedForProduction?: "Not measured on a production connection."
        case .unavailable?: "The server didn’t say: it may be older than Redis 4.0, or an ACL may not allow MEMORY USAGE."
        case .notRequested?, nil: ""
        }
    }

    /// "1 key", "1,204 keys".
    static func keys(_ count: Int) -> String {
        count == 1 ? "1 key" : "\(count.formatted()) keys"
    }

    /// A share as the tree shows it: "12%", "<1%".
    static func share(_ fraction: Double) -> String {
        if fraction > 0, fraction < 0.005 { return "<1%" }
        return "\(Int((fraction * 100).rounded()))%"
    }
}

// MARK: Order

/// The order the key list sorts names in: as people read them (letters without regard to case, runs of digits by
/// value, so `user:2` comes before `user:10`), on the names' bytes, ties broken by the bytes themselves.
nonisolated enum RedisKeyOrder {
    static func precedes(_ a: RedisKey, _ b: RedisKey) -> Bool {
        compare(a.bytes, b.bytes) < 0
    }

    /// -1, 0 or 1 as `a` comes before, is the same as, or comes after `b`.
    static func compare(_ a: Data, _ b: Data) -> Int {
        a.withUnsafeBytes { x in b.withUnsafeBytes { y in compare(x, y) } }
    }

    private static func compare(_ x: UnsafeRawBufferPointer, _ y: UnsafeRawBufferPointer) -> Int {
        var i = 0
        var j = 0
        while i < x.count, j < y.count {
            let a = x[i]
            let b = y[j]
            if isDigit(a), isDigit(b) {
                var startA = i
                while startA < x.count, x[startA] == 0x30 { startA += 1 }
                var startB = j
                while startB < y.count, y[startB] == 0x30 { startB += 1 }
                var endA = startA
                while endA < x.count, isDigit(x[endA]) { endA += 1 }
                var endB = startB
                while endB < y.count, isDigit(y[endB]) { endB += 1 }
                if endA - startA != endB - startB { return endA - startA < endB - startB ? -1 : 1 }
                var k = 0
                while k < endA - startA {
                    if x[startA + k] != y[startB + k] { return x[startA + k] < y[startB + k] ? -1 : 1 }
                    k += 1
                }
                i = endA
                j = endB
                continue
            }
            let foldedA = a >= 0x41 && a <= 0x5A ? a + 0x20 : a
            let foldedB = b >= 0x41 && b <= 0x5A ? b + 0x20 : b
            if foldedA != foldedB { return foldedA < foldedB ? -1 : 1 }
            i += 1
            j += 1
        }
        if i < x.count { return 1 }
        if j < y.count { return -1 }
        // The same to people: byte order decides, so the order is total.
        var k = 0
        while k < x.count, k < y.count {
            if x[k] != y[k] { return x[k] < y[k] ? -1 : 1 }
            k += 1
        }
        return x.count == y.count ? 0 : (x.count < y.count ? -1 : 1)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
}

// MARK: Names

extension RedisKey {
    /// The name as the connection shows key names: text (bytes that aren't UTF-8 as `\xHH`, control characters as
    /// their pictures, ␀ for NUL, so every name is visible), or hex.
    func shown(in connection: RedisOpenConnection) -> String {
        let shown = display(connection.profile.keyNameFormat)
        guard connection.profile.keyNameFormat != .hex, shown.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return shown }
        var visible = String.UnicodeScalarView()
        for scalar in shown.unicodeScalars {
            if scalar.value < 0x20, let picture = Unicode.Scalar(0x2400 + scalar.value) {
                visible.append(picture)
            } else if scalar.value == 0x7F {
                visible.append("\u{2421}")
            } else {
                visible.append(scalar)
            }
        }
        return String(visible)
    }

    /// The name for a sentence, its middle left out when it's very long.
    var quotedForMessage: String {
        let text = self.text
        guard text.count > 80 else { return text }
        return String(text.prefix(50)) + "…" + String(text.suffix(25))
    }

    /// A key typed as text, as names show: `\xHH` for a byte and `\\` for a backslash; other text as UTF-8. Nil for a
    /// backslash that starts anything else.
    init?(typed text: String) {
        guard let bytes = RedisTextEscaping.unescape(text) else { return nil }
        self.init(bytes)
    }
}

/// Writes text to the general pasteboard.
@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

/// Where a Browser alert goes: over the window, or over the sheet in front of it (a sheet already on the window would
/// keep a new one waiting until it closes, while the sheet waits for the answer).
@MainActor
func redisPresentingWindow(_ window: NSWindow?) -> NSWindow? {
    var front = window
    while let sheet = front?.attachedSheet { front = sheet }
    return front
}
