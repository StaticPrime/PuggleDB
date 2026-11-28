import Foundation

/// Why an import, export or copy can't run or go on, in a sentence the app shows as it is: "A dump goes to a folder.",
/// "“orders.json” is a folder, so the export can’t replace it." Errors from the server or the connection arrive as
/// `DatabaseError`, and errors reading or writing files as the system's own.
public struct TransferError: Error, Hashable, Sendable, LocalizedError {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}
