import Foundation

/// Checks a value typed into a cell before it's sent (`PGValues.problem`). Only what every server version since 12
/// refuses is a problem: anything a newer server may read (`1_000`, `0x1F`, `inf` for numeric) passes, and so does
/// anything the checks can't judge.
enum PGValueCheck {
    static func problem(with text: String, for type: PGType) -> String? {
        if text.unicodeScalars.contains("\u{0}") { return "PostgreSQL text can’t hold the NUL character (U+0000)." }
        switch type.category {
        case .integer: return integerProblem(text, type: type)
        case .decimal: return decimalProblem(text, type: type)
        case .floatingPoint: return floatingPointProblem(text, type: type)
        case .money:
            let isAmount = text.contains(where: \.isNumber) || text.trimmingCharacters(in: .whitespaces).isEmpty
            return isAmount ? nil : "“\(text)” isn’t an amount of money."
        case .boolean: return isBoolean(text) ? nil : "“\(text)” isn’t true or false."
        case .uuid: return isUUID(text) ? nil : "“\(text)” isn’t a UUID."
        case .text: return textProblem(text, type: type)
        case .binary: return byteaProblem(text)
        case .json: return jsonProblem(text, type: type)
        case .date: return dateProblem(text)
        case .time: return timeProblem(text)
        case .timestamp: return timestampProblem(text)
        case .interval:
            let word = text.trimmingCharacters(in: .whitespaces).lowercased()
            let isInterval = text.contains(where: \.isNumber) || ["infinity", "-infinity", "+infinity"].contains(word)
            return isInterval ? nil : "“\(text)” isn’t an interval (try “1 day 2 hours” or “01:30:00”)."
        case .network: return networkProblem(text, type: type)
        case .bitString: return bitStringProblem(text, type: type)
        case .enumeration: return enumProblem(text, type: type)
        case .array: return arrayProblem(text, type: type)
        default: return nil
        }
    }

    // MARK: Numbers

    /// The ranges of the built-in integer types, by OID and by name.
    private static let integerRanges: [String: (String, String)] = [
        "smallint": ("-32768", "32767"), "integer": ("-2147483648", "2147483647"), "bigint": ("-9223372036854775808", "9223372036854775807"),
        "oid": ("-2147483648", "4294967295"),
    ]

    private static func integerName(_ type: PGType) -> String {
        switch type.oid {
        case PGTypeOID.int2: "smallint"
        case PGTypeOID.int4: "integer"
        case PGTypeOID.int8: "bigint"
        case PGTypeOID.oid: "oid"
        default: type.name
        }
    }

    private static func integerProblem(_ text: String, type: PGType) -> String? {
        guard let value = PGDecimalText(text, integerOnly: true, nonDecimal: true, underscores: true) else {
            return "“\(text)” isn’t a whole number."
        }
        let name = integerName(type)
        if let (low, high) = integerRanges[name], let minimum = PGDecimalText(low), let maximum = PGDecimalText(high),
           value < minimum || maximum < value {
            return "“\(text)” is out of range for \(name), which holds \(low) to \(high)."
        }
        return nil
    }

    private static func decimalProblem(_ text: String, type: PGType) -> String? {
        guard let value = PGDecimalText(text, nonDecimal: true, underscores: true) else { return "“\(text)” isn’t a number." }
        guard let (precision, scale) = typeModifiers(of: type.name, typeName: "numeric"), let precision else { return nil }
        let scaleValue = scale ?? 0
        if !value.fits(precision: precision, scale: scaleValue) {
            if value.kind != .finite { return "numeric(\(precision),\(scaleValue)) can’t hold infinity." }
            let room = precision - scaleValue
            if room <= 0 {
                return "“\(text)” is too big for numeric(\(precision),\(scaleValue)): it holds numbers under 1e\(room)."
            }
            let digits = "\(room) digit\(room == 1 ? "" : "s")"
            return "“\(text)” is too big for numeric(\(precision),\(scaleValue)), which holds up to \(digits) before the decimal point."
        }
        return nil
    }

