import Foundation
import Testing
@testable import PuggleDBKit

/// Values against a real server (`PUGGLEDB_LIVE_PG_URI`): what `PGValues.problem` refuses the server refuses too, and
/// `PGValues.compare` puts values in the order `ORDER BY` does.
@Suite("Live: PostgreSQL values", .enabled(if: PGLive.isAvailable), .inPGTurns, .timeLimit(.minutes(3)))
struct PGValuesLiveTests {
    /// Text typed into a cell of each type, accepted and not (some only by newer servers).
    static let inputs: [(type: String, values: [String])] = [
        ("integer", ["42", " 42 ", "+42", "-2147483648", "2147483648", "1_000", "0x1F", "0o17", "0b101", "1__0", "_1", "0x", "12a", "", "-", "4.0", "1e3"]),
        ("smallint", ["32767", "32768", "-32769"]),
        ("bigint", ["9223372036854775807", "9223372036854775808", "-9223372036854775808"]),
        ("numeric", ["NaN", "Infinity", "-inf", "1e5", ".5", "5.", "1_000.5", "0x1F", "1.2.3", "1e", ".", "abc"]),
        ("numeric(5,2)", ["999.994", "999.995", "1000", "-999.99", "NaN", "Infinity"]),
        ("double precision", ["5.", ".5", "0x1p3", "1e-310", "1e-400", "1e400", "inf", "nan", "1_000.5", "abc", " 1.5 "]),
        ("real", ["1e-50", "1e39", "1e38", "1e-40"]),
        ("money", ["$1,234.56", "-$1,234.56", "(1,234.56)", "1234", "", "abc", "12a"]),
        ("boolean", [" TRUE ", "tr", "of", "o", "on", "Y", "1", "01", "yes!", "maybe", ""]),
        ("uuid", ["A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11", "{a0eebc99-9c0b4ef8-bb6d6bb9-bd380a11}", "a0ee-bc99-9c0b-4ef8-bb6d-6bb9-bd38-0a11",
                  " a0eebc999c0b4ef8bb6d6bb9bd380a11", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a1", "nope"]),
        ("character varying(3)", ["abc  ", "abcd", "äöü", "a  b"]),
        ("character(3)", ["ab   ", "abcd "]),
        ("bit(4)", ["1010", "101", "x1", "XA", "b1010", "10a0"]),
        ("bit varying(4)", ["", "10101", "11"]),
        ("bytea", ["\\x0102", "\\x01 02", "\\x010", "\\x0g", "\\X0102", "abc\\\\def", "abc\\001", "abc\\8", "abc\\", "abc\\400", " \\x01"]),
        ("json", ["{\"a\":1}", " [1, 2] ", "\"\\u0000\"", "\"\\ud800\"", "1e400", "{a:1}", "01", "1.", "NaN", "", "[1,]", "\"tab\tin\"", "\u{00A0}1"]),
        ("jsonb", ["\"\\u0000\"", "\"\\ud800\"", "\"\\ud83d\\udc36\"", "{\"b\": 2, \"a\": [1, 2.50]}"]),
        ("date", ["2024-02-29", "2026-2-3", "20260203", "January 8, 1999", "today", "epoch", "J2451187", "0005-02-29 BC", "2026-02-30", "2026-13-01",
                  "1900-02-29", "0000-01-01", "0004-02-29 BC", "blah", "allballs", "infinity"]),
        ("time without time zone", ["24:00:00", "23:59:60", "10:00 PM", "allballs", "1:2", "10:00:00.1234567", "24:00:01", "23:60:00", "25:00",
                                    "23:59:60.5", "noon-ish"]),
        ("timestamp with time zone", ["2026-01-01 10:00 Europe/Paris", "2026-01-01T10:00:00Z", "2026-01-01 24:00:00", "tomorrow", "2026-02-30 10:00",
                                      "2026-01-01 25:00", "yesterday-ish"]),
        ("interval", ["1 day", "P1D", "@ 1 day ago", "1:2:3", "1", "", "abc", "-"]),
        ("inet", ["10.1.2.3/24", "::ffff:1.2.3.4", "01.02.03.04", "10", "10.1", "10.1.2.3/33", "::1/129", "1.2.3.256", " 10.1.2.3 ", "fe80::1%en0"]),
        ("cidr", ["10/8", "10.1/16", "10.1.2.3", "192.168", "2001:db8::/32", "10.1.2.3/8", "2001:db8::1/32", "10.1.2.0/24 "]),
        ("macaddr", ["08:00:2b:01:02:03", "0800.2b01.0203", "8:0:2b:1:2:3", " 08:00:2b:01:02:03 ", "not a mac"]),
        ("integer[]", ["{1, 2 ,NULL}", "{{1,2},{3,4}}", "{1,x}", "{1,2", "1,2"]),
        ("character varying(2)[]", ["{ab,a}", "{ab,abc}"]),
    ]

    @Test("What a cell check refuses, the server refuses too")
    func problemsAgreeWithTheServer() async throws {
        try await PGLive.withScratchDatabase { session, database in
            for (index, input) in Self.inputs.enumerated() {
                _ = try await session.execute("CREATE TABLE probe_\(index) (value \(input.type))", in: database)
                let typeOID = try await session.query("SELECT atttypid::text, format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'probe_\(index)'::regclass AND attname = 'value'",
                                                      in: database).rows[0]
                let oid = UInt32(typeOID[0] ?? "") ?? 0
                var type = PGType.builtin(oid) ?? PGType(oid: oid, name: "", category: .other)
                type.name = typeOID[1] ?? ""
                var acceptedCount = 0
                for value in input.values {
                    let problem = PGValues.problem(with: value, for: type)
                    var accepted = true
                    do {
                        _ = try await session.execute("INSERT INTO probe_\(index) (value) VALUES ($1)", parameters: [value], in: database)
                    } catch {
                        accepted = false
                    }
                    if accepted {
                        acceptedCount += 1
                        #expect(problem == nil, "\(input.type) “\(value)”: the server took it, but the check says \(problem ?? "")")
                    }
                }
                #expect(acceptedCount > 0, "\(input.type)")
            }
        }
    }

    /// Values in random order, to be sorted both ways.
    static let orders: [(type: String, values: [String])] = [
        ("numeric", ["10", "9", "-1.5", "NaN", "Infinity", "-Infinity", "0", "-0.0001", "123456789012345678901234567890.5", "1.50", "1.5"]),
        ("bigint", ["9223372036854775807", "-9223372036854775808", "2", "10", "-3"]),
        ("double precision", ["NaN", "1e20", "-Infinity", "2.5", "-0", "Infinity", "1.5e-07", "0"]),
        ("real", ["3.5", "-1", "NaN", "1e10"]),
        ("money", ["1234.56", "-5", "99.99", "0"]),
        ("boolean", ["t", "f", "t"]),
        ("text", ["b", "B", "é", "z", "a", "Z", "", "aa", "🐶"]),
        ("date", ["2026-11-28", "infinity", "0044-03-15 BC", "0001-01-01", "-infinity", "10000-01-01", "0001-12-31 BC"]),
        ("timestamp without time zone", ["2026-01-01 00:00:00", "2025-12-31 23:59:59.999999", "infinity", "-infinity", "0044-03-15 10:00:00 BC"]),
        ("timestamp with time zone", ["2026-11-28 10:00:00+05:30", "2026-11-28 05:00:00+00", "2026-11-28 04:30:00+00", "2026-07-01 12:00:00-04",
                                      "2026-03-08 06:59:59+00", "2026-03-08 07:00:01+00", "0044-03-15 10:00:00+00 BC", "infinity", "1850-01-01 00:00:00+00"]),
        ("time without time zone", ["24:00:00", "09:00:00", "23:59:59.5", "10:00:00", "00:00:00"]),
        ("time with time zone", ["10:00:00+02", "09:00:00+00", "10:00:00+01", "23:00:00-05", "00:30:00+00"]),
        ("interval", ["1 mon", "30 days", "1 year", "11 mons 29 days", "-1 days +02:03:00", "-21:57:00", "00:00:00", "100:00:00", "1 day", "24:00:00"]),
        ("uuid", ["ffffffff-0000-4000-8000-000000000000", "0a000000-0000-4000-8000-000000000000", "0A000000-0000-4000-8000-000000000001"]),
        ("inet", ["10.0.0.2", "::1", "10.0.0.0/8", "9.255.255.255", "10.0.0.1", "10.0.0.1/16", "2001:db8::/32"]),
        ("integer[]", ["{10}", "{2}", "{2,1}", "{1,NULL}", "{1,5}", "{}", "{NULL}"]),
        ("int4range", ["[5,10)", "empty", "(,3)", "[1,3)", "[1,)", "[1,2)"]),
        ("tstzrange", ["[2026-01-01 00:00:00+02,)", "[2025-12-31 23:00:00+00,)", "(,2026-01-01 00:00:00+00)"]),
        ("bit varying", ["101", "1", "100", "0", "1011"]),
    ]

    @Test("Values sort the way ORDER BY sorts them, equal where the server finds them equal, in a time zone with daylight saving time")
    func ordersAgreeWithTheServer() async throws {
        try await PGLive.withScratchDatabase { session, database in
            let connection = try await session.openConnection(to: database)
            _ = try await connection.execute("SET TimeZone = 'America/New_York'")
            _ = try await connection.execute("CREATE TYPE mood AS ENUM ('sad', 'ok', 'happy')")
            // numeric has infinities from PostgreSQL 14.
            let hasInfiniteNumerics = session.serverVersion.number >= 140_000
            for (type, all) in Self.orders + [("mood", ["happy", "sad", "ok", "sad"])] {
                let values = type == "numeric" && !hasInfiniteNumerics ? all.filter { !$0.hasSuffix("Infinity") } : all
                let list = "{" + values.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\\\"") + "\"" }.joined(separator: ",") + "}"
                let collate = type == "text" ? " COLLATE \"C\"" : ""
                // Each value as the server orders them, and whether it's less than the next one.
                let result = try await connection.query("""
                    SELECT x AS v, pg_typeof(x)::oid::text AS oid, (x\(collate) < (lead(x) OVER w)\(collate)) AS less
                    FROM (SELECT s.v::\(type) AS x FROM unnest($1::text[]) AS s(v)) AS t
                    WINDOW w AS (ORDER BY x\(collate) NULLS LAST)
                    ORDER BY x\(collate) NULLS LAST
                    """, parameters: [list])
                #expect(result.rows.count == values.count, "\(type)")
                let oid = UInt32(result.rows.first?[1] ?? "") ?? 0
                var pgType = PGType.builtin(oid) ?? PGType(oid: oid, name: type, category: .other)
                if type == "mood" { pgType = PGType(oid: oid, name: "mood", category: .enumeration, enumLabels: ["sad", "ok", "happy"]) }
                for (row, next) in zip(result.rows, result.rows.dropFirst()) {
                    let expected: ComparisonResult = row[2] == "t" ? .orderedAscending : .orderedSame
                    #expect(PGValues.compare(row[0], next[0], type: pgType) == expected, "\(type): \(row[0] ?? "NULL") then \(next[0] ?? "NULL")")
                }
            }
            await connection.close()
        }
    }
}
