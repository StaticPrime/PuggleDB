import Foundation

/// The lines an export writes, as the export output page shows them: DynamoDB JSON (`{"Item":{…}}`) and Amazon Ion
/// text (`$ion_1_0 {Item:{…}}`), one item to a line.
///
/// In Ion, a string is an Ion string, a number an Ion decimal (`1960.`, `6d2`), a binary a blob (`{{AAEC}}`), a
/// boolean and null themselves, a list a list, a map a struct, and a set a list annotated `$dynamodb_SS::`,
/// `$dynamodb_NS::` or `$dynamodb_BS::`.
package enum DynamoDBStandInExportFormats {
    /// The export's formats, by `ExportFormat`: the line for an item and the data files' extension.
    package static let extensions = ["DYNAMODB_JSON": "json", "ION": "ion"]

    /// A full export's line for `item` in `format`.
    package static func line(item: DynamoDBStandInJSON, format: String) -> String {
        format == "ION" ? "$ion_1_0 {Item:" + ion(map: item) + "}" : DynamoDBStandInJSON.object(["Item": item]).text
    }

    // MARK: Ion text

    /// An attribute map as an Ion struct, its members in name order.
    package static func ion(map: DynamoDBStandInJSON) -> String {
        let members = (map.object ?? [:]).sorted { $0.key < $1.key }.map { name, value in symbol(name) + ":" + ion(value: value) }
        return "{" + members.joined(separator: ",") + "}"
    }

    /// One attribute value (`{"S":"…"}`, `{"N":"…"}`…) as Ion.
    package static func ion(value: DynamoDBStandInJSON) -> String {
        guard let (type, inner) = value.object?.first else { return "null" }
        switch type {
        case "S": return string(inner.string ?? "")
        case "N": return decimal(inner.string ?? "0")
        case "B": return "{{" + (inner.string ?? "") + "}}"
        case "BOOL": return inner.bool == true ? "true" : "false"
        case "NULL": return "null"
        case "L": return "[" + (inner.array ?? []).map { ion(value: $0) }.joined(separator: ",") + "]"
        case "M": return ion(map: inner)
        case "SS": return "$dynamodb_SS::[" + (inner.array ?? []).map { string($0.string ?? "") }.joined(separator: ",") + "]"
        case "NS": return "$dynamodb_NS::[" + (inner.array ?? []).map { decimal($0.string ?? "0") }.joined(separator: ",") + "]"
        case "BS": return "$dynamodb_BS::[" + (inner.array ?? []).map { "{{" + ($0.string ?? "") + "}}" }.joined(separator: ",") + "]"
        default: return "null"
        }
    }

    /// A DynamoDB number as an Ion decimal: `1960` is `1960.`, `1.5` stays, and an exponent's `e` is `d` (`6E2` is
    /// `6d2`), so a reader never takes it for an integer or a float.
    package static func decimal(_ number: String) -> String {
        if let exponent = number.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            return number[..<exponent] + "d" + number[number.index(after: exponent)...]
        }
        return number.contains(".") ? number : number + "."
    }

    /// Text as an Ion string: quotes and backslashes escaped, and control characters as `\xHH`.
    package static func string(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: output += String(format: "\\x%02x", scalar.value)
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }

    /// An attribute name as an Ion symbol: bare when it's an identifier that isn't one of Ion's keywords, else quoted.
    package static func symbol(_ name: String) -> String {
        let keywords: Set<String> = ["null", "true", "false", "nan"]
        let letters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_")
        let digits = CharacterSet(charactersIn: "0123456789")
        if let first = name.unicodeScalars.first, letters.contains(first),
           name.unicodeScalars.allSatisfy({ letters.contains($0) || digits.contains($0) }), !keywords.contains(name) {
            return name
        }
        let quoted = string(name)
        return "'" + quoted.dropFirst().dropLast().replacingOccurrences(of: "'", with: "\\'") + "'"
    }
}
