import Foundation

/// Why bytes couldn’t be read in a format, as a clause (“it ends in the middle of a string”); it becomes a
/// `RedisFormatFailure`.
struct RedisFormatProblem: Error, Hashable {
    var reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    /// A value nested deeper than a tree may be.
    static let tooDeep = RedisFormatProblem("it nests deeper than \(RedisJSONNode.maxDepth) levels")
    /// A value nested deeper than the calling thread’s stack is trusted with; `RedisFormatStack` decodes it again on a
    /// thread with a large stack.
    static let needsDeepStack = RedisFormatProblem("it nests deeply")

    /// Throws when `depth` reaches `limit`: `needsDeepStack` for the shallow limit, `tooDeep` for the real one.
    static func check(depth: Int, limit: Int) throws(RedisFormatProblem) {
        guard depth >= limit else { return }
        throw limit < RedisJSONNode.maxDepth ? needsDeepStack : tooDeep
    }
}

// MARK: Deep values

/// Runs work that recurses once per level of a value’s nesting where the stack can take it. Threads that run Swift
/// tasks have 512 KiB of stack, which a few hundred levels of an unoptimized build’s frames can exceed, so readers first
/// go only `shallowDepth` levels deep on the calling thread, and a value that nests deeper is read again on a thread of
/// its own with a 16 MiB stack, up to `RedisJSONNode.maxDepth` levels.
enum RedisFormatStack {
    static let shallowDepth = 16
    static let stackSize = 16 << 20

    /// Runs a reader with the shallow limit, and again with the full limit on a large stack when that isn’t enough.
    static func decode(_ read: @escaping @Sendable (_ limit: Int) throws(RedisFormatProblem) -> RedisJSONNode) throws(RedisFormatProblem) -> RedisJSONNode {
        do {
            return try read(shallowDepth)
        } catch {
            guard error == .needsDeepStack else { throw error }
        }
        return try onLargeStack { () throws(RedisFormatProblem) in try read(RedisJSONNode.maxDepth) }
    }

    /// Runs `work` on a thread with a large stack and waits for it to finish.
    static func onLargeStack<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) throws(Failure) -> Value {
        let box = RedisFormatStackResult<Value, Failure>()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.result = Result { () throws(Failure) -> Value in try work() }
            done.signal()
        }
        thread.stackSize = stackSize
        thread.start()
        done.wait()
        return try box.result!.get()
    }
}

/// The result a large-stack thread hands back; the semaphore it signals orders the write before the read.
private final class RedisFormatStackResult<Value, Failure: Error>: @unchecked Sendable {
    var result: Result<Value, Failure>?
}

// MARK: Reading bytes

/// A cursor over bytes for the binary formats’ readers, throwing a problem when the bytes end too soon.
struct RedisFormatBytes {
    let bytes: [UInt8]
    var index: Int
    /// Where reading must stop.
    let end: Int

    init(_ bytes: [UInt8], from start: Int = 0, to end: Int? = nil) {
        self.bytes = bytes
        index = start
        self.end = end ?? bytes.count
    }

    var isAtEnd: Bool { index >= end }
    var remaining: Int { end - index }

    func peek() throws(RedisFormatProblem) -> UInt8 {
        guard index < end else { throw RedisFormatProblem("it ends too soon") }
        return bytes[index]
    }

    mutating func byte() throws(RedisFormatProblem) -> UInt8 {
        guard index < end else { throw RedisFormatProblem("it ends too soon") }
        defer { index += 1 }
        return bytes[index]
    }

    /// The next `count` bytes.
    mutating func take(_ count: Int) throws(RedisFormatProblem) -> ArraySlice<UInt8> {
        guard count >= 0, count <= end - index else { throw RedisFormatProblem("it ends too soon") }
        defer { index += count }
        return bytes[index..<(index + count)]
    }