    private static func floatingPointProblem(_ text: String, type: PGType) -> String? {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r\u{0B}\u{0C}"))
        let isReal = type.oid == PGTypeOID.float4 || type.name == "real"
        let name = isReal ? "real" : "double precision"
        guard !trimmed.isEmpty, let double = Double(trimmed) else {
            if ["nan", "infinity", "+infinity", "-infinity", "inf", "+inf", "-inf"].contains(trimmed.lowercased()) { return nil }
            return "“\(text)” isn’t a number."
        }
        if double.isNaN || trimmed.lowercased().contains("inf") { return nil }
        // Too big, or so small it would be zero though it isn't.
        let value = isReal ? Double(Float(trimmed) ?? .infinity) : double
        let isZeroText = PGDecimalText(trimmed)?.isZero ?? (value == 0)
        if value.isInfinite || (value == 0 && !isZeroText) { return "“\(text)” is out of range for \(name)." }
        return nil
    }

    /// `numeric(10,2)` → (10, 2), `bit(4)` → (4, nil); nil when `name` isn't that type, (nil, nil) without modifiers.
    static func typeModifiers(of name: String, typeName: String) -> (Int?, Int?)? {
        guard name.hasPrefix(typeName) else { return nil }
        let rest = name.dropFirst(typeName.count)
        if rest.isEmpty { return (nil, nil) }
        guard rest.hasPrefix("("), rest.hasSuffix(")") else { return nil }
        let numbers = rest.dropFirst().dropLast().split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard let first = numbers.first, let precision = first else { return nil }
        return (precision, numbers.count > 1 ? numbers[1] : nil)
    }

    // MARK: Booleans, UUIDs, text

    /// t, true, y, yes, on, f, false, n, no, off, 1, 0, any case, or a prefix the server can tell apart ("tr",
    /// "of"), with spaces around.
    static func isBoolean(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r\u{0B}\u{0C}")).lowercased()
        guard let first = value.first else { return false }
        switch first {
        case "t": return "true".hasPrefix(value)
        case "f": return "false".hasPrefix(value)
        case "y": return "yes".hasPrefix(value)
        case "n": return "no".hasPrefix(value)
        case "o": return value.count >= 2 && ("on".hasPrefix(value) || "off".hasPrefix(value))
        case "1", "0": return value.count == 1
        default: return false
        }
    }

    /// 32 hex digits, a hyphen allowed after any group of four, the whole in braces or not; no spaces.
    static func isUUID(_ text: String) -> Bool {
        var bytes = Array(text.utf8)[...]
        if bytes.first == UInt8(ascii: "{") {
            guard bytes.last == UInt8(ascii: "}") else { return false }
            bytes = bytes.dropFirst().dropLast()
        }
        var digits = 0
        var index = bytes.startIndex
        while index < bytes.endIndex {
            guard PGDecimalText.hexValue(bytes[index]) != nil else { return false }
            digits += 1
            index += 1
            if index < bytes.endIndex, bytes[index] == UInt8(ascii: "-"), digits % 4 == 0, digits < 32 { index += 1 }
        }
        return digits == 32
    }

    private static func textProblem(_ text: String, type: PGType) -> String? {
        let limit: (Int, String)?
        if let (length, _) = typeModifiers(of: type.name, typeName: "character varying"), let length {
            limit = (length, "character varying(\(length))")
        } else if let (length, _) = typeModifiers(of: type.name, typeName: "character"), let length {
            limit = (length, "character(\(length))")
        } else {
            limit = nil
        }
        guard let (length, name) = limit else { return nil }
        let scalars = Array(text.unicodeScalars)
        // Spaces past the length are dropped quietly; anything else is too long.
        guard scalars.count > length, scalars[length...].contains(where: { $0 != " " }) else { return nil }
        return "That’s \(scalars.count) characters, but \(name) holds \(length)."
    }

    // MARK: bytea and JSON

    private static func byteaProblem(_ text: String) -> String? {
        if PGByteaText.bytes(text) != nil { return nil }
        if text.hasPrefix("\\x") { return "That isn’t bytea in hex: after \\x, each byte is two digits from 0 to 9 and a to f." }
        return "That isn’t bytea: a backslash must be doubled (\\\\), start an octal byte (\\001), or start hex (\\x01)."
    }

