import Foundation
import Testing
@testable import PuggleDBKit

/// What can be granted on an object, what is, and the GRANT and REVOKE statements that change it.
@Suite("PostgreSQL privileges")
struct PGPrivilegesTests {
    private static let orders = PGRelationRef(database: "shop", schema: "public", name: "orders")
    private static let aclColumns = ["privilege_type", "is_grantable", "grantee", "grantor"]

    // MARK: What can be granted

    @Test("Each kind's privileges, in the order GRANT lists them; a relation is a table on the newest servers, and other kinds have none")
    func privileges() {
        #expect(PGRoles.privileges(for: .relation(Self.orders)) == ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "MAINTAIN"])
        #expect(PGRoles.privileges(for: .schema(database: "shop", name: "sales")) == ["CREATE", "USAGE"])
        #expect(PGRoles.privileges(for: .database("shop")) == ["CREATE", "CONNECT", "TEMPORARY"])
        #expect(PGRoles.privileges(for: .function(database: "shop", oid: 16_400)) == ["EXECUTE"])
        #expect(PGRoles.privileges(for: .type(database: "shop", oid: 16_401)) == ["USAGE"])
        for object: PGObjectRef in [.index(Self.orders, name: "orders_pkey"), .trigger(Self.orders, name: "audit"), .constraint(Self.orders, name: "orders_pkey"),
                                    .role("ann"), .extensionNamed(database: "shop", name: "pg_trgm")] {
            #expect(PGRoles.privileges(for: object).isEmpty)
        }
    }

    @Test("A server's own: MAINTAIN from PostgreSQL 17, and a sequence's USAGE, SELECT and UPDATE")
    func privilegesByVersion() {
        let sixteen = PGServerVersion(number: 160_004, text: "16.4")
        let seventeen = PGServerVersion(number: 170_000, text: "17.0")
        let table = PGObjectRef.relation(Self.orders)
        #expect(PGRoles.privileges(for: table, kind: .table, version: sixteen) == ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER"])
        #expect(PGRoles.privileges(for: table, kind: .materializedView, version: seventeen).last == "MAINTAIN")
        #expect(PGRoles.privileges(for: table, kind: nil, version: seventeen).last == "MAINTAIN")
        #expect(PGRoles.privileges(for: table, kind: .sequence, version: seventeen) == ["USAGE", "SELECT", "UPDATE"])
        #expect(PGRoles.privileges(for: .database("shop"), kind: nil, version: sixteen) == ["CREATE", "CONNECT", "TEMPORARY"])
    }

    // MARK: What is granted

