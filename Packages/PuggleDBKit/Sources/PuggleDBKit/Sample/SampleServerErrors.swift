import Foundation

/// The errors the sample server answers with, worded and numbered as MongoDB 8.0 words and numbers them, so the app
/// shows the same messages it would get from a real server.
extension ServerError {
    static func badValue(_ message: String) -> ServerError {
        ServerError(code: 2, codeName: "BadValue", message: message)
    }

    static func failedToParse(_ message: String) -> ServerError {
        ServerError(code: 9, codeName: "FailedToParse", message: message)
    }

    static func typeMismatch(_ message: String) -> ServerError {
        ServerError(code: 14, codeName: "TypeMismatch", message: message)
    }

    static func unauthorized(_ message: String) -> ServerError {
        ServerError(code: 13, codeName: "Unauthorized", message: message)
    }

    static func namespaceNotFound(_ message: String) -> ServerError {
        ServerError(code: 26, codeName: "NamespaceNotFound", message: message)
    }

    static func namespaceExists(_ message: String) -> ServerError {
        ServerError(code: 48, codeName: "NamespaceExists", message: message)
    }

    static func invalidOptions(_ message: String) -> ServerError {
        ServerError(code: 72, codeName: "InvalidOptions", message: message)
    }

    static func invalidNamespace(_ message: String) -> ServerError {
        ServerError(code: 73, codeName: "InvalidNamespace", message: message)
    }

    static func immutableField(_ message: String) -> ServerError {
        ServerError(code: 66, codeName: "ImmutableField", message: message)
    }

    static func pathNotViable(_ message: String) -> ServerError {
        ServerError(code: 28, codeName: "PathNotViable", message: message)
    }

    static func conflictingUpdateOperators(_ message: String) -> ServerError {
        ServerError(code: 40, codeName: "ConflictingUpdateOperators", message: message)
    }

    static func authenticationFailed() -> ServerError {
        ServerError(code: 18, codeName: "AuthenticationFailed", message: "Authentication failed.")
    }

    static func viewNotCollection(_ namespace: String) -> ServerError {
        ServerError(code: 166, codeName: "CommandNotSupportedOnView", message: "Namespace \(namespace) is a view, not a collection")
    }

    static func invalidPipelineOperator(_ message: String) -> ServerError {
        ServerError(code: 168, codeName: "InvalidPipelineOperator", message: message)
    }

    /// One of the server's numbered assertions, whose code name is "Location" and the number.
    static func location(_ code: Int, _ message: String) -> ServerError {
        ServerError(code: code, codeName: "Location\(code)", message: message)
    }

    /// Something MongoDB can do that the sample server doesn't: a query operator, stage, expression or command option.
    static func unsupported(_ feature: String) -> ServerError {
        .badValue("PuggleDB's sample server can't run \(feature)")
    }

    /// The same error with its message after `prefix`, as the server reports errors raised while a query runs.
    func prefixed(_ prefix: String) -> ServerError {
        ServerError(code: code, codeName: codeName, message: prefix + message)
    }

    /// The reply for a failed command: `{ ok: 0, errmsg, code, codeName }`.
    var replyDocument: BSONDocument {
        [
            "ok": .double(0),
            "errmsg": .string(message),
            "code": .int32(Int32(code ?? 8)),
            "codeName": .string(codeName ?? "UnknownError"),
        ]
    }
}

/// How the server writes values into its messages ("dup key: { _id: ObjectId('…') }", "in element {a: 5}"): close to
/// MongoDB's own text, which differs from the shell syntax the app shows elsewhere.
enum ServerText {
    /// `{ _id: 1 }`, as duplicate key messages show a key; nested documents are spaced too.
    static func spacedDocument(_ document: BSONDocument) -> String {
        guard !document.isEmpty else { return "{}" }
        return "{ " + document.map { "\($0.key): \(spacedValue($0.value))" }.joined(separator: ", ") + " }"
    }

    private static func spacedValue(_ value: BSONValue) -> String {
        if case .document(let document) = value { return spacedDocument(document) }
        return Self.value(value)
    }

    /// `{a: 5}`, as update errors show a document or field.
    static func compactDocument(_ document: BSONDocument) -> String {
        "{" + document.map { "\($0.key): \(value($0.value))" }.joined(separator: ", ") + "}"
    }

    static func value(_ value: BSONValue) -> String {
        switch value {
        case .string(let string): return "\"" + string.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        case .int32(let int): return String(int)
        case .int64(let int): return String(int)
        case .double(let double):
            if double.isNaN { return "nan.0" }
            if double.isInfinite { return double > 0 ? "inf.0" : "-inf.0" }
            if double == double.rounded(), abs(double) < 1e16 { return String(format: "%.1f", double) }
            return String(double)
        case .decimal128(let decimal): return "NumberDecimal(\"\(decimal)\")"
        case .objectId(let id): return "ObjectId('\(id.hex)')"
        case .bool(let bool): return bool ? "true" : "false"
        case .null: return "null"
        case .undefined: return "undefined"
        case .minKey: return "MinKey"
        case .maxKey: return "MaxKey"
        case .document(let document): return compactDocument(document)
        case .array(let elements): return elements.isEmpty ? "[]" : "[ " + elements.map { Self.value($0) }.joined(separator: ", ") + " ]"
        case .date(let date): return "new Date(\(date.millisecondsSinceEpoch))"
        default: return ShellSyntax.format(value)
        }
    }

    /// A BSON type's name as the server's messages give it: "int", "string", "object", …
    static func typeName(_ value: BSONValue?) -> String {
        guard let value else { return "missing" }
        return value.type.queryAlias
    }
}