    private static func jsonProblem(_ text: String, type: PGType) -> String? {
        let forJSONB = type.oid == PGTypeOID.jsonb || type.name == "jsonb"
        guard case .failure(let problem) = PGJSONText.tokens(Array(text.utf8), forJSONB: forJSONB) else { return nil }
        return "That isn’t valid JSON: \(problem.reason) (at character \(problem.position))."
    }

    // MARK: Dates and times

    /// Words the server reads as dates and times.
    private static let specialMoments: Set<String> = [
        "epoch", "infinity", "-infinity", "+infinity", "now", "today", "tomorrow", "yesterday", "allballs",
    ]

    private static func dateProblem(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespaces)
        if !value.contains(where: \.isNumber) {
            return specialMoments.contains(value.lowercased()) && value.lowercased() != "allballs" ? nil : "“\(text)” isn’t a date."
        }
        var scanner = ByteScanner(value)
        guard let date = scanner.looseISODate() else { return nil }
        return dateFieldProblem(date, text: text, what: "a date")
    }

    private static func timestampProblem(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespaces)
        if !value.contains(where: \.isNumber) {
            return specialMoments.contains(value.lowercased()) && value.lowercased() != "allballs" ? nil : "“\(text)” isn’t a date and time."
        }
        var scanner = ByteScanner(value)
        guard let date = scanner.looseISODate() else { return nil }
        if let problem = dateFieldProblem(date, text: text, what: "a date and time") { return problem }
        guard scanner.take(UInt8(ascii: " ")) || scanner.take(UInt8(ascii: "T")), let time = scanner.looseTime() else { return nil }
        return timeFieldProblem(time, text: text, what: "a date and time")
    }

    private static func timeProblem(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespaces)
        if !value.contains(where: \.isNumber) {
            return specialMoments.contains(value.lowercased()) ? nil : "“\(text)” isn’t a time of day."
        }
        var scanner = ByteScanner(value)
        guard let time = scanner.looseTime() else { return nil }
        return timeFieldProblem(time, text: text, what: "a time of day")
    }

    private static func dateFieldProblem(_ date: (year: Int, month: Int, day: Int, bc: Bool), text: String, what: String) -> String? {
        if date.year == 0 { return "“\(text)” isn’t \(what): there’s no year 0 (1 BC comes before 1 AD)." }
        guard (1...12).contains(date.month) else { return "“\(text)” isn’t \(what): there’s no month \(date.month)." }
        let astronomicalYear = date.bc ? 1 - date.year : date.year
        let days = PGTemporalText.daysIn(month: date.month, year: astronomicalYear)
        guard (1...days).contains(date.day) else {
            let month = monthNames[date.month - 1]
            return "“\(text)” isn’t \(what): \(month) \(date.year)\(date.bc ? " BC" : "") has \(days) days."
        }
        return nil
    }

    private static let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
                                     "November", "December"]

    private static func timeFieldProblem(_ time: (hour: Int, minute: Int, second: Int, hasFraction: Bool), text: String, what: String) -> String? {
        let pastMidnight = time.hour == 24 && (time.minute > 0 || time.second > 0 || time.hasFraction)
        if time.hour > 24 || pastMidnight || time.minute > 59 || time.second > 60 || (time.second == 60 && time.hasFraction) {
            return "“\(text)” isn’t \(what): hours go up to 24:00:00, minutes to 59 and seconds to 60."
        }
        return nil
    }

    // MARK: Network addresses and bit strings

    private static func networkProblem(_ text: String, type: PGType) -> String? {
        switch type.oid {
        case PGTypeOID.inet, PGTypeOID.cidr:
            let isCIDR = type.oid == PGTypeOID.cidr
            guard let address = PGNetworkAddress(text, cidr: isCIDR) else {
                return "“\(text)” isn’t an IP address\(isCIDR ? " or network" : "") (like 192.168.0.1\(isCIDR ? "/24" : "") or 2001:db8::1)."
            }
            if isCIDR, text.contains("/"), address.hasHostBits {
                return "“\(text)” has bits set past its /\(address.bits) mask: a cidr value is a network, with zeros there."
            }
            return nil
        case PGTypeOID.macaddr, macaddr8:
            let value = text.trimmingCharacters(in: .whitespaces)
            let digits = value.filter(\.isHexDigit).count
            let onlyAllowed = value.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "-" || $0 == "." }
            return onlyAllowed && digits >= 6 ? nil : "“\(text)” isn’t a MAC address (like 08:00:2b:01:02:03)."
        default:
            return nil
        }
    }

    private static let macaddr8: UInt32 = 774

    private static func bitStringProblem(_ text: String, type: PGType) -> String? {
        var body = Substring(text)
        var bitsPerDigit = 1
        if let first = body.first, "bBxX".contains(first) {
            bitsPerDigit = "xX".contains(first) ? 4 : 1
            body = body.dropFirst()
        }
        let valid = bitsPerDigit == 4 ? body.allSatisfy(\.isHexDigit) : body.allSatisfy { $0 == "0" || $0 == "1" }
        guard valid else {
            let hint = bitsPerDigit == 4 ? "after x, use hexadecimal digits" : "use 0s and 1s"
            return "“\(text)” isn’t a bit string: \(hint)."
        }
        let length = body.count * bitsPerDigit
        // Without a length (a result column's type), any length may be right.
        if !type.name.hasPrefix("bit varying"), let (fixed, _) = typeModifiers(of: type.name, typeName: "bit"), let size = fixed {
            if length != size { return "That’s \(length) bit\(length == 1 ? "" : "s"), but bit(\(size)) holds exactly \(size)." }
        } else if let (maximum, _) = typeModifiers(of: type.name, typeName: "bit varying"), let maximum, length > maximum {
            return "That’s \(length) bits, but bit varying(\(maximum)) holds \(maximum) at most."
        }
        return nil
    }

    // MARK: Enums and arrays

    private static func enumProblem(_ text: String, type: PGType) -> String? {
        guard let labels = type.enumLabels, !labels.contains(text) else { return nil }
        let shown = labels.prefix(12).joined(separator: ", ") + (labels.count > 12 ? ", …" : "")
        return "“\(text)” isn’t one of \(type.name)’s values: \(shown)."
    }

    private static func arrayProblem(_ text: String, type: PGType) -> String? {
        let delimiter = PGBuiltinTypes.arrayDelimiter(forElement: type.elementOID ?? 0)
        guard let elements = PGArrayText.elements(text, delimiter: delimiter) else {
            return "That isn’t an array: write it in braces, like {1,2,3} or {\"a b\",c}, with NULL for no value."
        }
        let elementType = PGValueOrder.arrayElementType(type)
        for element in elements.compactMap({ $0 }) {
            if element.hasPrefix("{") {
                if let problem = arrayProblem(element, type: type) { return problem }
            } else if let problem = problem(with: element, for: elementType) {
                return "In the array: " + problem
            }
        }
        return nil
    }
}

