import Foundation

/// A command the server refused, quoted as the server said it.
public struct ServerError: Error, Sendable, Hashable, LocalizedError {
    public var code: Int?
    public var codeName: String?
    public var message: String
    /// The server's labels for the error, such as `TransientTransactionError` or
    /// `RetryableWriteError`.
    public var errorLabels: [String]

    public init(code: Int?, codeName: String?, message: String, errorLabels: [String] = []) {
        self.code = code
        self.codeName = codeName
        self.message = message
        self.errorLabels = errorLabels
    }

    /// The server's message and code, as the results area shows it:
    /// "unknown operator: $regx (code 2, BadValue)".
    public var detail: String {
        switch (code, codeName) {
        case let (code?, name?): "\(message) (code \(code), \(name))"
        case let (code?, nil): "\(message) (code \(code))"
        case let (nil, name?): "\(message) (\(name))"
        case (nil, nil): message
        }
    }

    public var errorDescription: String? { detail }

    /// Whether the server labeled the error with `label`.
    public func hasLabel(_ label: String) -> Bool {
        errorLabels.contains(label)
    }
}

extension ServerError {
    /// Reads a refusal (`{ ok: 0, errmsg, code, codeName, errorLabels }`), a write error or a
    /// write-concern error, as the server sent it.
    init(reply: BSONDocument, fallbackMessage: String = "The server refused the command without giving a reason.") {
        let labels = reply["errorLabels"]?.arrayValue?.compactMap(\.stringValue) ?? []
        self.init(
            code: reply["code"]?.exactInteger,
            codeName: reply["codeName"]?.stringValue,
            message: reply["errmsg"]?.stringValue ?? fallbackMessage,
            errorLabels: labels
        )
    }
}
