import Foundation

extension RelationalTransferChoices {
    /// SQL Server's and Azure SQL Database's: T-SQL types for a new table's columns, the servers Generate Scripts can
    /// write for (SQL Server 2016 to 2025, and Azure SQL Database, which reports version 12), `dbo`, and `master` for
    /// statements about databases.
    static let sqlServer = RelationalTransferChoices(
        columnTypes: ["int", "bigint", "smallint", "tinyint", "bit", "decimal(18,2)", "money", "float", "real", "date", "datetime2(7)",
                      "datetimeoffset(7)", "time(7)", "uniqueidentifier", "nvarchar(50)", "nvarchar(255)", "nvarchar(max)", "varchar(255)",
                      "varbinary(max)", "xml"],
        serverVersions: [(17, "SQL Server 2025"), (16, "SQL Server 2022"), (15, "SQL Server 2019"), (14, "SQL Server 2017"), (13, "SQL Server 2016"),
                         (12, "Azure SQL Database")],
        defaultSchema: "dbo", serverDatabase: "master")
}
