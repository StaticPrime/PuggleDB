import Foundation
import PuggleDBKit

extension RelationalTransferChoices {
    /// Amazon Redshift's: the types a new table's columns can be given, no server versions, `public` for a new table's
    /// schema, the catalog's objects for Generate Scripts, how an import sends its rows, the shared runner for Run SQL
    /// File… (one statement at a time), and IDENTITY.
    static let redshift = RelationalTransferChoices(
        columnTypes: ["bigint", "integer", "smallint", "decimal(18,2)", "double precision", "real", "boolean", "date", "timestamp", "timestamptz",
                      "time", "varchar(256)", "varchar(65535)", "char(1)", "super", "varbyte"],
        serverVersions: [], defaultSchema: "public", serverDatabase: "", importSupport: RedshiftTableImportSupport(),
        transactionNote: "Without one transaction, each statement is kept as it runs. In one, any error ends it; VACUUM, CREATE DATABASE, "
            + "CREATE EXTERNAL TABLE, ALTER TABLE APPEND and ALTER COLUMN … TYPE can’t run inside it, and TRUNCATE commits it, with what came before, "
            + "so a file with any of them, or with a BEGIN or COMMIT of its own, is refused before anything runs.",
        copyNote: "Each table is made with its columns, defaults, IDENTITY and keys (which Redshift records but doesn’t enforce). Within one "
            + "cluster or workgroup, rows go from table to table in one INSERT … SELECT inside Redshift, which reads another database’s tables on "
            + "RA3 node types and Serverless; from another, they’re read and sent as INSERT statements. Redshift numbers IDENTITY columns itself, "
            + "so the copied rows get new values for them.",
        identityName: "IDENTITY")
}

/// What Redshift adds to the Import sheet: how its rows go in.
nonisolated struct RedshiftTableImportSupport: RelationalImportSupport {
    @MainActor
    func bulkLoadNote(on connection: RelationalOpenConnection) async -> String? {
        "Rows go in as INSERT statements of up to 4 MB each, in one transaction, each row checked first for what Redshift would refuse, so only "
            + "those rows are left out. For big files, COPY from Amazon S3… in the Table menu loads them from S3 on every slice at once."
    }
}

/// What a row going into a Redshift table is checked for: NOT NULL and the column types only. Redshift's unique,
/// primary and foreign keys are informational, and it has no CHECK constraints or triggers
/// (docs.aws.amazon.com/redshift/latest/dg/t_Defining_constraints.html, c_unsupported-postgresql-features.html).
nonisolated extension RedshiftDialect: RelationalImportChecking {
    var importChecking: String { "checking only NOT NULL and the column types" }
}
