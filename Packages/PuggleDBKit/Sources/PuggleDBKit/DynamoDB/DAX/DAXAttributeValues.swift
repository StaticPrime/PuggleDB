import Foundation

/// How DAX writes DynamoDB values in CBOR: strings as text, binary as byte strings, numbers as whole numbers, bignums or
/// decimal fractions, sets as tagged arrays, lists as arrays and maps as maps.
enum DAXAttributeValues {
    /// The tag of a string set's array.
    static let stringSetTag: UInt64 = 3321
    /// The tag of a number set's array.
    static let numberSetTag: UInt64 = 3322
    /// The tag of a binary set's array.
    static let binarySetTag: UInt64 = 3323
    /// The tag of a list index inside an expression's document path.
    static let listIndexTag: UInt64 = 3324

    // MARK: Writing

    /// Writes a value.
    static func write(_ value: DynamoDBValue, to writer: inout DAXCBORWriter) {
        switch value {
        case .string(let text): writer.text(text)
        case .binary(let data): writer.byteString(Array(data))
        case .bool(let flag): writer.bool(flag)
        case .null: writer.null()
        case .number(let number): write(number, to: &writer)
        case .stringSet(let texts):
            writer.tag(stringSetTag)
            writer.arrayHeader(texts.count)
            for text in texts { writer.text(text) }
        case .numberSet(let numbers):
            writer.tag(numberSetTag)
            writer.arrayHeader(numbers.count)
            for number in numbers { write(number, to: &writer) }
        case .binarySet(let items):
            writer.tag(binarySetTag)
            writer.arrayHeader(items.count)
            for data in items { writer.byteString(Array(data)) }
        case .list(let values):
            writer.arrayHeader(values.count)
            for element in values { write(element, to: &writer) }
        case .map(let item):
            writer.mapHeader(item.count)
            for attribute in item.attributes {
                writer.text(attribute.name)
                write(attribute.value, to: &writer)
            }
        }
    }

    /// The value's CBOR.
    static func encoded(_ value: DynamoDBValue) -> [UInt8] {
        var writer = DAXCBORWriter()
        write(value, to: &writer)
        return writer.bytes
    }

    /// Writes a number as DynamoDB writes it back: a whole number of up to 18 characters as a CBOR integer, a longer
    /// one as a bignum, and one with a fraction as a decimal fraction (tag 4) of its digits and a power of ten.
    static func write(_ number: DynamoDBNumber, to writer: inout DAXCBORWriter) {
        guard !number.isZero else {
            writer.int(0)
            return
        }
        let digits = number.digits
        if number.exponent >= digits.count {
            // A whole number: its digits and the zeros after them.
            let whole = digits + Array(repeating: 0, count: number.exponent - digits.count)
            writeInteger(negative: number.isNegative, digits: whole, to: &writer)
        } else {
            // mantissa × 10^-(digits after the point)
            writer.tag(4)
            writer.arrayHeader(2)
            writer.int(number.exponent - digits.count)
            writeInteger(negative: number.isNegative, digits: digits, to: &writer)
        }
    }

    /// A whole number from its decimal digits: an integer when it's at most 18 characters, else a bignum.
    private static func writeInteger(negative: Bool, digits: [UInt8], to writer: inout DAXCBORWriter) {
        if digits.count + (negative ? 1 : 0) <= 18 {
            let magnitude = digits.reduce(Int64(0)) { $0 * 10 + Int64($1) }
            writer.int(negative ? -magnitude : magnitude)
            return
        }
        var magnitude = bigEndianBytes(ofDecimal: digits)
        if negative {
            // Tag 3 holds −1 − n, so n is the magnitude less one.
            subtractOne(from: &magnitude)
            writer.tag(3)
        } else {
            writer.tag(2)
        }
        writer.byteString(magnitude)
    }

    // MARK: Reading

    /// Why DAX's CBOR isn't a value.
    struct Unreadable: Error, Hashable, Sendable {
        var detail: String
    }

    /// The value an item is.
    static func value(_ item: DAXCBORItem) throws(Unreadable) -> DynamoDBValue {
        switch item {
        case .text(let text): return .string(text)
        case .bytes(let bytes): return .binary(Data(bytes))
        case .bool(let flag): return .bool(flag)
        case .null, .undefined: return .null
        case .unsigned, .negative, .double: return .number(try number(item))
        case .tag(let tag, let inner):
            switch tag {
            case stringSetTag:
                guard let elements = inner.array else { throw Unreadable(detail: "a string set that isn't an array") }
                var texts: [String] = []
                for element in elements {
                    guard let text = element.text else { throw Unreadable(detail: "a string set with a value that isn't a string") }
                    texts.append(text)
                }
                return .stringSet(texts)
            case numberSetTag:
                guard let elements = inner.array else { throw Unreadable(detail: "a number set that isn't an array") }
                var numbers: [DynamoDBNumber] = []
                for element in elements { numbers.append(try number(element)) }
                return .numberSet(numbers)
            case binarySetTag:
                guard let elements = inner.array else { throw Unreadable(detail: "a binary set that isn't an array") }
                var items: [Data] = []
                for element in elements {
                    guard let bytes = element.bytes else { throw Unreadable(detail: "a binary set with a value that isn't binary") }
                    items.append(Data(bytes))
                }
                return .binarySet(items)
            case 2, 3, 4:
                return .number(try number(item))
            default:
                throw Unreadable(detail: "a value with the tag \(tag)")
            }
        case .array(let elements):
            var values: [DynamoDBValue] = []
            values.reserveCapacity(elements.count)
            for element in elements { values.append(try value(element)) }
            return .list(values)
        case .map(let pairs):
            var attributes: [DynamoDBAttribute] = []
            attributes.reserveCapacity(pairs.count)
            for pair in pairs {
                guard let name = pair.key.text else { throw Unreadable(detail: "a map with a name that isn't a string") }
                attributes.append(DynamoDBAttribute(name: name, value: try value(pair.value)))
            }
            return .map(DynamoDBItem(attributes))
        }
    }