    @Test("A table's grants come from its ACL by schema and name in its database: one per role and privilege, PUBLIC first, then roles in name order")
    func tableGrants() async throws {
        let session = FakePostgresSession(profile: PostgresProfile(name: "Fake", database: "postgres"), respond: { _, _, _ in
            [.rows(["kind"] + Self.aclColumns, [
                ["r", "INSERT", "f", "owner", "owner"],
                ["r", "SELECT", "f", "owner", "owner"],
                ["r", "SELECT", "t", "Zed", "owner"],
                ["r", "SELECT", "f", "Zed", "ann"],
                ["r", "UPDATE", "f", "Zed", "ann"],
                ["r", "SELECT", "f", "PUBLIC", "owner"],
                ["r", "MAINTAIN", "f", "ann", "owner"],
            ])]
        })
        let grants = try await PGRoles.grants(on: .relation(Self.orders), session: session)
        #expect(grants == [
            PGGrant(grantee: "PUBLIC", privilege: "SELECT", grantor: "owner"),
            PGGrant(grantee: "ann", privilege: "MAINTAIN", grantor: "owner"),
            PGGrant(grantee: "owner", privilege: "SELECT", grantor: "owner"),
            PGGrant(grantee: "owner", privilege: "INSERT", grantor: "owner"),
            PGGrant(grantee: "Zed", privilege: "SELECT", isGrantable: true, grantor: "owner, ann"),
            PGGrant(grantee: "Zed", privilege: "UPDATE", grantor: "ann"),
        ])
        let ran = try #require(session.executed.first)
        #expect(ran.parameters == ["public", "orders"])
        #expect(ran.database == "shop")
        #expect(ran.sql.contains("pg_catalog.aclexplode(COALESCE(c.relacl,"))
        #expect(ran.sql.contains("CASE WHEN c.relkind = 'S' THEN 's' ELSE 'r' END"))
    }

    @Test("A sequence's grants are in a sequence's order")
    func sequenceGrants() async throws {
        let session = FakePostgresSession(respond: { _, _, _ in
            [.rows(["kind"] + Self.aclColumns, [["S", "UPDATE", "f", "owner", "owner"], ["S", "SELECT", "f", "owner", "owner"], ["S", "USAGE", "f", "owner", "owner"]])]
        })
        let grants = try await PGRoles.grants(on: .relation(PGRelationRef(database: "shop", schema: "public", name: "orders_id_seq")), session: session)
        #expect(grants.map(\.privilege) == ["USAGE", "SELECT", "UPDATE"])
    }

    @Test("Schemas, functions and types are looked up in their database, databases in the session's first; other kinds ask nothing")
    func otherGrants() async throws {
        let session = FakePostgresSession(profile: PostgresProfile(name: "Fake", database: "postgres"), respond: { sql, _, _ in
            if sql.contains("pg_catalog.pg_database d") {
                return [.rows(Self.aclColumns, [["CONNECT", "f", "PUBLIC", "owner"], ["TEMPORARY", "f", "PUBLIC", "owner"], ["CREATE", "f", "owner", "owner"]])]
            }
            return [.rows(Self.aclColumns, [])]
        })
        let database = try await PGRoles.grants(on: .database("shop"), session: session)
        #expect(database.map(\.id.text) == ["PUBLIC/CONNECT", "PUBLIC/TEMPORARY", "owner/CREATE"])
        _ = try await PGRoles.grants(on: .schema(database: "shop", name: "Sales"), session: session)
        _ = try await PGRoles.grants(on: .function(database: "shop", oid: 16_400), session: session)
        _ = try await PGRoles.grants(on: .type(database: "shop", oid: 16_401), session: session)
        for object: PGObjectRef in [.index(Self.orders, name: "orders_pkey"), .role("ann"), .extensionNamed(database: "shop", name: "pg_trgm")] {
            #expect(try await PGRoles.grants(on: object, session: session).isEmpty)
        }
        let ran = session.executed
        #expect(ran.map(\.database) == ["postgres", "shop", "shop", "shop"])
        #expect(ran.map(\.parameters) == [["shop"], ["Sales"], ["16400"], ["16401"]])
        #expect(ran[0].sql.contains("pg_catalog.acldefault('d', d.datdba)"))
        #expect(ran[1].sql.contains("pg_catalog.acldefault('n', n.nspowner)"))
        #expect(ran[2].sql.contains("pg_catalog.acldefault('f', p.proowner)"))
        #expect(ran[3].sql.contains("pg_catalog.acldefault('T', t.typowner)"))
    }

    @Test("A grant without a grantee is a reply PuggleDB can't read")
    func unreadableGrant() async {
        let session = FakePostgresSession(respond: { _, _, _ in [.rows(Self.aclColumns, [["SELECT", "f", nil, "owner"]])] })
        await #expect(throws: DatabaseError.invalidReply(InvalidReplyError(field: "grantee"))) {
            _ = try await PGRoles.grants(on: .schema(database: "shop", name: "sales"), session: session)
        }
    }

    // MARK: Changing them

    @Test("No change is no statements")
    func unchanged() {
        let grants = [PGGrant(grantee: "ann", privilege: "SELECT"), PGGrant(grantee: "PUBLIC", privilege: "SELECT")]
        #expect(PGRoles.grantSQL(on: .relation(Self.orders), from: grants, to: grants.reversed()).isEmpty)
        #expect(PGRoles.grantSQL(on: .relation(Self.orders), from: [], to: []).isEmpty)
    }

    @Test("REVOKEs come before GRANTs; grant options are taken back alone or given in statements of their own; PUBLIC first, names quoted")
    func changes() {
        let old = [
            PGGrant(grantee: "ann", privilege: "SELECT", isGrantable: true),
            PGGrant(grantee: "ann", privilege: "UPDATE"),
            PGGrant(grantee: "ann", privilege: "DELETE"),
            PGGrant(grantee: "PUBLIC", privilege: "SELECT"),
            PGGrant(grantee: "Bo Lee", privilege: "INSERT"),
        ]
        let new = [
            PGGrant(grantee: "ann", privilege: "SELECT"),
            PGGrant(grantee: "ann", privilege: "INSERT"),
            PGGrant(grantee: "ann", privilege: "TRUNCATE", isGrantable: true),
            PGGrant(grantee: "PUBLIC", privilege: "SELECT"),
            PGGrant(grantee: "PUBLIC", privilege: "REFERENCES"),
            PGGrant(grantee: "Bo Lee", privilege: "INSERT", isGrantable: true),
        ]
        #expect(PGRoles.grantSQL(on: .relation(Self.orders), from: old, to: new) == [
            "REVOKE UPDATE, DELETE ON public.orders FROM ann",
            "REVOKE GRANT OPTION FOR SELECT ON public.orders FROM ann",
            "GRANT REFERENCES ON public.orders TO PUBLIC",
            "GRANT INSERT ON public.orders TO ann",
            "GRANT TRUNCATE ON public.orders TO ann WITH GRANT OPTION",
            "GRANT INSERT ON public.orders TO \"Bo Lee\" WITH GRANT OPTION",
        ])
    }

    @Test("Two roles whose names differ only in how an accent is written keep their own grants, and a change to one writes statements for it alone: catches the two merged into one role, or the other's grants revoked with it")
    func accentTwinRoles() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let session = FakePostgresSession(profile: PostgresProfile(name: "Fake", database: "postgres"), respond: { _, _, _ in
            [.rows(["kind"] + Self.aclColumns, [
                ["r", "SELECT", "f", composed, "owner"],
                ["r", "UPDATE", "t", decomposed, "owner"],
                ["r", "UPDATE", "f", decomposed, "ann"],
            ])]
        })
        let grants = try await PGRoles.grants(on: .relation(Self.orders), session: session)
        func held(by role: String, in list: [PGGrant]) -> [PGGrant] { list.filter { ScalarName.same($0.grantee, role) } }
        #expect(grants.count == 2)
        #expect(held(by: composed, in: grants).map(\.privilege) == ["SELECT"] && held(by: composed, in: grants).first?.isGrantable == false)
        #expect(held(by: decomposed, in: grants).map(\.privilege) == ["UPDATE"] && held(by: decomposed, in: grants).first?.isGrantable == true)
        #expect(held(by: decomposed, in: grants).first?.grantor == "owner, ann")
        // One taken off the grid: only its grant is revoked.
        let statements = PGRoles.grantSQL(on: .relation(Self.orders), from: grants, to: held(by: decomposed, in: grants))
        #expect(EquivalentNames.bytes(statements) == EquivalentNames.bytes(["REVOKE SELECT ON public.orders FROM " + PostgresSQL.quoteIdentifier(composed)]))
        // One given another privilege: a GRANT to it alone.
        let added = grants + [PGGrant(grantee: composed, privilege: "INSERT")]
        #expect(EquivalentNames.bytes(PGRoles.grantSQL(on: .relation(Self.orders), from: grants, to: added))
            == EquivalentNames.bytes(["GRANT INSERT ON public.orders TO " + PostgresSQL.quoteIdentifier(composed)]))
        #expect(PGRoles.grantSQL(on: .relation(Self.orders), from: grants, to: grants.reversed()).isEmpty)
    }

    @Test("Schemas, databases and relations are named; a privilege granted twice in the list is held once, grantable if either is")
    func namedObjects() {
        let grants = [PGGrant(grantee: "ann", privilege: "usage"), PGGrant(grantee: "ann", privilege: "USAGE", isGrantable: true)]
        #expect(PGRoles.grantSQL(on: .schema(database: "shop", name: "Sales"), from: [], to: grants) == [
            "GRANT USAGE ON SCHEMA \"Sales\" TO ann WITH GRANT OPTION",
        ])
        #expect(PGRoles.grantSQL(on: .database("shop"), from: [PGGrant(grantee: "PUBLIC", privilege: "TEMPORARY")],
                                 to: [PGGrant(grantee: "PUBLIC", privilege: "CONNECT")]) == [
            "REVOKE TEMPORARY ON DATABASE shop FROM PUBLIC",
            "GRANT CONNECT ON DATABASE shop TO PUBLIC",
        ])
        let sequence = PGRelationRef(database: "shop", schema: "Billing", name: "invoice numbers")
        #expect(PGRoles.grantSQL(on: .relation(sequence), from: [], to: [PGGrant(grantee: "ann", privilege: "USAGE"), PGGrant(grantee: "ann", privilege: "SELECT")]) == [
            "GRANT SELECT, USAGE ON \"Billing\".\"invoice numbers\" TO ann",
        ])
    }

    @Test("Functions and types, known by OID, get DO blocks that have the server name them, with % doubled for format and quotes doubled for the literal")
    func objectsByOID() {
        let statements = PGRoles.grantSQL(on: .function(database: "shop", oid: 16_400), from: [PGGrant(grantee: "PUBLIC", privilege: "EXECUTE")],
                                          to: [PGGrant(grantee: "o'brien 100%", privilege: "EXECUTE", isGrantable: true)])
        #expect(statements == [
            "DO $grant$BEGIN EXECUTE pg_catalog.format('REVOKE EXECUTE ON ROUTINE %s FROM PUBLIC', 16400::pg_catalog.regprocedure); END$grant$",
            "DO $grant$BEGIN EXECUTE pg_catalog.format('GRANT EXECUTE ON ROUTINE %s TO \"o''brien 100%%\" WITH GRANT OPTION', 16400::pg_catalog.regprocedure); END$grant$",
        ])
        #expect(PGRoles.grantSQL(on: .type(database: "shop", oid: 16_401), from: [], to: [PGGrant(grantee: "ann", privilege: "USAGE")]) == [
            "DO $grant$BEGIN EXECUTE pg_catalog.format('GRANT USAGE ON TYPE %s TO ann', 16401::pg_catalog.regtype); END$grant$",
        ])
        // A role whose name holds the dollar quote's tag gets another.
        #expect(PGRoles.grantSQL(on: .type(database: "shop", oid: 7), from: [], to: [PGGrant(grantee: "a$grant$b", privilege: "USAGE")]) == [
            "DO $grant1$BEGIN EXECUTE pg_catalog.format('GRANT USAGE ON TYPE %s TO a$grant$b', 7::pg_catalog.regtype); END$grant1$",
        ])
    }

    @Test("A function by its signature: FUNCTION, PROCEDURE for procedures, and by OID for an ordered-set aggregate, whose arguments GRANT can't take")
    func functionsBySignature() {
        let total = PGFunction(schema: "Sales", name: "total", oid: 16_400, kind: .function, arguments: "customer_id integer, since date",
                               result: "integer", language: "sql")
        let grant = [PGGrant(grantee: "ann", privilege: "EXECUTE")]
        #expect(PGRoles.grantSQL(on: total, from: [], to: grant) == [
            "GRANT EXECUTE ON FUNCTION \"Sales\".total(customer_id integer, since date) TO ann",
        ])
        var close = total
        close.name = "close_month"
        close.kind = .procedure
        close.arguments = "INOUT x integer"
        #expect(PGRoles.grantSQL(on: close, from: grant, to: []) == ["REVOKE EXECUTE ON PROCEDURE \"Sales\".close_month(INOUT x integer) FROM ann"])
        let median = PGFunction(schema: "public", name: "median", oid: 16_500, kind: .aggregate, arguments: "double precision ORDER BY anyelement",
                                result: "anyelement", language: "internal")
        #expect(PGRoles.grantSQL(on: median, from: [], to: grant) == [
            "DO $grant$BEGIN EXECUTE pg_catalog.format('GRANT EXECUTE ON ROUTINE %s TO ann', 16500::pg_catalog.regprocedure); END$grant$",
        ])
    }

    @Test("Kinds without privileges have no statements")
    func noPrivileges() {
        let grant = [PGGrant(grantee: "ann", privilege: "SELECT")]
        for object: PGObjectRef in [.index(Self.orders, name: "orders_pkey"), .trigger(Self.orders, name: "audit"), .constraint(Self.orders, name: "c"),
                                    .role("ann"), .extensionNamed(database: "shop", name: "pg_trgm")] {
            #expect(PGRoles.grantSQL(on: object, from: [], to: grant).isEmpty)
        }
    }
}
