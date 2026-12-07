import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Informational keys, TRUNCATE, schema quotas, DATE_PART and ARRAY at the run's fronts, over the stand-in's
/// PostgreSQL server, through the setup's functions the rewriter sends them to.
extension RedshiftStandInRewriterLiveTests {
    @Test("Keys are informational: a foreign key is made on a parent whose rows break its primary key, a child's row needn't match one, and TRUNCATE empties a parent foreign keys reference, tagged TRUNCATE TABLE; a missing table is Redshift's 42P01 without context")
    func foreignKeysAndTruncate() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let parent = Self.freshTable()
        let child = Self.freshTable()
        let madeParent = try await client.query("CREATE TABLE \(parent) (id int PRIMARY KEY, note varchar(5))")
        #expect(Self.error(madeParent) == nil, "\(Self.error(madeParent)?.message ?? "")")
        let duplicates = try await client.query("INSERT INTO \(parent) VALUES (1, 'a'), (1, 'b')")
        #expect(Self.error(duplicates) == nil, "\(Self.error(duplicates)?.message ?? "")")
        let madeChild = try await client.query("CREATE TABLE \(child) (a int REFERENCES \(parent) (id), b int, FOREIGN KEY (b) REFERENCES \(parent))")
        #expect(madeChild.map(\.kind) == ["C", "Z"] && madeChild.compactMap(\.tag) == ["CREATE TABLE"], "\(Self.error(madeChild)?.message ?? "")")
        let orphan = try await client.query("INSERT INTO \(child) VALUES (999, 1)")
        #expect(Self.error(orphan) == nil, "\(Self.error(orphan)?.message ?? "")")
        #expect(try await Front.row(client, "SELECT count(*) FROM pg_constraint WHERE conrelid = '\(child)'::regclass AND contype = 'f'") == ["2"])

        let truncated = try await client.query("TRUNCATE \(parent)")
        #expect(truncated.map(\.kind) == ["C", "Z"] && truncated.first?.tag == "TRUNCATE TABLE", "\(Self.error(truncated)?.message ?? "")")
        #expect(try await Self.count(client, parent) == "0")
        #expect(try await Self.count(client, child) == "1")
        let missing = try await client.query("TRUNCATE rw_no_such_table")
        #expect(Self.error(missing)?.value("C") == "42P01" && Self.error(missing)?.message == "relation \"rw_no_such_table\" does not exist")
        #expect(Self.error(missing)?.value("W") == nil)
        try await Self.drop(client, [child, parent])
    }

    @Test("CREATE SCHEMA … QUOTA gives the schema its quota in megabytes, which SVV_SCHEMA_QUOTA_STATE shows a superuser; IF NOT EXISTS leaves an existing schema's alone; only a superuser changes it with ALTER SCHEMA … QUOTA, and UNLIMITED takes it away")
    func schemaQuotas() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let admin = try await Front.signedIn(user: "puggle_admin").client
        defer { admin.close() }
        let schema = "rw_quota_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        let state = "SELECT trim(schema_name), quota FROM svv_schema_quota_state WHERE schema_name = '\(schema)'"
        let made = try await admin.query("CREATE SCHEMA \(schema) QUOTA 2 GB")
        #expect(made.map(\.kind) == ["C", "Z"] && made.compactMap(\.tag) == ["CREATE SCHEMA"], "\(Self.error(made)?.message ?? "")")
        #expect(try await Front.rows(admin, state) == [[schema, "2048"]])
        let again = try await admin.query("CREATE SCHEMA IF NOT EXISTS \(schema) QUOTA 5 GB")
        #expect(Self.error(again) == nil, "\(Self.error(again)?.message ?? "")")
        #expect(try await Front.rows(admin, state) == [[schema, "2048"]])

        let refused = try await client.query("ALTER SCHEMA \(schema) QUOTA 300 MB")
        #expect(Self.error(refused)?.value("C") == "42501" && Self.error(refused)?.message == "must be superuser to change the quota of schema \(schema)")
        let changed = try await admin.query("ALTER SCHEMA \(schema) QUOTA 300 MB")
        #expect(changed.map(\.kind) == ["C", "Z"] && changed.compactMap(\.tag) == ["ALTER SCHEMA"], "\(Self.error(changed)?.message ?? "")")
        #expect(try await Front.rows(admin, state) == [[schema, "300"]])
        _ = try await admin.query("ALTER SCHEMA \(schema) QUOTA UNLIMITED")
        #expect(try await Front.rows(admin, state).isEmpty)
        _ = try await admin.query("DROP SCHEMA \(schema) CASCADE")
    }

    @Test("DATE_PART gives its value in a column named pgdate_part, and ARRAY makes a SUPER array of values of any type in a column named array")
    func datePartAndArray() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let messages = try await client.query("SELECT DATE_PART(minute, timestamp '2023-01-04 04:05:06.789'), ARRAY(1, 'a', NULL), ARRAY()")
        #expect(Self.error(messages) == nil, "\(Self.error(messages)?.message ?? "")")
        #expect(try Self.columns(messages).map(\.name) == ["pgdate_part", "array", "array"])
        #expect(messages.compactMap(\.values) == [["5", "[1,\"a\",null]", "[]"]])
    }
}
