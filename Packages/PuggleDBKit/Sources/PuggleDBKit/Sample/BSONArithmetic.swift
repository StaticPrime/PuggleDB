import Foundation

/// Arithmetic on BSON numbers with MongoDB's result types: two Int32s give an Int32 unless the result needs an Int64;
/// integers give an Int64; a Double makes the result a Double; a Decimal128 makes it a Decimal128 (computed exactly,
/// `DecimalNumber`). What happens when an Int64 overflows is the caller's choice: aggregation falls back to a Double,
/// `$inc` and `$mul` fail.
enum BSONArithmetic {
    enum Operation {
        case add, subtract, multiply
    }

    enum Outcome {
        case value(BSONValue)
        /// The integers overflowed Int64; the associated value is the Double result.
        case longOverflow(BSONValue)
        case notNumeric
    }

    static func apply(_ operation: Operation, _ lhs: BSONValue, _ rhs: BSONValue) -> Outcome {
        guard lhs.isNumber, rhs.isNumber else { return .notNumeric }
        if lhs.type == .decimal128 || rhs.type == .decimal128,
           let left = DecimalNumber(lhs), let right = DecimalNumber(rhs) {
            let result: DecimalNumber = switch operation {
            case .add: left + right
            case .subtract: left - right
            case .multiply: left * right
            }
            return .value(.decimal128(result.decimal128))
        }
        guard let left = NumericValue(lhs), let right = NumericValue(rhs) else { return .notNumeric }
        if case .integer(let leftInteger) = left, case .integer(let rightInteger) = right {
            let (result, overflow): (Int64, Bool) = switch operation {
            case .add: leftInteger.addingReportingOverflow(rightInteger)
            case .subtract: leftInteger.subtractingReportingOverflow(rightInteger)
            case .multiply: leftInteger.multipliedReportingOverflow(by: rightInteger)
            }
            if overflow { return .longOverflow(.double(double(operation, left.doubleValue, right.doubleValue))) }
            if lhs.type == .int32, rhs.type == .int32, let small = Int32(exactly: result) { return .value(.int32(small)) }
            return .value(.int64(result))
        }
        return .value(.double(double(operation, left.doubleValue, right.doubleValue)))
    }

    private static func double(_ operation: Operation, _ lhs: Double, _ rhs: Double) -> Double {
        switch operation {
        case .add: lhs + rhs
        case .subtract: lhs - rhs
        case .multiply: lhs * rhs
        }
    }

    /// `lhs / rhs`: a Decimal128 when either is one, otherwise a Double. Nil when either isn't a number or `rhs` is 0.
    static func divide(_ lhs: BSONValue, _ rhs: BSONValue) -> BSONValue? {
        guard lhs.isNumber, rhs.isNumber, !isZero(rhs) else { return nil }
        if lhs.type == .decimal128 || rhs.type == .decimal128,
           let left = DecimalNumber(lhs), let right = DecimalNumber(rhs), let quotient = left.divided(by: right) {
            return .decimal128(quotient.decimal128)
        }
        guard let left = NumericValue(lhs), let right = NumericValue(rhs) else { return nil }
        return .double(left.doubleValue / right.doubleValue)
    }

    static func isZero(_ value: BSONValue) -> Bool {
        switch value {
        case .int32(let int): int == 0
        case .int64(let int): int == 0
        case .double(let double): double == 0
        case .decimal128(let decimal): DecimalNumber(decimal).isZero
        default: false
        }
    }

    /// Zero of the same type as `value`, as `$mul` sets a missing field.
    static func zero(like value: BSONValue) -> BSONValue {
        switch value {
        case .int64: .int64(0)
        case .double: .double(0)
        case .decimal128: .decimal128(Decimal128("0")!)
        default: .int32(0)
        }
    }
}

/// `$sum` and `$avg` over many values, as MongoDB adds them up: non-numbers are skipped; integers and Doubles are
/// summed apart from Decimal128 values (Doubles with compensated summation), and when there are decimals the other
/// total joins them at the end, converted exactly. The result is an Int32 while it fits, then an Int64, a Double once
/// a Double or an Int64 overflow is involved, and a Decimal128 once a decimal is.
struct NumericTotal {
    private var integers: Int64 = 0
    private var integersOverflowed = false
    private var sawLong = false
    private var doubles: Double = 0
    private var compensation: Double = 0
    private var sawDouble = false
    private var decimals: DecimalNumber?
    private(set) var count = 0

    mutating func add(_ value: BSONValue) {
        switch value {
        case .int32(let int):
            addInteger(Int64(int))
        case .int64(let int):
            sawLong = true
            addInteger(int)
        case .double(let double):
            sawDouble = true
            addDouble(double)
        case .decimal128(let decimal):
            decimals = (decimals ?? DecimalNumber(Int64(0))) + DecimalNumber(decimal)
        default:
            return
        }
        count += 1
    }

    private mutating func addInteger(_ integer: Int64) {
        guard !integersOverflowed else {
            addDouble(Double(integer))
            return
        }
        let (sum, overflow) = integers.addingReportingOverflow(integer)
        if overflow {
            integersOverflowed = true
            addDouble(Double(integers))
            addDouble(Double(integer))
            integers = 0
        } else {
            integers = sum
        }
    }

    /// Kahan–Babuška summation, so many Doubles add up without drifting.
    private mutating func addDouble(_ double: Double) {
        let sum = doubles + double
        if abs(doubles) >= abs(double) {
            compensation += (doubles - sum) + double
        } else {
            compensation += (double - sum) + doubles
        }
        doubles = sum
    }

    private var nonDecimalDouble: Double {
        Double(integers) + doubles + compensation
    }

    /// The sum: Int32, Int64, Double or Decimal128.
    var total: BSONValue {
        if let decimals {
            let others = sawDouble || integersOverflowed ? DecimalNumber(exactly: nonDecimalDouble) : DecimalNumber(integers)
            return .decimal128((decimals + others).decimal128)
        }
        if sawDouble || integersOverflowed { return .double(nonDecimalDouble) }
        if !sawLong, let small = Int32(exactly: integers) { return .int32(small) }
        return .int64(integers)
    }

    /// The mean of the numbers added, or null when there were none: a Decimal128 when any was one, else a Double.
    var average: BSONValue {
        guard count > 0 else { return .null }
        if case .decimal128 = total {
            return BSONArithmetic.divide(total, .int64(Int64(count))) ?? .null
        }
        return .double(nonDecimalDouble / Double(count))
    }
}
