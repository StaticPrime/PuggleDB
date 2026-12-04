import Foundation
import Testing
@testable import PuggleDBKit

/// The plain names of JSON and CSV export files, escaped one Unicode scalar at a time.
@Suite("Transfer file names", .timeLimit(.minutes(1)))
struct TransferFileNameTests {
    /// Kept out of the checks’ own literals, where a slash before it would join it.
    private static let accent = "\u{301}"

    private static func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    @Test("A slash or a percent sign with a mark joined to it is escaped as a plain one is: catches a file name holding a slash, which can’t be written")
    func escapesMarkedSlash() {
        let name = TransferFileNames.plainName("pets/" + Self.accent + "cats 50%" + Self.accent)
        #expect(!name.unicodeScalars.contains("/"))
        #expect(Self.scalars(name) == Self.scalars("pets%2F" + Self.accent + "cats 50%25" + Self.accent))
        #expect(TransferFileNames.plainName("a/b%c") == "a%2Fb%25c")
        #expect(TransferFileNames.plainName("") == "documents")
    }
}
