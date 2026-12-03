import Foundation
import Testing
@testable import PuggleDBKit

/// Statements whose quotes, backslashes or interpolations have a scalar joined to them, in the programs Query Code writes:
/// each language reads its marks a scalar at a time, so none may end a string early or run as code.
@Suite("PostgreSQL Query Code quoting", .timeLimit(.minutes(1)))
struct PGQueryCodeQuotingTests {
    private typealias Server = PGServerReading

    private static let profile = PostgresProfile(name: "Shop", hosts: [PostgresHost(host: "db.example.com")], database: "postgres", username: "app")

    private static func code(_ language: PGQueryCode.Language, _ sql: String, parameters: [String?] = []) -> String {
        PGQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: "shop", language: language)
    }

    /// Whether `text` holds `part`, scalar for scalar.
    private static func holds(_ text: String, _ part: String) -> Bool {
        let (text, part) = (Server.scalars(text), Server.scalars(part))
        return part.count <= text.count && (0...(text.count - part.count)).contains { Array(text[$0..<($0 + part.count)]) == part }
    }

    @Test("SQL of several lines goes in a language's long string only when nothing in it ends the string or runs: catches a table's name that runs as code", arguments: PGJoiner.all)
    func longStrings(joiner: PGJoiner) {
        for mark in ["\"\"\"", "\\"] {
            #expect(!Self.holds(Self.code(.python, "SELECT 1 " + joiner(mark) + "\nFROM t"), "QUERY = \"\"\"\n"))
            #expect(!Self.holds(Self.code(.java, "SELECT 1 " + joiner(mark) + "\nFROM t"), "QUERY = \"\"\"\n"))
        }
        for mark in ["`", "${", "\\"] {
            #expect(!Self.holds(Self.code(.javascript, "SELECT 1 " + joiner(mark) + "x}\nFROM t"), "const query = `"))
        }
        #expect(!Self.holds(Self.code(.go, "SELECT 1 " + joiner("`") + "\nFROM t"), "const query = `"))
        // A line that ends in a space, which a text block drops.
        #expect(!Self.holds(Self.code(.java, "SELECT 'a" + joiner.before + " \nb'"), "QUERY = \"\"\"\n"))
        // Without any of them, the long strings stay.
        #expect(Self.holds(Self.code(.python, "SELECT 1\nFROM t" + joiner("")), "QUERY = \"\"\"\n") && Self.holds(Self.code(.javascript, "SELECT 1\nFROM t" + joiner("")), "const query = `"))
    }

    @Test("Quotes are doubled, and raw strings closed past them, whatever joins them: catches a quote that ends C#'s or Rust's string", arguments: PGJoiner.all)
    func quotes(joiner: PGJoiner) {
        let doubled = joiner.before + "\"\"" + joiner.after
        #expect(Self.holds(Self.code(.csharp, "SELECT 1 AS " + joiner("\"") + "\nFROM t"), "@\"\nSELECT 1 AS " + doubled + "\nFROM t\n\""))
        #expect(Self.holds(Self.code(.csharp, "SELECT '\\" + joiner("\"") + "'"), "@\"SELECT '\\" + doubled + "'\""))
        #expect(Self.holds(Self.code(.rust, "UPDATE t SET a = '" + joiner("\"#") + "'"), "r##\"UPDATE t SET a = '" + joiner("\"#") + "'\"##"))
    }

    @Test("A line that ends PHP's long string isn't put in one, whichever line break comes before it: catches SQL after a CRLF run as PHP")
    func phpLines() {
        #expect(!Self.code(.php, "SELECT 1\nx\r\nSQL;\r\nevil();").contains("<<<'SQL'"))
        #expect(!Self.code(.php, "SELECT 1\nx\rSQL;\revil();").contains("<<<'SQL'"))
        #expect(Self.code(.php, "SELECT 1\nFROM t").contains("<<<'SQL'"))
    }

    @Test("Percent signs are doubled for psycopg, whatever joins them: catches a mark after % read as a placeholder", arguments: PGJoiner.all)
    func percents(joiner: PGJoiner) {
        let text = Self.code(.python, "SELECT $1 LIKE '" + joiner("%") + "s'", parameters: ["a"])
        #expect(Self.holds(text, "SELECT %s LIKE '" + joiner.before + "%%" + joiner.after + "s'"), "\(text)")
    }

    @Test("A connection string's value is quoted and escaped for what it holds, whatever joins it: catches a user's name that sets another setting", arguments: PGJoiner.all)
    func connectionStrings(joiner: PGJoiner) {
        for (value, written) in [("o" + joiner("'") + "x", "'o" + joiner.before + "\\'" + joiner.after + "x'"), ("a" + joiner("\\") + "b", "'a" + joiner.before + "\\\\" + joiner.after + "b'"),
                                 ("a" + joiner(" ") + "b", "'a" + joiner(" ") + "b'"), ("a" + joiner(";") + "b", "'a" + joiner(";") + "b'"), ("plain", "plain")] {
            #expect(Server.scalars(PGQueryCodeSQL.connectionStringValue(value)) == Server.scalars(written), "\(written)")
        }
    }

    @Test("A name may hold marks and look-alikes: catches $1 in a name bound as a parameter, a string after one read as escaped, and a name's end taken for a semicolon", arguments: PGJoiner.all)
    func names(joiner: PGJoiner) {
        #expect(PGQueryCodeSQL.highestParameter(in: "SELECT a" + joiner("") + "$1") == 0)
        #expect(PGQueryCodeSQL.highestParameter(in: "SELECT a" + joiner("") + "e'x\\', $1") == 1)
        #expect(Self.holds(Self.code(.javascript, "SELECT 1 AS a\u{37E};"), "\"SELECT 1 AS a\u{37E}\"") && Self.holds(Self.code(.javascript, "SELECT 1" + joiner.before + ";"), "\"SELECT 1" + joiner.before + "\""))
    }
}
