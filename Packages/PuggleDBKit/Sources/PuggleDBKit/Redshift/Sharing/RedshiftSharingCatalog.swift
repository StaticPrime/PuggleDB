import Foundation

/// The sharing tools' reads on a connection: this namespace's GUID, external schemas, databases, tables, columns and
/// partitions, and datashares with what they share and who they're granted to. Each list comes with the warnings
/// Redshift sent while reading it (`RedshiftSharingRead`), since a datashare's problems arrive as warnings.
///
/// Each read is one query on a pooled connection to `database`, run when asked: on Serverless every query is billed, so
/// nothing here reads on its own or again until the user asks.
public struct RedshiftSharingCatalog: Sendable {
    public let session: any RelationalSession
    /// The database the reads run in: the one the external schemas and outbound datashares belong to.
    public let database: String
    public let dialect: RedshiftDialect

    public init(session: any RelationalSession, database: String, dialect: RedshiftDialect = RedshiftDialect()) {
        self.session = session
        self.database = database
        self.dialect = dialect
    }

    private func rows(_ sql: String) async throws -> (result: RelationalResult, warnings: [String]) {
        try await RedshiftSharingQueries.run(sql, in: database, on: session)
    }

    /// This namespace's GUID, which producers grant datashares to.
    public func namespace() async throws -> String {
        RedshiftDatashares.namespace(from: try await rows(RedshiftDatashares.namespaceSQL).result)
    }

    /// The users' names by ID, for owners the views give as numbers.
    public func userNames() async throws -> [Int: String] {
        RedshiftDatashares.userNames(from: try await rows(RedshiftDatashares.usersSQL).result)
    }

    // MARK: External schemas and tables

    /// The external schemas the user can see.
    public func externalSchemas() async throws -> RedshiftSharingRead<[RedshiftExternalSchemaInfo]> {
        let (result, warnings) = try await rows(RedshiftExternalSchemas.listSQL)
        return RedshiftSharingRead(RedshiftExternalSchemas.schemas(from: result), warnings: warnings)
    }

    /// The databases of the data catalogs and Hive metastores the external schemas use.
    public func externalDatabases() async throws -> RedshiftSharingRead<[RedshiftExternalDatabaseInfo]> {
        let (result, warnings) = try await rows(RedshiftExternalSchemas.databasesSQL)
        return RedshiftSharingRead(RedshiftExternalSchemas.databases(from: result), warnings: warnings)
    }

    /// The external tables in an external schema.
    public func externalTables(inSchema schema: String) async throws -> RedshiftSharingRead<[RedshiftExternalTableInfo]> {
        let (result, warnings) = try await rows(RedshiftExternalTables.listSQL(schema: schema))
        return RedshiftSharingRead(RedshiftExternalTables.tables(from: result, database: database), warnings: warnings)
    }

    /// An external table's columns, partition columns included.
    public func externalColumns(of table: RelationalObjectRef) async throws -> RedshiftSharingRead<[RedshiftExternalColumnInfo]> {
        let (result, warnings) = try await rows(RedshiftExternalTables.columnsSQL(of: table))
        return RedshiftSharingRead(RedshiftExternalTables.columns(from: result, database: database), warnings: warnings)
    }

    /// An external table's partitions with their whole locations. SVV_EXTERNAL_PARTITIONS cuts a location at 128
    /// characters, so when one may be cut, SHOW EXTERNAL TABLE … PARTITION is read too for the whole ones.
    public func partitions(of table: RelationalObjectRef) async throws -> RedshiftSharingRead<[RedshiftExternalPartitionInfo]> {
        let (result, warnings) = try await rows(RedshiftExternalTables.partitionsSQL(of: table))
        var partitions = RedshiftExternalTables.partitions(from: result)
        guard partitions.contains(where: \.mayBeCut) else { return RedshiftSharingRead(partitions, warnings: warnings) }
        let (shown, moreWarnings) = try await rows(RedshiftExternalTables.showPartitionsSQL(of: table, dialect: dialect))
        var locations: [[String]: String] = [:]
        for spec in RedshiftExternalTables.partitions(inDefinition: RedshiftExternalTables.definitionText(from: shown)) {
            locations[spec.values.map(\.value)] = spec.location
        }
        for index in partitions.indices where partitions[index].mayBeCut {
            if let whole = locations[partitions[index].values] { partitions[index].location = whole }
        }
        return RedshiftSharingRead(partitions, warnings: warnings + moreWarnings.filter { !warnings.contains($0) })
    }

    // MARK: Datashares

    /// The datashares the user can see, outbound and inbound.
    public func datashares() async throws -> RedshiftSharingRead<[RedshiftDatashareInfo]> {
        let (result, warnings) = try await rows(RedshiftDatashares.listSQL)
        return RedshiftSharingRead(RedshiftDatashares.datashares(from: result), warnings: warnings)
    }

    /// The datashares SHOW DATASHARES lists, those whose names match LIKE's pattern when one is given.
    public func shownDatashares(like pattern: String? = nil) async throws -> RedshiftSharingRead<[RedshiftDatashareInfo]> {
        let (result, warnings) = try await rows(RedshiftDatashares.showSQL(like: pattern))
        return RedshiftSharingRead(RedshiftDatashares.datashares(from: result), warnings: warnings)
    }

    /// What a datashare shares, from SVV_DATASHARE_OBJECTS.
    public func objects(of share: RedshiftDatashareInfo) async throws -> RedshiftSharingRead<[RedshiftDatashareObjectInfo]> {
        let (result, warnings) = try await rows(RedshiftDatashares.objectsSQL(share: share.name))
        return RedshiftSharingRead(RedshiftDatashares.objects(from: result, of: share), warnings: warnings)
    }

    /// What a datashare shares, from DESC DATASHARE (an inbound one only for a superuser).
    public func describe(_ share: RedshiftDatashareInfo) async throws -> RedshiftSharingRead<[RedshiftDatashareObjectInfo]> {
        let (result, warnings) = try await rows(RedshiftDatashares.describeSQL(share, dialect: dialect))
        return RedshiftSharingRead(RedshiftDatashares.objects(from: result, of: share), warnings: warnings)
    }

    /// Who an outbound datashare is granted to.
    public func consumers(of share: String) async throws -> RedshiftSharingRead<[RedshiftDatashareConsumerInfo]> {
        let (result, warnings) = try await rows(RedshiftDatashares.consumersSQL(share: share))
        return RedshiftSharingRead(RedshiftDatashares.consumers(from: result), warnings: warnings)
    }
}
