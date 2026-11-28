import Testing
@testable import PuggleDBKit

@Suite("Database kinds")
struct DatabaseKindTests {
    @Test("A new connection offers the supported databases first, then the ones still to come, each alphabetically: catches a coming-soon database listed among the ones that work")
    func offeredOrder() {
        #expect(DatabaseKind.offered == [.mongoDB, .auroraMySQL, .azureSQL, .sqlServer, .mySQL, .postgreSQL, .redis, .sqlite])
        #expect(DatabaseKind.offered.map(\.displayName) == [
            "MongoDB", "Amazon Aurora MySQL", "Azure SQL Database", "Microsoft SQL Server", "MySQL", "PostgreSQL", "Redis", "SQLite",
        ])
        #expect(Set(DatabaseKind.offered) == Set(DatabaseKind.allCases))
    }

    @Test("Only MongoDB can be chosen so far")
    func supported() {
        #expect(DatabaseKind.allCases.filter(\.isSupported) == [.mongoDB])
    }

    @Test("Stored raw values never change: renaming one would orphan saved connections")
    func storedRawValuesAreStable() {
        #expect(DatabaseKind.allCases.map(\.rawValue) == ["mongodb", "mysql", "postgresql", "sqlite", "sqlserver", "azuresql", "auroramysql", "redis"])
    }
}