    /// The number an item is: an integer, a bignum, a decimal fraction or a float, written as DynamoDB writes numbers
    /// ("3.14", not "314E-2").
    static func number(_ item: DAXCBORItem) throws(Unreadable) -> DynamoDBNumber {
        guard let text = numberText(item), let number = DynamoDBNumber(text) else {
            throw Unreadable(detail: "a number that isn't one")
        }
        return number.canonical
    }

    /// The decimal text of a CBOR number, or nil when it isn't one.
    static func numberText(_ item: DAXCBORItem) -> String? {
        switch item {
        case .unsigned(let value):
            return String(value)
        case .negative(let value):
            // −1 − n, worked out in decimal so the smallest one fits.
            return "-" + decimalText(addingOneTo: bigEndianBytes(value))
        case .tag(2, .bytes(let magnitude)):
            return decimalText(of: magnitude)
        case .tag(3, .bytes(let magnitude)):
            return "-" + decimalText(addingOneTo: magnitude)
        case .tag(4, .array(let parts)):
            guard parts.count == 2, let exponent = parts[0].int, let mantissa = numberText(parts[1]), !mantissa.contains("E") else { return nil }
            return mantissa + "E" + String(exponent)
        case .double(let value):
            guard value.isFinite else { return nil }
            if value == value.rounded(), abs(value) < 1e18 { return String(Int64(value)) }
            return String(value)
        default:
            return nil
        }
    }

    // MARK: Big numbers

    /// A whole number's decimal digits as big-endian bytes without leading zeros.
    static func bigEndianBytes(ofDecimal digits: [UInt8]) -> [UInt8] {
        var remaining = digits
        var bytes: [UInt8] = []
        // Long division by 256 until nothing is left.
        while !remaining.isEmpty {
            var quotient: [UInt8] = []
            quotient.reserveCapacity(remaining.count)
            var carry = 0
            for digit in remaining {
                let current = carry * 10 + Int(digit)
                let next = current / 256
                if !quotient.isEmpty || next != 0 { quotient.append(UInt8(next)) }
                carry = current % 256
            }
            bytes.append(UInt8(carry))
            remaining = quotient
        }
        return bytes.reversed()
    }

    private static func bigEndianBytes(_ value: UInt64) -> [UInt8] {
        var bytes: [UInt8] = []
        var rest = value
        while rest > 0 {
            bytes.append(UInt8(rest & 0xFF))
            rest >>= 8
        }
        return bytes.reversed()
    }

    /// Big-endian bytes as decimal text ("0" for none).
    static func decimalText(of magnitude: [UInt8]) -> String {
        var digits: [UInt8] = [0]
        for byte in magnitude {
            // digits = digits × 256 + byte, least significant digit first.
            var carry = Int(byte)
            for index in digits.indices {
                let current = Int(digits[index]) * 256 + carry
                digits[index] = UInt8(current % 10)
                carry = current / 10
            }
            while carry > 0 {
                digits.append(UInt8(carry % 10))
                carry /= 10
            }
        }
        while digits.count > 1, digits.last == 0 { digits.removeLast() }
        return String(decoding: digits.reversed().map { $0 + UInt8(ascii: "0") }, as: UTF8.self)
    }

    private static func decimalText(addingOneTo magnitude: [UInt8]) -> String {
        var bytes = magnitude
        var index = bytes.count - 1
        while index >= 0 {
            if bytes[index] == 0xFF {
                bytes[index] = 0
                index -= 1
            } else {
                bytes[index] += 1
                break
            }
        }
        if index < 0 { bytes.insert(1, at: 0) }
        return decimalText(of: bytes)
    }

    private static func subtractOne(from bytes: inout [UInt8]) {
        var index = bytes.count - 1
        while index >= 0 {
            if bytes[index] == 0 {
                bytes[index] = 0xFF
                index -= 1
            } else {
                bytes[index] -= 1
                break
            }
        }
        while bytes.count > 1, bytes.first == 0 { bytes.removeFirst() }
    }
}

extension DynamoDBNumber {
    /// The same number with the text DynamoDB writes for it. A number far outside DynamoDB's range (which no item can
    /// hold) keeps its text, rather than being written out with millions of zeros.
    var canonical: DynamoDBNumber {
        guard (-160...160).contains(exponent) else { return self }
        let text = canonicalText
        return self.text == text ? self : DynamoDBNumber(text) ?? self
    }
}
