import Foundation

/// Reads MySQL’s catalog (`information_schema`, and `SHOW` where it says more) on MySQL 8.0 and 8.4 and Aurora MySQL 3
/// and 8.4: databases, tables and views with their engines, columns, table details, routines, triggers, events,
/// definitions and exact counts. MySQL has no schemas inside a database, so a database’s objects are one list.
public struct MySQLCatalogReader: RelationalCatalogReader {
    /// What the server said about itself; nil before connecting.
    public var server: MySQLServerInfo?

    public init(server: MySQLServerInfo?) {
        self.server = server
    }

    public var folders: [RelationalObjectFolder] {
        fatalError("MySQLCatalogReader.folders isn't built yet")
    }

    public func schemas(in database: String, session: any RelationalSession) async throws -> [RelationalSchema] {
        fatalError("MySQLCatalogReader.schemas isn't built yet")
    }

    public func objects(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        fatalError("MySQLCatalogReader.objects isn't built yet")
    }

    public func allObjects(in database: String, session: any RelationalSession) async throws -> [RelationalObject] {
        fatalError("MySQLCatalogReader.allObjects isn't built yet")
    }

    public func columns(of object: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalColumnInfo] {
        fatalError("MySQLCatalogReader.columns isn't built yet")
    }

    public func columnsByObject(in schema: String, database: String, session: any RelationalSession) async throws -> [String: [RelationalColumnInfo]] {
        fatalError("MySQLCatalogReader.columnsByObject isn't built yet")
    }

    public func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        fatalError("MySQLCatalogReader.details isn't built yet")
    }

    public func routines(in schema: String, database: String, session: any RelationalSession) async throws -> [RelationalRoutine] {
        fatalError("MySQLCatalogReader.routines isn't built yet")
    }

    public func definition(of target: RelationalDefinitionTarget, session: any RelationalSession) async throws -> String {
        fatalError("MySQLCatalogReader.definition isn't built yet")
    }

    public func exactRowCount(of object: RelationalObjectRef, session: any RelationalSession, timeout: Duration) async throws -> Int64 {
        fatalError("MySQLCatalogReader.exactRowCount isn't built yet")
    }
}