extension ByteScanner {
    /// "Y-M-D" with a year of four or more digits and one or two for the month and day (and " BC" when it follows the
    /// date), for checking what someone typed.
    mutating func looseISODate() -> (year: Int, month: Int, day: Int, bc: Bool)? {
        guard let year = number(minimum: 4, maximum: 9), take(UInt8(ascii: "-")), let month = number(minimum: 1, maximum: 2),
              take(UInt8(ascii: "-")), let day = number(minimum: 1, maximum: 2) else { return nil }
        if let next = peek, next >= UInt8(ascii: "0"), next <= UInt8(ascii: "9") { return nil }
        let rest = String(decoding: bytes[index...], as: UTF8.self).uppercased()
        return (year.value, month.value, day.value, rest.hasSuffix(" BC"))
    }

    /// "H:MM[:SS[.f]]", for checking what someone typed.
    mutating func looseTime() -> (hour: Int, minute: Int, second: Int, hasFraction: Bool)? {
        guard let hour = number(minimum: 1, maximum: 2), take(UInt8(ascii: ":")), let minute = number(minimum: 1, maximum: 2) else { return nil }
        var second = 0
        var hasFraction = false
        if take(UInt8(ascii: ":")) {
            guard let value = number(minimum: 1, maximum: 2) else { return nil }
            second = value.value
            if take(UInt8(ascii: ".")), let fraction = number(minimum: 1, maximum: 18) { hasFraction = fraction.value > 0 }
        }
        if let next = peek, next >= UInt8(ascii: "0"), next <= UInt8(ascii: "9") { return nil }
        return (hour.value, minute.value, second, hasFraction)
    }
}
