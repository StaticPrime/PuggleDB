import Foundation

/// Reads SQL Server's catalog (`sys.*`) on SQL Server 2017 to 2025, Azure SQL Database and Managed Instance: schemas,
/// objects with their traits, columns, table details, routines, definitions and exact counts.
public struct SQLServerCatalogReader: RelationalCatalogReader {
    /// What the server said about itself; nil before connecting.
    public var server: SQLServerServerInfo?

    public init(server: SQLServerServerInfo?) {
        self.server = server
    }

    public var folders: [RelationalObjectFolder] {
        fatalError("SQLServerCatalogReader.folders isn't built yet")
    }

    public func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        fatalError("SQLServerCatalogReader.schemas isn't built yet")
    }

    public func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        fatalError("SQLServerCatalogReader.objects isn't built yet")
    }

    public func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        fatalError("SQLServerCatalogReader.allObjects isn't built yet")
    }

    public func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        fatalError("SQLServerCatalogReader.columns isn't built yet")
    }

    public func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws -> [String: [RelationalColumnInfo]] {
        fatalError("SQLServerCatalogReader.columnsByObject isn't built yet")
    }

    public func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        fatalError("SQLServerCatalogReader.details isn't built yet")
    }

    public func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        fatalError("SQLServerCatalogReader.routines isn't built yet")
    }

    public func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        fatalError("SQLServerCatalogReader.definition isn't built yet")
    }

    public func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        fatalError("SQLServerCatalogReader.exactRowCount isn't built yet")
    }
}
