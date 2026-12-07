import Foundation
import Testing
@testable import PuggleDBKit

/// A routine's parameters by name: SHOW PROCEDURES lists only their types, so SHOW PARAMETERS
/// (dg/r_SHOW_PARAMETERS.html) names them, with PG_PROC_INFO's names and modes (dg/r_PG_PROC_INFO.html) when Redshift
/// refuses it.
@Suite("Redshift catalog: a routine's parameters by name")
struct RedshiftCatalogParameterTests {
    typealias Canned = RedshiftCatalogCanned

    static let parameterColumns = ["database_name", "schema_name", "procedure_name", "parameter_name", "ordinal_position", "parameter_type", "data_type",
                                   "character_maximum_length", "numeric_precision", "numeric_scale", "remarks"]

    static func parameter(_ name: String, _ position: Int, _ mode: String, _ type: String, _ extra: [String: String] = [:]) -> [String: String] {
        ["database_name": "dev", "schema_name": "public", "procedure_name": "f1", "parameter_name": name, "ordinal_position": String(position),
         "parameter_type": mode, "data_type": type].merging(extra) { _, new in new }
    }

    static func shown(_ parameters: [RedshiftCatalogParameter]) -> [String] {
        parameters.map { "\($0.position) \($0.mode.rawValue) \($0.name ?? "-") \($0.type?.name ?? "-")" }
    }

