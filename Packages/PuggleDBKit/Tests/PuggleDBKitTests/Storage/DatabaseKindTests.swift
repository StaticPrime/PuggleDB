import Testing
@testable import PuggleDBKit

@Suite("Database kinds")
struct DatabaseKindTests {
    @Test("A new connection offers MongoDB first, then the other supported databases, then the ones still to come, each alphabetically: catches a coming-soon database listed among the ones that work, and Microsoft SQL Server taking MongoDB’s place as the Return default")
    func offeredOrder() {
        #expect(DatabaseKind.offered == [.mongoDB, .auroraMySQL, .dynamoDB, .redshift, .azureSQL, .mariaDB, .sqlServer, .mySQL, .postgreSQL, .redis,
                                         .snowflake, .sqlite])
        #expect(DatabaseKind.offered.map(\.displayName) == [
            "MongoDB", "Amazon Aurora MySQL", "Amazon DynamoDB", "Amazon Redshift", "Azure SQL Database", "MariaDB", "Microsoft SQL Server", "MySQL",
            "PostgreSQL", "Redis", "Snowflake", "SQLite",
        ])
        #expect(Set(DatabaseKind.offered) == Set(DatabaseKind.allCases))
    }

    @Test("MongoDB, MySQL, PostgreSQL, SQLite, Redis, SQL Server, Azure SQL Database, Amazon Aurora MySQL, MariaDB, Snowflake, Amazon Redshift and Amazon DynamoDB can be chosen")
    func supported() {
        #expect(DatabaseKind.allCases.filter(\.isSupported) == [.mongoDB, .mySQL, .postgreSQL, .sqlite, .sqlServer, .azureSQL, .auroraMySQL, .redis, .mariaDB,
                                                                .snowflake, .redshift, .dynamoDB])
    }

    @Test("Azure SQL Database’s connections open in SQL Server windows, Amazon Aurora MySQL’s and MariaDB’s in MySQL windows, and every other supported kind’s in its own: catches a connection opening a window of a kind that has none")
    func windowKinds() {
        #expect(DatabaseKind.azureSQL.windowKind == .sqlServer)
        #expect(DatabaseKind.allCases.filter(\.isSupported).map(\.windowKind) == [.mongoDB, .mySQL, .postgreSQL, .sqlite, .sqlServer, .sqlServer, .mySQL, .redis, .mySQL,
                                                                                  .snowflake, .redshift, .dynamoDB])
    }

    @Test("Stored raw values never change: renaming one would orphan saved connections")
    func storedRawValuesAreStable() {
        #expect(DatabaseKind.allCases.map(\.rawValue) == ["mongodb", "mysql", "postgresql", "sqlite", "sqlserver", "azuresql", "auroramysql", "redis", "mariadb",
                                                          "snowflake", "redshift", "dynamodb"])
    }
}
