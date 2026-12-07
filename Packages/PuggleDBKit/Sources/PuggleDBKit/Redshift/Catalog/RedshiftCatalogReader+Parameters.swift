import Foundation

/// One of a procedure's or function's parameters, as Redshift's catalog declares it.
public struct RedshiftCatalogParameter: Hashable, Sendable {
    /// How a value passes: an IN one goes to the routine, an OUT one comes back in the CALL's row, an INOUT one both.
    public enum Mode: String, Hashable, Sendable {
        case `in` = "IN"
        case out = "OUT"
        case inOut = "INOUT"
    }

    /// Its name; nil for one declared without a name, which the routine's body reads by its place (`$1`).
    public var name: String?
    public var mode: Mode
    /// Its type, with the length, precision and scale SHOW PARAMETERS gives; nil when the catalog doesn't say (an OUT
    /// parameter read from PG_PROC_INFO).
    public var type: RelationalColumnType?
    /// Its place among all of the routine's parameters, from 1, OUT ones counted, as `$1`, `$2`… number them.
    public var position: Int

    public init(name: String?, mode: Mode, type: RelationalColumnType?, position: Int) {
        self.name = name
        self.mode = mode
        self.type = type
        self.position = position
    }
}

extension RedshiftCatalogReader {
    /// A procedure's or function's parameters in order, each with its name and mode, for naming what a CALL passes.
    ///
    /// SHOW PARAMETERS OF PROCEDURE (or FUNCTION) on the session's own database, which reads every database
    /// (dg/r_SHOW_PARAMETERS.html); when Redshift refuses it, PG_PROC_INFO's names and modes in the routine's database
    /// (dg/r_PG_PROC_INFO.html), whose OUT parameters have no type there. A function's result (SHOW PARAMETERS' RETURN
    /// row) is left out. The routine's `arguments` are its input types as SHOW PROCEDURES and SHOW FUNCTIONS list them,
    /// which tell an overloaded routine apart. SHOW PROCEDURES itself lists only types, so the names come from here.
    ///
    /// Each read is a query a Serverless workgroup bills, so this is read only when someone asks for the parameters
    /// (Execute Procedure…), never with the routine's listing.
    public static func parameters(of routine: RelationalRoutine, session: any RelationalSession) async throws
        -> RedshiftCatalogListing<RedshiftCatalogParameter> {
        let sql = RedshiftCatalogSQL(session: session)
        let isProcedure = routine.kind == .procedure
        let show = RedshiftCatalogRead("SHOW PARAMETERS OF " + (isProcedure ? "PROCEDURE " : "FUNCTION ") + sql.names(routine.database, routine.schema, routine.name)
            + "(" + routine.arguments + ")", source: "SHOW PARAMETERS")
        let local = RedshiftCatalogRead(RedshiftCatalogStatements.routineParameters(schema: routine.schema, name: routine.name, procedure: isProcedure, sql: sql),
                                        source: "PG_PROC_INFO")
        let listing = try await firstListing([show], inDatabase: routine.database, last: local, session: session)
        let parameters = listing.index == 0 ? shownParameters(listing.answer.rows) : catalogParameters(listing.answer.rows, inputTypes: routine.arguments)
        return RedshiftCatalogListing(items: parameters, notes: listing.notes)
    }

    /// SHOW PARAMETERS' rows by `ordinal_position`, without a function's RETURN row (position 0).
    static func shownParameters(_ rows: [RedshiftCatalogRow]) -> [RedshiftCatalogParameter] {
        rows.enumerated().compactMap { index, row -> RedshiftCatalogParameter? in
            let mode: RedshiftCatalogParameter.Mode
            switch (row.text("parameter_type") ?? "IN").uppercased() {
            case "IN": mode = .in
            case "OUT": mode = .out
            case "INOUT": mode = .inOut
            default: return nil
            }
            let type = row.text("data_type").map {
                RedshiftCatalogTypes.type(name: $0, length: row.int("character_maximum_length"), precision: row.int("numeric_precision"),
                                          scale: row.int("numeric_scale"))
            }
            let name = row.name("parameter_name")
            return RedshiftCatalogParameter(name: name.isEmpty ? nil : name, mode: mode, type: type, position: row.int("ordinal_position") ?? index + 1)
        }.sorted { $0.position < $1.position }
    }

    /// The parameters of the PG_PROC_INFO row whose input types are `inputTypes` (overloads have other ones): its
    /// names, its modes (`i`, `o`, `b`; none when every parameter is IN), and its input types in order for the IN and
    /// INOUT ones. None when no row has those input types.
    static func catalogParameters(_ rows: [RedshiftCatalogRow], inputTypes: String) -> [RedshiftCatalogParameter] {
        func spelled(_ types: String) -> [String] {
            RedshiftDDLText.splitTopLevel(types).map { $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        }
        let wanted = spelled(inputTypes)
        guard let row = rows.first(where: { spelled($0.text("argument_type") ?? "") == wanted }) else { return [] }
        let types = RedshiftDDLText.splitTopLevel(row.text("argument_type") ?? "")
        let names = row.text("argument_names").flatMap { PGValues.arrayElements($0) } ?? []
        let modes = row.text("argument_modes").flatMap { PGValues.arrayElements($0) }?.map { $0 ?? "i" } ?? Array(repeating: "i", count: types.count)
        var inputs = types.makeIterator()
        return modes.enumerated().map { index, code in
            let mode: RedshiftCatalogParameter.Mode = switch code {
            case "o", "t": .out
            case "b": .inOut
            default: .in
            }
            let name = index < names.count ? names[index] : nil
            let type = mode == .out ? nil : inputs.next().map { RedshiftCatalogTypes.type(name: $0) }
            return RedshiftCatalogParameter(name: name?.isEmpty == false ? name : nil, mode: mode, type: type, position: index + 1)
        }
    }
}
