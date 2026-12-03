import Foundation
import Testing
@testable import PuggleDBKit

/// Roles, grants, settings and options whose quotes, percent signs, dollars or equals signs have a scalar joined to them,
/// in the statements that change them and the ones that script them.
@Suite("PostgreSQL admin quoting", .timeLimit(.minutes(1)))
struct PGAdminQuotingTests {
    private typealias Server = PGServerReading

    /// What the server's `format` makes of `text` with one argument, `f()`; nil when it holds anything but `%%` and one
    /// `%s`.
    private static func formatted(_ text: [UInt32]) -> String? {
        var result = String.UnicodeScalarView()
        var scalars = text.compactMap(Unicode.Scalar.init)[...]
        var arguments = 0
        while let scalar = scalars.popFirst() {
            guard scalar == "%" else {
                result.append(scalar)
                continue
            }
            switch scalars.popFirst() {
            case "%": result.append("%")
            case "s":
                arguments += 1
                result.append(contentsOf: "f()".unicodeScalars)
            default: return nil
            }
        }
        return arguments == 1 ? String(result) : nil
    }

    @Test("A statement in dollar quotes holds whatever it's given: catches a role's name that ends the quotes and runs the rest", arguments: PGJoiner.all)
    func dollarQuotes(joiner: PGJoiner) throws {
        for text in ["x" + joiner("$grant$") + "; DROP TABLE t; --", joiner("$grant$") + "$grant1$", "a$grant" + joiner("$") + "b", "plain"] {
            let quoted = PGStatementWriting.dollarQuoted(text, tag: "grant")
            let source = PGSource("DO " + quoted)
            #expect(source.tokens.map(\.kind) == [.word, .dollarString] && Server.statements("DO " + quoted) == 1, "\(quoted)")
            let tag = try #require(quoted.unicodeScalars.dropFirst().firstIndex(of: "$"))
            let length = quoted.unicodeScalars.distance(from: quoted.unicodeScalars.startIndex, to: tag) + 1
            #expect(Array(quoted.unicodeScalars.dropFirst(length).dropLast(length)).map(\.value) == Server.scalars(text), "\(quoted)")
        }
    }

    @Test("A grant on a function known by its OID names the role it's for: catches a percent sign a mark joins read as format's, and another role granted", arguments: PGJoiner.all)
    func grants(joiner: PGJoiner) throws {
        for role in ["x" + joiner("%") + "s", "y" + joiner("%") + "1$s", joiner("%"), "z" + joiner("\"") + " WITH GRANT OPTION; --", "q" + joiner("'") + "$grant$"] {
            let sql = try #require(PGRoles.grantSQL(on: .function(database: "shop", oid: 17_000), from: [], to: [PGGrant(grantee: role, privilege: "EXECUTE")]).first)
            let source = PGSource(sql)
            #expect(source.tokens.map(\.kind) == [.word, .dollarString], "\(sql)")
            let body = try #require(source.tokens.last.map(source.text))
            let format = try #require(Server.strings(String(body.unicodeScalars.drop { $0 == "$" }.drop { $0 != "$" }.dropFirst())).first)
            let statement = try #require(Self.formatted(format), "\(sql)")
            #expect(Server.names(statement) == [Server.scalars(role)] && Server.statements(statement) == 1, "\(statement)")
        }
    }

    @Test("A setting's value stays one string, and an odd setting's name one name, in a role's script: catches a value that starts with a mark run as SQL", arguments: PGJoiner.all)
    func settings(joiner: PGJoiner) {
        let value = joiner.after + "v'; DROP TABLE t; --"
        let sql = "ALTER ROLE r SET " + PGDDLWriter.settingAssignment("app.x" + joiner.before + "=" + value)
        #expect(Server.strings(sql) == [Server.scalars(value)] && Server.statements(sql) == 1, "\(sql)")
        let odd = "ALTER ROLE r SET " + PGDDLWriter.settingAssignment("app.x" + joiner("\"") + "; DROP TABLE t; --=v")
        #expect(Server.names(odd) == [Server.scalars("app.x" + joiner("\"") + "; DROP TABLE t; --")] && Server.strings(odd) == [Server.scalars("v")] && Server.statements(odd) == 1, "\(odd)")
        #expect(PGDDLWriter.settingAssignment("work_mem=64MB") == "work_mem TO '64MB'" && PGDDLWriter.settingAssignment("auto_explain.log_min_duration=1s")
            == "auto_explain.log_min_duration TO '1s'" && PGDDLWriter.settingAssignment("DateStyle=ISO, MDY") == "DateStyle TO 'ISO, MDY'")
    }

    @Test("A search path's quoted names are read one at a time, whatever joins their quotes: catches two schemas read as one", arguments: PGJoiner.all)
    func searchPaths(joiner: PGJoiner) {
        let names = ["a" + joiner("\"") + ", b", joiner("") + "c", "d" + joiner("")]
        let list = names.map { "\"" + ScalarText.doubling("\"", in: $0) + "\"" }.joined(separator: ", ") + ", public"
        #expect(PGDDLWriter.splitNameList(list).map(Server.scalars) == (names + ["public"]).map(Server.scalars))
        let sql = "ALTER ROLE r SET " + PGDDLWriter.settingAssignment("search_path=" + list)
        #expect(Server.strings(sql) == (names + ["public"]).map(Server.scalars) && Server.statements(sql) == 1, "\(sql)")
    }

    @Test("Foreign options and storage parameters keep their names and values apart, whatever joins the equals sign: catches a value left out, or run as SQL", arguments: PGJoiner.all)
    func options(joiner: PGJoiner) {
        let value = joiner.after + "v'); DROP TABLE t; --"
        let name = "user" + joiner.before
        let options = "CREATE SERVER s OPTIONS (" + PGDDLWriter.optionList([name + "=" + value, "dbname=x=y", "empty="]) + ")"
        #expect(Server.strings(options) == [value, "x=y", ""].map(Server.scalars) && Server.names(options).first == Server.scalars(name) && Server.statements(options) == 1, "\(options)")
        let storage = "CREATE TABLE t () WITH (" + PGDDLWriter.storageParameters(["a" + joiner.before + "=" + value, "fillfactor=70"]) + ")"
        #expect(Server.strings(storage) == [value, "70"].map(Server.scalars) && Server.statements(storage) == 1, "\(storage)")
    }
}