    /// The next `count` bytes as an unsigned big-endian number (at most 8).
    mutating func bigEndian(_ count: Int) throws(RedisFormatProblem) -> UInt64 {
        try take(count).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    /// The next `count` bytes as an unsigned little-endian number (at most 8).
    mutating func littleEndian(_ count: Int) throws(RedisFormatProblem) -> UInt64 {
        try take(count).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    /// The bytes up to (not including) the next line feed, which is skipped.
    mutating func line() throws(RedisFormatProblem) -> ArraySlice<UInt8> {
        guard let newline = bytes[index..<end].firstIndex(of: 0x0A) else { throw RedisFormatProblem("a line isn’t ended") }
        defer { index = newline + 1 }
        return bytes[index..<newline]
    }
}

// MARK: Strings in trees

enum RedisFormatText {
    /// A tree string for bytes: their text when they’re UTF-8, else `RedisTextEscaping.escape`’s text (bytes that
    /// aren’t UTF-8 as `\xHH`), so nothing is hidden.
    static func string<Bytes: RandomAccessCollection<UInt8>>(_ bytes: Bytes) -> String where Bytes.Index == Int {
        if let text = RedisTextEscaping.validUTF8(bytes) { return text }
        return RedisTextEscaping.escape(Data(bytes))
    }
}

// MARK: Big integers

/// Whole numbers of any size, only as far as writing them in decimal needs.
enum RedisFormatBigInt {
    /// The decimal digits of an unsigned big-endian magnitude (“0” for none).
    static func decimal<Bytes: Collection<UInt8>>(bigEndianMagnitude bytes: Bytes) -> String {
        // Base 10⁹ limbs, least significant first, multiplied up one byte at a time.
        var limbs: [UInt32] = []
        for byte in bytes {
            var carry = UInt64(byte)
            for index in limbs.indices {
                let value = UInt64(limbs[index]) * 256 + carry
                limbs[index] = UInt32(value % 1_000_000_000)
                carry = value / 1_000_000_000
            }
            while carry > 0 {
                limbs.append(UInt32(carry % 1_000_000_000))
                carry /= 1_000_000_000
            }
        }
        guard let last = limbs.last else { return "0" }
        var text = String(last)
        for limb in limbs.dropLast().reversed() {
            let digits = String(limb)
            text += String(repeating: "0", count: 9 - digits.count) + digits
        }
        return text
    }

    /// The decimal text of a little-endian two’s-complement integer of any length, as pickle’s LONG1 and LONG4
    /// write them (“0” for no bytes).
    static func decimal(littleEndianTwosComplement bytes: ArraySlice<UInt8>) -> String {
        guard let top = bytes.last else { return "0" }
        let bigEndian = Array(bytes.reversed())
        guard top & 0x80 != 0 else { return decimal(bigEndianMagnitude: bigEndian) }
        // Negative: the magnitude is the bytes inverted, plus one.
        var magnitude = bigEndian.map { ~$0 }
        for index in magnitude.indices.reversed() {
            let (sum, overflow) = magnitude[index].addingReportingOverflow(1)
            magnitude[index] = sum
            if !overflow { break }
        }
        return "-" + decimal(bigEndianMagnitude: magnitude)
    }

    /// Text with a decimal point put `scale` digits from the right of an integer’s digits, as a decimal number with a
    /// scale reads (“-12345”, 2 → “-123.45”; “5”, 3 → “0.005”; a negative scale adds an exponent).
    static func scaled(_ integer: String, scale: Int) -> String {
        let negative = integer.hasPrefix("-")
        let digits = negative ? String(integer.dropFirst()) : integer
        let sign = negative ? "-" : ""
        if scale == 0 { return integer }
        if scale < 0 { return sign + digits + "e+" + String(-scale) }
        if digits.count > scale {
            let split = digits.index(digits.endIndex, offsetBy: -scale)
            return sign + digits[..<split] + "." + digits[split...]
        }
        return sign + "0." + String(repeating: "0", count: scale - digits.count) + digits
    }
}

// MARK: Dates

/// Dates written out exactly, from seconds and nanoseconds, without calendars or locales.
enum RedisFormatDates {
    /// The UTC date and time of seconds since 1970 in ISO 8601: “2026-11-28T16:05:09Z”, with a fraction of three, six or
    /// nine digits when there is one (“…09.250Z”). Years past 9999 get a “+”, years before 1 a “-”.
    static func iso8601(seconds: Int64, nanoseconds: Int = 0, zone: String = "Z") -> String {
        let (days, secondOfDay) = floorDivide(seconds, 86_400)
        let (year, month, day) = civil(days: days)
        let time = clock(hour: Int(secondOfDay / 3600), minute: Int(secondOfDay / 60 % 60), second: Int(secondOfDay % 60), nanoseconds: nanoseconds)
        return date(year: year, month: month, day: day) + "T" + time + zone
    }

    /// Seconds and nanoseconds since 1970 from ISO 8601 UTC text as `iso8601` writes it (a fraction of 1 to 9 digits,
    /// “Z” or “+00:00”); nil for anything else.
    static func parseISO8601(_ text: String) -> (seconds: Int64, nanoseconds: Int)? {
        var utf8 = Array(text.utf8)[...]
        func number(_ count: Int) -> Int64? {
            guard utf8.count >= count, utf8.prefix(count).allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            defer { utf8 = utf8.dropFirst(count) }
            return utf8.prefix(count).reduce(Int64(0)) { $0 * 10 + Int64($1 - 0x30) }
        }
        func skip(_ character: Character) -> Bool {
            guard utf8.first == character.asciiValue else { return false }
            utf8 = utf8.dropFirst()
            return true
        }
        var sign: Int64 = 1
        if skip("-") { sign = -1 } else { _ = skip("+") }
        let yearDigits = utf8.prefix { $0 >= 0x30 && $0 <= 0x39 }.count
        guard yearDigits >= 4, let year = number(yearDigits), skip("-"), let month = number(2), skip("-"), let day = number(2), skip("T"),
              let hour = number(2), skip(":"), let minute = number(2), skip(":"), let second = number(2),
              (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 60 else { return nil }
        var nanoseconds = 0
        if skip(".") {
            let digits = utf8.prefix { $0 >= 0x30 && $0 <= 0x39 }
            guard (1...9).contains(digits.count), let fraction = number(digits.count) else { return nil }
            nanoseconds = Int(fraction) * [1, 100_000_000, 10_000_000, 1_000_000, 100_000, 10_000, 1000, 100, 10, 1][digits.count]
        }
        guard skip("Z") || (Array(utf8) == Array("+00:00".utf8) && { utf8 = utf8.dropFirst(6); return true }()), utf8.isEmpty else { return nil }
        let days = RedisFormatDates.days(year: sign * year, month: Int(month), day: Int(day))
        return (days * 86_400 + hour * 3600 + minute * 60 + second, nanoseconds)
    }

    /// “2026-11-28”, with a sign for years outside 1…9999.
    static func date(year: Int64, month: Int, day: Int) -> String {
        let digits = String(abs(year))
        let padded = String(repeating: "0", count: max(0, 4 - digits.count)) + digits
        let sign = year < 0 ? "-" : year > 9999 ? "+" : ""
        return sign + padded + "-" + two(month) + "-" + two(day)
    }

    /// “16:05:09”, with “.250”, “.250001” or “.250000001” for a fraction (the fewest groups of three that hold it).
    static func clock(hour: Int, minute: Int, second: Int, nanoseconds: Int) -> String {
        two(hour) + ":" + two(minute) + ":" + two(second) + fraction(nanoseconds)
    }

    /// “.250”, “.250001” or “.250000001”, or nothing for no fraction.
    static func fraction(_ nanoseconds: Int) -> String {
        guard nanoseconds > 0 else { return "" }
        var digits = String(nanoseconds)
        digits = String(repeating: "0", count: 9 - digits.count) + digits
        if nanoseconds % 1_000_000 == 0 { return "." + digits.prefix(3) }
        if nanoseconds % 1000 == 0 { return "." + digits.prefix(6) }
        return "." + digits
    }

    /// “+05:30”, “-08:00”, or “Z” when `utcAsZ` and the offset is zero; seconds are added when the offset has them.
    static func offset(seconds: Int, utcAsZ: Bool) -> String {
        if seconds == 0, utcAsZ { return "Z" }
        let sign = seconds < 0 ? "-" : "+"
        let magnitude = abs(seconds)
        let text = sign + two(magnitude / 3600) + ":" + two(magnitude / 60 % 60)
        return magnitude % 60 == 0 ? text : text + ":" + two(magnitude % 60)
    }

    static func two(_ value: Int) -> String {
        value < 10 && value >= 0 ? "0" + String(value) : String(value)
    }

    /// Floor division and the non-negative remainder.
    static func floorDivide(_ value: Int64, _ divisor: Int64) -> (Int64, Int64) {
        var quotient = value / divisor
        var remainder = value % divisor
        if remainder < 0 {
            quotient -= 1
            remainder += divisor
        }
        return (quotient, remainder)
    }

    /// The proleptic Gregorian year, month and day of a count of days since 1970-01-01.
    static func civil(days: Int64) -> (year: Int64, month: Int, day: Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), Int(month), Int(day))
    }

    /// The count of days since 1970-01-01 of a proleptic Gregorian date.
    static func days(year: Int64, month: Int, day: Int) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let shiftedMonth = Int64(month > 2 ? month - 3 : month + 9)
        let dayOfYear = (153 * shiftedMonth + 2) / 5 + Int64(day) - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}
