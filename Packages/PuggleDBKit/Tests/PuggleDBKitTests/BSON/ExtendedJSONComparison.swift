@testable import PuggleDBKit

/// Compares two Extended JSON texts structurally, as the corpus requires ("implementations MUST
/// normalize JSON comparisons"): whitespace and escape spelling don't matter, object keys are
/// compared as sets (BSON byte comparisons check order separately), and `$numberDouble`
/// strings compare as doubles, by bit pattern, since double formatting varies by platform.
enum ExtendedJSONComparison {
    static func areEquivalent(_ lhs: String, _ rhs: String) throws -> Bool {
        let left = try ExtendedJSON.parseRawJSON(lhs)
        let right = try ExtendedJSON.parseRawJSON(rhs)
        return areEquivalent(.document(left), .document(right))
    }

    private static func areEquivalent(_ lhs: BSONValue, _ rhs: BSONValue) -> Bool {
        switch (lhs, rhs) {
        case let (.document(left), .document(right)):
            if left.keys == ["$numberDouble"], right.keys == ["$numberDouble"],
               case .string(let leftText)? = left["$numberDouble"], case .string(let rightText)? = right["$numberDouble"] {
                return doublesMatch(leftText, rightText)
            }
            guard left.count == right.count, Set(left.keys) == Set(right.keys) else { return false }
            return left.allSatisfy { element in right[element.key].map { areEquivalent(element.value, $0) } ?? false }
        case let (.array(left), .array(right)):
            return left.count == right.count && zip(left, right).allSatisfy(areEquivalent)
        default:
            return lhs == rhs
        }
    }

    private static func doublesMatch(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = double(lhs), let right = double(rhs) else { return false }
        return (left.isNaN && right.isNaN) || left.bitPattern == right.bitPattern
    }

    private static func double(_ text: String) -> Double? {
        switch text {
        case "Infinity": .infinity
        case "-Infinity": -.infinity
        case "NaN": .nan
        default: Double(text)
        }
    }
}
