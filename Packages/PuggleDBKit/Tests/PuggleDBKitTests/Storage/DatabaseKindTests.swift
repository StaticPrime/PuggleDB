import Testing
@testable import PuggleDBKit

@Suite("Database kinds")
struct DatabaseKindTests {
    @Test("A new connection offers MongoDB first, then the other supported databases, then the ones still to come, each alphabetically: catches a coming-soon database listed among the ones that work, and Microsoft SQL Server taking MongoDB’s place as the Return default")
    func offeredOrder() {
        #expect(DatabaseKind.offered == [.mongoDB, .auroraMySQL, .azureSQL, .sqlServer, .postgreSQL, .redis, .mySQL, .sqlite])
        #expect(DatabaseKind.offered.map(\.displayName) == [
            "MongoDB", "Amazon Aurora MySQL", "Azure SQL Database", "Microsoft SQL Server", "PostgreSQL", "Redis", "MySQL", "SQLite",
        ])
        #expect(Set(DatabaseKind.offered) == Set(DatabaseKind.allCases))
    }

    @Test("MongoDB, PostgreSQL, Redis, SQL Server, Azure SQL Database and Amazon Aurora MySQL can be chosen so far")
    func supported() {
        #expect(DatabaseKind.allCases.filter(\.isSupported) == [.mongoDB, .postgreSQL, .sqlServer, .azureSQL, .auroraMySQL, .redis])
    }

    @Test("Azure SQL Database’s connections open in SQL Server windows, Amazon Aurora MySQL’s in MySQL windows, and every other supported kind’s in its own: catches a connection opening a window of a kind that has none")
    func windowKinds() {
        #expect(DatabaseKind.azureSQL.windowKind == .sqlServer)
        #expect(DatabaseKind.allCases.filter(\.isSupported).map(\.windowKind) == [.mongoDB, .postgreSQL, .sqlServer, .sqlServer, .mySQL, .redis])
    }

    @Test("Stored raw values never change: renaming one would orphan saved connections")
    func storedRawValuesAreStable() {
        #expect(DatabaseKind.allCases.map(\.rawValue) == ["mongodb", "mysql", "postgresql", "sqlite", "sqlserver", "azuresql", "auroramysql", "redis"])
    }
}
