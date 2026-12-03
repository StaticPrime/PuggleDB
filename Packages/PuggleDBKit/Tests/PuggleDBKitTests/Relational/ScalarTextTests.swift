import Foundation
import Testing
@testable import PuggleDBKit

/// Quotes, brackets and backslashes with a mark joined to them, which Swift sees as one character and a server as two.
@Suite("Scalar text", .timeLimit(.minutes(1)))
struct ScalarTextTests {
    /// Kept out of the checks’ own literals, where a quote before it would join it.
    private static let accent = "\u{301}"
    private static let prefix = "\u{600}"

    private static func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }

    @Test("A mark is doubled with a combining mark after it or a joining one before it: catches a quote that ends a name early", arguments: ["'", "\"", "]", "`", "\\"])
    func doubles(mark: String) {
        let scalar = mark.unicodeScalars.first!
        #expect(Self.scalars(ScalarText.doubling(scalar, in: "x" + mark + Self.accent + "y")) == Self.scalars("x" + mark + mark + Self.accent + "y"))
        #expect(Self.scalars(ScalarText.doubling(scalar, in: Self.prefix + mark + "y")) == Self.scalars(Self.prefix + mark + mark + "y"))
        #expect(ScalarText.contains(scalar, in: "x" + mark + Self.accent))
        #expect(!ScalarText.contains(scalar, in: "plain"))
    }

    @Test("Doubling then undoubling gives the text back, marks and all: catches a name changed by its own quoting", arguments: ["", "a", "a'b", "''", "'\u{301}", "\u{600}'x'", "é'\u{301}'"])
    func roundTrips(text: String) {
        #expect(Self.scalars(ScalarText.undoubling("'", in: ScalarText.doubling("'", in: text))) == Self.scalars(text))
    }

    @Test("A quoted name is read past its doubled marks, with brackets’ two ends: catches a name cut at a doubled bracket")
    func unquotes() {
        let name = "a]" + Self.accent + "b[c"
        let written = "[" + ScalarText.doubling("]", in: name) + "]"
        #expect(Self.scalars(ScalarText.unquoted(written, open: "[", close: "]")) == Self.scalars(name))
        #expect(ScalarText.unquoted("plain", open: "\"", close: "\"") == "plain")
    }

    @Test("A mark can be written another way, scalar by scalar: catches a backslash an accent hides")
    func replaces() {
        #expect(Self.scalars(ScalarText.replacing("\\", with: "\\\\", in: "a\\" + Self.accent)) == Self.scalars("a\\\\" + Self.accent))
    }
}
