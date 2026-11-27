import Foundation

/// Canonical Extended JSON: the stored form for exports, persisted queries and anything
/// else that must round-trip. Every type is wrapped (`{"$numberInt": "1"}`), so nothing is
/// inferred on the way back in.
public enum ExtendedJSON {
    /// Compact canonical Extended JSON for one document.
    public static func canonicalString(_ document: BSONDocument) -> String {
        var output = ""
        write(.document(document), to: &output)
        return output
    }

    /// Compact canonical Extended JSON for one value.
    public static func canonicalString(_ value: BSONValue) -> String {
        var output = ""
        write(value, to: &output)
        return output
    }

    /// Parses canonical or relaxed Extended JSON (strict JSON: no shell-syntax extensions), and
    /// the legacy forms other tools still write, such as `{"$regex": "…", "$options": "…"}`.
    public static func parseDocument(_ text: String) throws(ShellSyntaxError) -> BSONDocument {
        var parser = ShellSyntaxParser(text, mode: .json)
        return try parser.parseTopLevelDocument()
    }

    /// Parses what `canonicalString` wrote, such as a saved query. Like
    /// `parseDocument`, except that a `{"$regex": "…", "$options": "…"}` pair of strings stays a
    /// document: this writer always writes a regex as `$regularExpression`, so the pair is the
    /// `$regex` query operator, which `$elemMatch` accepts only as a document.
    public static func parseStoredDocument(_ text: String) throws(ShellSyntaxError) -> BSONDocument {
        var parser = ShellSyntaxParser(text, mode: .storedJSON)
        return try parser.parseTopLevelDocument()
    }

    /// Parses plain JSON without interpreting type wrappers: the literal tree, for comparing
    /// Extended JSON structurally.
    public static func parseRawJSON(_ text: String) throws(ShellSyntaxError) -> BSONDocument {
        var parser = ShellSyntaxParser(text, mode: .rawJSON)
        return try parser.parseTopLevelDocument()
    }

    // MARK: Writing

    private static func write(_ value: BSONValue, to output: inout String) {
        switch value {
        case .double(let double):
            output += "{\"$numberDouble\":\"\(doubleString(double))\"}"
        case .string(let string):
            output += jsonString(string)
        case .document(let document):
            output += "{"
            for (index, element) in document.enumerated() {
                if index > 0 { output += "," }
                output += jsonString(element.key) + ":"
                write(element.value, to: &output)
            }
            output += "}"
        case .array(let elements):
            output += "["
            for (index, element) in elements.enumerated() {
                if index > 0 { output += "," }
                write(element, to: &output)
            }
            output += "]"
        case .binary(let binary):
            let subtype = String(binary.subtype, radix: 16)
            output += "{\"$binary\":{\"base64\":\"\(binary.data.base64EncodedString())\",\"subType\":\""
                + (subtype.count == 1 ? "0" + subtype : subtype) + "\"}}"
        case .undefined:
            output += "{\"$undefined\":true}"
        case .objectId(let id):
            output += "{\"$oid\":\"\(id.hex)\"}"
        case .bool(let bool):
            output += bool ? "true" : "false"
        case .date(let date):
            output += "{\"$date\":{\"$numberLong\":\"\(date.millisecondsSinceEpoch)\"}}"
        case .null:
            output += "null"
        case .regex(let regex):
            output += "{\"$regularExpression\":{\"pattern\":\(jsonString(regex.pattern)),\"options\":\(jsonString(regex.options))}}"
        case .dbPointer(let namespace, let id):
            output += "{\"$dbPointer\":{\"$ref\":\(jsonString(namespace)),\"$id\":{\"$oid\":\"\(id.hex)\"}}}"
        case .javascript(let code):
            output += "{\"$code\":\(jsonString(code))}"
        case .symbol(let symbol):
            output += "{\"$symbol\":\(jsonString(symbol))}"
        case .javascriptWithScope(let code, let scope):
            output += "{\"$code\":\(jsonString(code)),\"$scope\":"
            write(.document(scope), to: &output)
            output += "}"
        case .int32(let int):
            output += "{\"$numberInt\":\"\(int)\"}"
        case .timestamp(let timestamp):
            output += "{\"$timestamp\":{\"t\":\(timestamp.seconds),\"i\":\(timestamp.increment)}}"
        case .int64(let int):
            output += "{\"$numberLong\":\"\(int)\"}"
        case .decimal128(let decimal):
            output += "{\"$numberDecimal\":\"\(decimal)\"}"
        case .minKey:
            output += "{\"$minKey\":1}"
        case .maxKey:
            output += "{\"$maxKey\":1}"
        }
    }

    /// Shortest round-tripping digits, `E` exponent, always a decimal point: `1.0`, `1.0E+300`.
    static func doubleString(_ double: Double) -> String {
        if double.isNaN { return "NaN" }
        if double.isInfinite { return double < 0 ? "-Infinity" : "Infinity" }
        var text = double.description
        if let exponent = text.firstIndex(of: "e") {
            if !text[..<exponent].contains(".") { text.insert(contentsOf: ".0", at: exponent) }
            text = text.replacingOccurrences(of: "e", with: "E")
        }
        return text
    }

    /// A JSON string literal: quotes, backslashes and control characters escaped; everything else as is.
    static func jsonString(_ string: String) -> String {
        var result = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            default:
                if scalar.value < 0x20 {
                    result += String(format: "\\u%04x", scalar.value)
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }
}
