import Foundation

/// What SQL Server adds for the shared transfers: `SET IDENTITY_INSERT` around INSERTs that keep identity values, T-SQL
/// types for an import’s guesses, `GO` between the statements of scripts the transfers write, and the server, database
/// and object identities that tell a table reached through two connections.
extension SQLServerDialect: RelationalTransferDialect {
    func transferIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        let name = SQLServerTransferSQL.qualifiedName(table)
        return (["SET IDENTITY_INSERT " + name + " ON"], ["SET IDENTITY_INSERT " + name + " OFF"])
    }

    /// `bit`, `int`, `bigint`, `decimal(p,s)`, `float`, `date`, `datetime2(n)`, `datetimeoffset(n)`, `uniqueidentifier`,
    /// `json` where the server has it (`nvarchar(max)` otherwise), and `nvarchar` long enough for the longest value,
    /// rounded up to 50, 100, 255, 500, 1,000, 2,000 or 4,000 characters, or `nvarchar(max)` past that.
    func transferTypeName(for guess: RelationalImportGuess) -> String {
        switch guess {
        case .boolean: return "bit"
        case .integer: return "int"
        case .bigInteger: return "bigint"
        case .decimal(let precision, let scale): return "decimal(\(min(max(precision, 1), 38)),\(min(scale, 38)))"
        case .floatingPoint: return "float"
        case .date: return "date"
        case .timestamp(let digits): return "datetime2(\(min(max(digits, 0), 7)))"
        case .timestampWithTimeZone(let digits): return "datetimeoffset(\(min(max(digits, 0), 7)))"
        case .uuid: return "uniqueidentifier"
        case .json: return server?.supportsJSONType == true ? "json" : "nvarchar(max)"
        case .text(let length):
            guard let size = [50, 100, 255, 500, 1000, 2000, 4000].first(where: { length <= $0 }) else { return "nvarchar(max)" }
            return "nvarchar(\(size))"
        }
    }

    /// datetime2 and datetimeoffset keep seven digits of a second.
    var transferFractionDigits: Int { 7 }

    var transferBatchSeparator: String? { "GO" }

    /// The server’s name, when the database and the object were created, and the object’s ID: a row that two
    /// connections reaching one table give alike, and two tables never do.
    func transferIdentitySQL(for object: RelationalObjectRef) -> String? {
        let name = SQLServerTransferSQL.literal(SQLServerTransferSQL.qualifiedName(object))
        return """
            SELECT CONVERT(nvarchar(256), SERVERPROPERTY('ServerName')),
                (SELECT CONVERT(nvarchar(30), create_date, 126) FROM sys.databases WHERE database_id = DB_ID()),
                CONVERT(nvarchar(20), OBJECT_ID(\(name))),
                (SELECT CONVERT(nvarchar(30), create_date, 126) FROM sys.objects WHERE object_id = OBJECT_ID(\(name)))
            """
    }

    /// 1222, a lock waited for longer than the session’s `SET LOCK_TIMEOUT` (1205 is a deadlock’s victim, not a wait).
    func transferIsLockWait(_ error: any Error) -> Bool {
        RelationalTransferErrors.serverMessage(error)?.number == 1222
    }
}

/// The few bits of T-SQL the transfers write themselves.
enum SQLServerTransferSQL {
    /// `[name]`, with `]` doubled.
    static func quote(_ name: String) -> String {
        "[" + ScalarText.doubling("]", in: name) + "]"
    }

    /// `[schema].[name]` (the name alone without a schema), in the connection’s database.
    static func qualifiedName(_ object: RelationalObjectRef) -> String {
        object.schema.isEmpty ? quote(object.name) : quote(object.schema) + "." + quote(object.name)
    }

    /// `N'text'`, with `'` doubled, joined on where T-SQL would lose characters (`TSQLText.stringLiteral`).
    static func literal(_ text: String) -> String {
        TSQLText.stringLiteral(text)
    }
}
