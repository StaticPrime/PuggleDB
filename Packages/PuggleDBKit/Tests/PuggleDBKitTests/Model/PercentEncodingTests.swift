import Foundation
import Testing
@testable import PuggleDBKit

/// Percent-encoding in connection strings, read byte by byte: a `%` is one whatever Swift joins to it.
@Suite("Percent-encoding", .timeLimit(.minutes(1)))
struct PercentEncodingTests {
    /// A combining accent, which joins the character before it, and a number sign, which joins the one after it.
    private static let (accent, sign) = ("\u{301}", "\u{600}")

    private static func scalars(_ text: String?) -> [UInt32]? { text?.unicodeScalars.map(\.value) }

    @Test("An escape is decoded whatever joins its %: catches a host or a database’s name kept as it was typed, escapes and all")
    func joinedEscapes() {
        for prefix in [Self.sign, "\u{D4E}", "\u{110BD}", "x" + Self.sign] {
            #expect(Self.scalars(PercentEncoding.decode(Substring(prefix + "%2E"))) == Self.scalars(prefix + "."))
            #expect(Self.scalars(PercentEncoding.decode(Substring(prefix + "%2e%41"))) == Self.scalars(prefix + ".A"))
        }
        #expect(Self.scalars(PercentEncoding.decode("%2E\u{301}")) == Self.scalars("." + Self.accent))
    }

    @Test("A % that starts no escape is refused whatever joins it: catches a mark after a % that hides it")
    func joinedProblems() {
        for text in ["a%" + Self.accent, "a%" + Self.accent + "2E", "%2" + Self.accent + "E", Self.sign + "%zz", Self.sign + "%"] {
            #expect(PercentEncoding.decode(Substring(text)) == nil, "\(Self.scalars(text) ?? [])")
        }
    }

    @Test("Text encodes and decodes as itself, marks and all")
    func roundTrip() {
        for text in ["plain", "", "50%" + Self.accent, Self.sign + "%", "a/b?c#d", "é☃\u{1F436}", "%2E"] {
            #expect(Self.scalars(PercentEncoding.decode(Substring(PercentEncoding.encode(text)))) == Self.scalars(text))
        }
    }
}