    @Test("SHOW PARAMETERS names a procedure's parameters in order, each with its mode and its type's length, precision and scale")
    func procedureParameters() async throws {
        let show = "SHOW PARAMETERS OF PROCEDURE dev.public.f1(character varying, numeric, numeric, numeric)"
        let session = Canned.session([show: Canned.show(Self.parameterColumns, [
            Self.parameter("value1", 2, "IN", "numeric", ["numeric_precision": "18", "numeric_scale": "0"]),
            Self.parameter("operation", 1, "IN", "character varying", ["character_maximum_length": "10"]),
            Self.parameter("value2", 3, "IN", "numeric", ["numeric_precision": "18", "numeric_scale": "0"]),
            Self.parameter("result", 4, "INOUT", "numeric", ["numeric_precision": "18", "numeric_scale": "0"]),
            Self.parameter("operation_status", 5, "OUT", "character varying", ["character_maximum_length": "50"]),
            Self.parameter("calculation_time", 6, "OUT", "timestamp without time zone"),
            Self.parameter("is_successful", 7, "OUT", "boolean"),
        ])])
        let routine = RelationalRoutine(database: "dev", schema: "public", name: "f1", kind: .procedure, arguments: "character varying, numeric, numeric, numeric",
                                        result: "numeric, character varying, timestamp without time zone, boolean", language: "plpgsql")
        let listing = try await RedshiftCatalogReader.parameters(of: routine, session: session)
        #expect(Self.shown(listing.items) == [
            "1 IN operation character varying(10)", "2 IN value1 numeric(18,0)", "3 IN value2 numeric(18,0)", "4 INOUT result numeric(18,0)",
            "5 OUT operation_status character varying(50)", "6 OUT calculation_time timestamp without time zone", "7 OUT is_successful boolean",
        ])
        #expect(listing.notes.isEmpty && session.sentSQL == [show])
    }

    @Test("A function's RETURN row is left out, a parameter declared without a name keeps its place, and a length of -1 is none")
    func functionParameters() async throws {
        let show = "SHOW PARAMETERS OF FUNCTION dev.public.f2(integer, character varying)"
        let session = Canned.session([show: Canned.show(Self.parameterColumns, [
            Self.parameter("", 0, "RETURN", "character varying", ["character_maximum_length": "-1"]),
            Self.parameter("", 1, "IN", "integer", ["numeric_precision": "32", "numeric_scale": "0"]),
            Self.parameter("label", 2, "IN", "character varying", ["character_maximum_length": "-1"]),
        ])])
        let routine = RelationalRoutine(database: "dev", schema: "public", name: "f2", kind: .function, arguments: "integer, character varying",
                                        result: "character varying")
        let listing = try await RedshiftCatalogReader.parameters(of: routine, session: session)
        #expect(Self.shown(listing.items) == ["1 IN - integer", "2 IN label character varying"])
    }

    @Test("Names are quoted where Redshift needs them, and SHOW PARAMETERS reads the routine's database from the session's own")
    func quotedNames() async throws {
        let show = #"SHOW PARAMETERS OF PROCEDURE analytics."Sales Ops"."Load"(integer)"#
        let session = Canned.session([show: Canned.show(Self.parameterColumns, [Self.parameter("batch", 1, "IN", "integer")])])
        let routine = RelationalRoutine(database: "analytics", schema: "Sales Ops", name: "Load", kind: .procedure, arguments: "integer")
        let listing = try await RedshiftCatalogReader.parameters(of: routine, session: session)
        #expect(Self.shown(listing.items) == ["1 IN batch integer"])
        #expect(session.sentSQL == [show] && session.calls.map(\.database) == ["dev"])
    }

    @Test("Refused, SHOW PARAMETERS gives way to PG_PROC_INFO in the routine's database: the overload with the routine's input types, its names and modes, OUT ones without a type")
    func catalogFallback() async throws {
        let show = "SHOW PARAMETERS OF PROCEDURE analytics.public.sp_load(integer, character varying)"
        let local = "SELECT p.proargnames AS argument_names, p.proargmodes AS argument_modes, oidvectortypes(p.proargtypes) AS argument_type"
            + " FROM pg_proc_info p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = 'sp_load' AND p.prokind = 'p'"
        let columns = ["argument_names", "argument_modes", "argument_type"]
        let session = Canned.session(byDatabase: [
            "dev": [show: [.message(Canned.error("syntax error at or near \"PARAMETERS\""))]],
            "analytics": [local: Canned.show(columns, [
                ["argument_names": "{batch}", "argument_type": "integer"],
                ["argument_names": #"{batch,note,total,""}"#, "argument_modes": "{i,b,o,o}", "argument_type": "integer, character varying"],
            ])],
        ])
        let routine = RelationalRoutine(database: "analytics", schema: "public", name: "sp_load", kind: .procedure, arguments: "integer, character varying")
        let listing = try await RedshiftCatalogReader.parameters(of: routine, session: session)
        #expect(Self.shown(listing.items) == ["1 IN batch integer", "2 INOUT note character varying", "3 OUT total -", "4 OUT - -"])
        #expect(session.sentSQL == [show, local] && session.calls.map(\.database) == ["dev", "analytics"] && listing.notes.isEmpty)

        let all = RelationalRoutine(database: "analytics", schema: "public", name: "sp_load", kind: .procedure, arguments: "integer")
        let rows = [RedshiftCatalogRow(["argument_names": "{batch}", "argument_type": "integer"]),
                    RedshiftCatalogRow(["argument_type": "integer, character varying"])]
        #expect(Self.shown(RedshiftCatalogReader.catalogParameters(rows, inputTypes: all.arguments)) == ["1 IN batch integer"])
        #expect(RedshiftCatalogReader.catalogParameters(rows, inputTypes: "bigint").isEmpty)
    }

    @Test("A procedure without parameters, or one SHOW PARAMETERS lists none of, gives an empty list after one read; so does PG_PROC_INFO without the overload")
    func emptyLists() async throws {
        let show = "SHOW PARAMETERS OF PROCEDURE dev.public.p()"
        let session = Canned.session([show: Canned.show(Self.parameterColumns, [])])
        let routine = RelationalRoutine(database: "dev", schema: "public", name: "p", kind: .procedure, arguments: "")
        let listing = try await RedshiftCatalogReader.parameters(of: routine, session: session)
        #expect(listing.items.isEmpty && listing.notes.isEmpty && session.sentSQL == [show])

        let refused = "SHOW PARAMETERS OF PROCEDURE dev.public.p(bigint)"
        let local = "SELECT p.proargnames AS argument_names, p.proargmodes AS argument_modes, oidvectortypes(p.proargtypes) AS argument_type"
            + " FROM pg_proc_info p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = 'p' AND p.prokind = 'p'"
        let other = Canned.session([
            refused: [.message(Canned.error("syntax error at or near \"PARAMETERS\""))],
            local: Canned.show(["argument_names", "argument_modes", "argument_type"], [["argument_names": "{n}", "argument_type": "integer"]]),
        ])
        let overload = RelationalRoutine(database: "dev", schema: "public", name: "p", kind: .procedure, arguments: "bigint")
        let none = try await RedshiftCatalogReader.parameters(of: overload, session: other)
        #expect(none.items.isEmpty && other.sentSQL == [refused, local])
    }

    @Test("Refused both ways, it throws SHOW PARAMETERS' refusal; a cancel stops it at SHOW PARAMETERS")
    func refusedOrCancelled() async throws {
        let routine = RelationalRoutine(database: "dev", schema: "public", name: "p", kind: .procedure, arguments: "integer")
        let show = "SHOW PARAMETERS OF PROCEDURE dev.public.p(integer)"
        let refusing = Canned.session([show: [.message(Canned.error("permission denied for procedure p", code: "42501"))]])
        do {
            _ = try await RedshiftCatalogReader.parameters(of: routine, session: refusing)
            Issue.record("a refusal was taken as an answer")
        } catch let error as RelationalStatementError {
            #expect(error.serverMessage.code == "42501")
        }
        #expect(refusing.sentSQL.count == 2 && refusing.sentSQL.first == show)

        let cancelling = Canned.session([show: [.message(Canned.error("Query (1234) cancelled on user's request.", code: "57014"))]])
        do {
            _ = try await RedshiftCatalogReader.parameters(of: routine, session: cancelling)
            Issue.record("a cancel was taken as an answer")
        } catch let error as RelationalStatementError {
            #expect(error.serverMessage.code == "57014")
        }
        #expect(cancelling.sentSQL == [show])
    }
}
