import Foundation
import os
import Testing
@testable import PuggleDBKit

/// Imports of CSV and JSON files into SQL tables through any relational session: mapping, new tables from guessed
/// types that widen when a later row needs it, rows that can’t go in reported by their line, INSERTs or bulk loads.
@Suite("Relational imports", .timeLimit(.minutes(1)))
struct RelationalImportTests {
    private static let people = RelationalObjectRef(database: "shop", schema: "dbo", name: "people")

    /// `people`: an `id` (an identity when asked), a `name` and a `total`, and a computed `doubled`.
    private static func peopleTable(identity: Bool = false, meta: Bool = false) -> RelationalTableDetails {
        var columns = [
            RelationalTransferTest.column("id", RelationalTestTypes.int, position: 1, isNullable: false, identity: identity ? .always : .none),
            RelationalTransferTest.column("name", RelationalTestTypes.nvarchar, position: 2),
            RelationalTransferTest.column("total", RelationalTestTypes.decimal, position: 3),
            RelationalTransferTest.column("doubled", RelationalTestTypes.decimal, position: 4, computed: "([total]*(2))"),
        ]
        if meta { columns.append(RelationalTransferTest.column("meta", RelationalColumnType(name: "json", category: .json), position: 5)) }
        return RelationalTableDetails(object: RelationalObject(ref: people, kind: .table), columns: columns)
    }

    private static func dialect(identity: Bool = false, meta: Bool = false, bulk: TransferTestBulkLoads? = nil) -> TransferTestDialect {
        var dialect = TransferTestDialect()
        dialect.tables.add(peopleTable(identity: identity, meta: meta))
        if let bulk {
            dialect.bulk = bulk
            dialect.capabilities.insert(.bulkLoad)
        }
        return dialect
    }

    private static func run(_ text: String, name: String = "people.csv", format: RelationalImportFormat = .csv(delimiter: "", hasHeader: true, nullText: "NULL"),
                            configure: (inout RelationalImportJob) -> Void = { _ in }, dialect: TransferTestDialect = dialect(),
                            respond: @escaping @Sendable (String, String) throws -> [RelationalEvent]? = { _, _ in nil }) async throws
        -> (report: TransferReport, session: ScriptedRelationalSession) {
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file(name, text, in: folder)
            var job = RelationalImportJob(file: file, format: format, target: Self.people)
            configure(&job)
            let session = RelationalTransferTest.session(dialect: dialect, respond: respond)
            return (try await job.run(session: session), session)
        }
    }

    @Test("CSV columns go into the table’s by name in any case, the NULL text is NULL and a quoted empty cell is an empty string, in one transaction: catches values going into the wrong columns")
    func csvByName() async throws {
        let (report, session) = try await Self.run("ID,Name,Total\n1,Ann,12.50\n2,\"\",NULL\n3,Bob,7\n")
        #expect(RelationalTransferTest.statements(session) == ["INSERT INTO [dbo].[people] ([id], [name], [total]) VALUES (1, N'Ann', 12.50), (2, N'', NULL), (3, N'Bob', 7)"])
        #expect(session.sentSQL.first == "BEGIN TRANSACTION" && session.sentSQL.last == "COMMIT TRANSACTION")
        #expect(report.documents == 3 && report.failed == 0)
    }

    @Test("Files with a UTF-8 or UTF-16 byte-order mark read as the text they hold: catches an import that garbles non-ASCII text or names its first column with a BOM")
    func byteOrderMarks() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let text = "id;name\n1;Zoë 日本\n"
            var littleEndian = Data([0xFF, 0xFE])
            littleEndian.append(text.data(using: .utf16LittleEndian)!)
            var utf8 = Data([0xEF, 0xBB, 0xBF])
            utf8.append(Data(text.utf8))
            for (index, data) in [littleEndian, utf8].enumerated() {
                let file = folder.appendingPathComponent("people\(index).csv")
                try data.write(to: file)
                let session = RelationalTransferTest.session(dialect: Self.dialect())
                _ = try await RelationalImportJob(file: file, format: .csv(delimiter: "", hasHeader: true, nullText: ""), target: Self.people).run(session: session)
                #expect(RelationalTransferTest.statements(session) == ["INSERT INTO [dbo].[people] ([id], [name]) VALUES (1, N'Zoë 日本')"])
            }
        }
    }

    @Test("A new table takes the types guessed from the file, every column nullable, and is read back on the import’s own connection: catches a table with the wrong types or a read that waits on itself")
    func newTable() async throws {
        let csv = "id,amount,when,code,flag,ref,stamp,note\n"
            + "1,3.5,2024-03-01 10:00:00.123,007,true,6F9619FF-8B86-D011-B42D-00C04FC964FF,2024-03-01T10:00:00+01:00,hi\n"
            + "2,-12,2024-03-02,010,false,6f9619ff-8b86-d011-b42d-00c04fc964ff,2024-03-01T10:00:00Z,\n"
        let (_, session) = try await Self.run(csv, configure: { $0.createsTable = true; $0.target.name = "imported" }) { sql, _ in
            guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
            return Scripted.resultSet(["id", "amount"], [], types: [RelationalTestTypes.int, RelationalColumnType(name: "decimal(3,1)", category: .decimal)])
        }
        let statements = RelationalTransferTest.statements(session)
        #expect(statements.first == "CREATE TABLE [dbo].[imported] ([id] int NULL, [amount] decimal(3,1) NULL, [when] datetime2(3) NULL, [code] nvarchar(50) NULL, "
            + "[flag] bit NULL, [ref] uniqueidentifier NULL, [stamp] datetimeoffset(0) NULL, [note] nvarchar(50) NULL)")
        #expect(statements[1] == "SELECT [id], [amount], [when], [code], [flag], [ref], [stamp], [note] FROM [dbo].[imported] WHERE 1 = 0")
        #expect(statements[2].hasPrefix("INSERT INTO [dbo].[imported] ([id], [amount], [when], [code], [flag], [ref], [stamp], [note]) VALUES (1, 3.5, N'2024-03-01 10:00:00.123', N'007', 1,"))
        #expect(session.sentSQL.first == "BEGIN TRANSACTION")
    }

    @Test("A guessed column widens before the row that needs it goes in, past the rows the guess read: catches an import that fails at row 10,002")
    func widening() async throws {
        var csv = "n,label\n"
        for number in 1...10_001 { csv += "\(number),x\n" }
        csv += "3.25," + String(repeating: "y", count: 60) + "\n"
        let (report, session) = try await Self.run(csv, configure: { $0.createsTable = true; $0.target.name = "imported" }) { sql, _ in
            guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
            return Scripted.resultSet(["n", "label"], [], types: [RelationalTestTypes.int, RelationalColumnType(name: "nvarchar(50)", category: .text)])
        }
        let statements = RelationalTransferTest.statements(session)
        #expect(statements.first == "CREATE TABLE [dbo].[imported] ([n] int NULL, [label] nvarchar(50) NULL)")
        let widenN = try #require(statements.firstIndex(of: "ALTER TABLE [dbo].[imported] ALTER COLUMN [n] decimal(7,2) NULL"))
        let widenLabel = try #require(statements.firstIndex(of: "ALTER TABLE [dbo].[imported] ALTER COLUMN [label] nvarchar(100) NULL"))
        let lastInsert = try #require(statements.lastIndex(where: { $0.hasPrefix("INSERT") }))
        #expect(widenN < lastInsert && widenLabel < lastInsert && statements[lastInsert].hasSuffix("(3.25, N'" + String(repeating: "y", count: 60) + "')"))
        #expect(report.documents == 10_002 && report.failed == 0)
    }

    @Test("Two guessed columns one batch widens, where a column’s type changes by making the table again (Amazon Redshift’s way where ALTER COLUMN can’t), are both wide after: catches a second remake that puts the first column back as it was")
    func wideningTwoByRemaking() async throws {
        var csv = "n,code,label\n"
        for number in 1...10_001 { csv += "\(number),\(number),x\n" }
        csv += "3.25,007,y\n"
        var dialect = Self.dialect()
        dialect.kind = .redshift
        dialect.remakesTableToAlter = true
        let (report, session) = try await Self.run(csv, configure: { $0.createsTable = true; $0.target.name = "imported" }, dialect: dialect) { sql, _ in
            guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
            return Scripted.resultSet(["n", "code", "label"], [],
                                      types: [RelationalTestTypes.int, RelationalTestTypes.int, RelationalColumnType(name: "nvarchar(50)", category: .text)])
        }
        let statements = RelationalTransferTest.statements(session)
        #expect(statements.filter { $0.hasPrefix("CREATE TABLE [dbo].[imported_new]") } == [
            "CREATE TABLE [dbo].[imported_new] ([n] decimal(7,2), [code] int, [label] nvarchar(50))",
            "CREATE TABLE [dbo].[imported_new] ([n] decimal(7,2), [code] nvarchar(50), [label] nvarchar(50))",
        ])
        let lastRemake = try #require(statements.lastIndex(where: { $0.hasPrefix("EXEC sp_rename") }))
        let lastInsert = try #require(statements.lastIndex(where: { $0.hasPrefix("INSERT INTO [dbo].[imported] (") }))
        #expect(lastRemake < lastInsert && statements[lastInsert].hasSuffix("(3.25, N'007', N'y')"))
        #expect(report.documents == 10_002 && report.failed == 0)
    }

    /// 10,001 whole numbers and short labels, then a row that needs `n` a decimal and `label` longer.
    private static let widenedCSV: String = {
        var csv = "n,label\n"
        for number in 1...10_001 { csv += "\(number),x\n" }
        return csv + "3.25," + String(repeating: "y", count: 60) + "\n"
    }()

    /// The new table as the server describes it: `n` int, `label` nvarchar(50).
    private static func describeImported(_ sql: String, _ database: String) -> [RelationalEvent]? {
        guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
        return Scripted.resultSet(["n", "label"], [], types: [RelationalTestTypes.int, RelationalColumnType(name: "nvarchar(50)", category: .text)])
    }

    @Test("A kind that writes nothing to change a column gets the new table made again with the wider column inside the import’s transaction, in the kind’s own words: every column in order, the rows copied by name, then the old table dropped and the copy renamed, one column after the other: catches SQLite keeping 007 as 7 in a column that never widened")
    func wideningByTheImportsRemake() async throws {
        var dialect = Self.dialect()
        dialect.altersColumns = false
        dialect.renamesTables = true
        let (report, session) = try await Self.run(Self.widenedCSV, configure: { $0.createsTable = true; $0.target.name = "imported" }, dialect: dialect,
                                                   respond: { sql, database in Self.describeImported(sql, database) })
        let statements = RelationalTransferTest.statements(session)
        let copy = "[dbo].[puggledb_rebuild_imported]"
        let remakes = [
            "CREATE TABLE \(copy) ([n] decimal(7,2) NULL, [label] nvarchar(50) NULL)",
            "INSERT INTO \(copy) ([n], [label]) SELECT [n], [label] FROM [dbo].[imported]",
            "DROP TABLE [dbo].[imported]",
            "EXEC sp_rename N'\(copy)', N'imported'",
            "CREATE TABLE \(copy) ([n] decimal(7,2) NULL, [label] nvarchar(100) NULL)",
            "INSERT INTO \(copy) ([n], [label]) SELECT [n], [label] FROM [dbo].[imported]",
            "DROP TABLE [dbo].[imported]",
            "EXEC sp_rename N'\(copy)', N'imported'",
        ]
        let first = try #require(statements.firstIndex(of: remakes[0]))
        #expect(Array(statements[first...].prefix(remakes.count)) == remakes)
        #expect(statements.last?.hasSuffix("(3.25, N'" + String(repeating: "y", count: 60) + "')") == true)
        #expect(!statements.contains { $0.contains("ALTER COLUMN") })
        #expect(session.sentSQL.last == "COMMIT TRANSACTION" && report.documents == 10_002 && report.failed == 0)
    }

    @Test("A kind that can’t widen a column at all, neither with its own statements nor by the import making the table again, stops the import there and rolls it back, naming the column, its type, the value that didn’t fit and its row: catches a column counted as widened when nothing changed it, so 3.25 went in as 3")
    func wideningNothingStops() async throws {
        var dialect = Self.dialect()
        dialect.altersColumns = false
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file("widened.csv", Self.widenedCSV, in: folder)
            var job = RelationalImportJob(file: file, format: .csv(delimiter: "", hasHeader: true, nullText: "NULL"), target: Self.people)
            job.createsTable = true
            job.target.name = "imported"
            let session = RelationalTransferTest.session(dialect: dialect, respond: { sql, database in Self.describeImported(sql, database) })
            let error = await #expect(throws: TransferError.self) { _ = try await job.run(session: session) }
            #expect(error?.message == "“n” is int, which can’t hold “3.25” (row 10,003), and the column couldn’t be changed to decimal(7,2) inside the import, "
                + "so it stopped and nothing was imported.")
            let statements = RelationalTransferTest.statements(session)
            #expect(!statements.contains { $0.contains("decimal(7,2)") || $0.contains("puggledb_rebuild") || $0.contains("3.25") })
            #expect(session.sentSQL.last == "ROLLBACK TRANSACTION" && !session.sentSQL.contains("COMMIT TRANSACTION"))
        }
    }

    @Test("A type chosen by hand is kept, and a value it can’t hold is reported by its row while the rest go in: catches one bad cell failing the whole import")
    func chosenTypeAndBadRows() async throws {
        let (report, session) = try await Self.run("id,name\n1,Ann\nx,Bob\n3,Cy\n", configure: { job in
            job.createsTable = true
            job.target.name = "imported"
            job.createColumns = [.init(name: "id", type: "int"), .init(name: "name", type: "nvarchar(10)")]
        }) { sql, _ in
            guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
            return Scripted.resultSet(["id", "name"], [], types: [RelationalTestTypes.int, RelationalColumnType(name: "nvarchar(10)", category: .text)])
        }
        #expect(report.documents == 2 && report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "row 3", message: "“id”: “x” isn’t a whole number.")])
        #expect(!RelationalTransferTest.statements(session).contains { $0.hasPrefix("ALTER") })
    }

    @Test("A batch the server refuses goes in row by row, so only the refused row is left out, reported by its row: catches a duplicate key that loses its batch")
    func refusedRows() async throws {
        let (report, session) = try await Self.run("id,name\n1,Ann\n2,dup\n3,Cy\n", respond: { sql, _ in
            guard sql.contains("N'dup'") else { return nil }
            return [.message(Scripted.error("Violation of PRIMARY KEY constraint 'PK_people'.", number: 2627, level: 14))]
        })
        #expect(report.documents == 2 && report.failed == 1)
        #expect(report.issues == [TransferIssue(location: "row 3", message: "Violation of PRIMARY KEY constraint 'PK_people'.")])
        #expect(RelationalTransferTest.statements(session).count == 4 && session.sentSQL.last == "COMMIT TRANSACTION")
    }

    @Test("When the server ends the transaction over a row, the import fails and keeps nothing: catches an import that reports rows the server rolled back")
    func transactionEnded() async throws {
        await #expect(throws: TransferError.self) {
            _ = try await Self.run("id,name\n1,Ann\n2,doom\n", respond: { sql, _ in
                guard sql.contains("N'doom'") else { return nil }
                return [.message(Scripted.error("Transaction ended.", number: 3998)), .transactionStatus(.idle)]
            })
        }
    }

    @Test("A deadlock that ends the transaction stops the import before another row is sent, and says nothing was imported: catches the rows after it going in on their own, and a report that counts the undone ones")
    func deadlock() async throws {
        let sent = OSAllocatedUnfairLock<[String]>(initialState: [])
        var problem = ""
        do {
            _ = try await Self.run("id,name\n1,Ann\n2,Bob\n3,victim\n4,Dee\n", configure: { $0.batchSize = 2 }, respond: { sql, _ in
                sent.withLock { $0.append(sql) }
                guard sql.contains("N'victim'") else { return nil }
                return [.message(Scripted.error("Deadlock found when trying to get lock; try restarting transaction", number: 1213)), .transactionStatus(.idle)]
            })
        } catch {
            problem = (error as? TransferError)?.message ?? "\(error)"
        }
        #expect(problem == "The server ended the import’s transaction when a row failed, so nothing was imported: "
            + "Deadlock found when trying to get lock; try restarting transaction")
        #expect(sent.withLock { $0.filter { $0.hasPrefix("INSERT") }.count } == 2)
        #expect(sent.withLock { $0.last }?.hasPrefix("COMMIT") == false)
    }

    @Test("A bulk load’s deadlock that ends the transaction stops the import before a smaller load is tried: catches the halves after it going in on their own")
    func bulkLoadDeadlock() async throws {
        let bulk = TransferTestBulkLoads(refusing: { $0.first == "3" })
        // The connection learns of the transaction’s end from the load’s failure.
        bulk.endsTransactions = true
        var problem = ""
        do {
            _ = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n4,Dee\n", configure: { $0.method = .bulkLoad; $0.batchSize = 2 }, dialect: Self.dialect(bulk: bulk))
        } catch {
            problem = (error as? TransferError)?.message ?? "\(error)"
        }
        #expect(problem.hasPrefix("The server ended the import’s transaction when a row failed, so nothing was imported: "))
        #expect(bulk.loads.count == 1 && bulk.rows.map { $0.first ?? nil } == ["1", "2"])
    }

    @Test("A batch that waits longer than SET LOCK_TIMEOUT allows for another session’s lock (SQL Server’s 1222) stops the import, with the server’s words and where to find the session, whether its rows go in as INSERTs or a bulk load: catches a locked batch sent again a row at a time or in halves, each part waiting the timeout again, and reported as refused rows")
    func lockTimeout() async throws {
        let timeout = Scripted.error("Lock request time out period exceeded.", number: 1222, level: 16)
        let stopped = "The import stopped, as another session held a lock it needed for longer than the server waits: Lock request time out period exceeded. "
            + "Connection ▸ Locks shows which session it is: most often a transaction left open in a console. End its transaction, or stop it there, then import again."
        let inserts = OSAllocatedUnfairLock(initialState: 0)
        var problem = ""
        do {
            _ = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n", respond: { sql, _ in
                guard sql.hasPrefix("INSERT") else { return nil }
                inserts.withLock { $0 += 1 }
                return sql.contains("N'Bob'") ? [.message(timeout)] : nil
            })
        } catch {
            problem = (error as? TransferError)?.message ?? "\(error)"
        }
        #expect(problem == stopped && inserts.withLock { $0 } == 1, "\(problem)")
        let bulk = TransferTestBulkLoads(refusing: { $0.first == "2" })
        bulk.refusal = timeout
        problem = ""
        do {
            _ = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n", configure: { $0.method = .bulkLoad }, dialect: Self.dialect(bulk: bulk))
        } catch {
            problem = (error as? TransferError)?.message ?? "\(error)"
        }
        #expect(problem == stopped && bulk.loads.isEmpty, "\(problem) \(bulk.rows)")
    }

    @Test("Rows that go in after the transaction ended unnoticed stop the import, which says exactly which they are: catches an import that counts undone rows as imported")
    func transactionEndedUnnoticed() async throws {
        func problem(_ configure: @escaping (inout RelationalImportJob) -> Void = { _ in }, dialect: TransferTestDialect = Self.dialect(), ending name: String) async throws
            -> (message: String, inserts: Int) {
            let inserts = OSAllocatedUnfairLock(initialState: 0)
            do {
                _ = try await Self.run("id,name\n1,Ann\n2,Bob\n3,Cy\n4,Dee\n5,Eve\n6,Flo\n", configure: { job in
                    job.batchSize = 2
                    configure(&job)
                }, dialect: dialect, respond: { sql, _ in
                    if sql.hasSuffix("WHERE 1 = 0") { return Scripted.resultSet(["id", "name"], [], types: [RelationalTestTypes.int, RelationalTestTypes.nvarchar]) }
                    guard sql.hasPrefix("INSERT") else { return nil }
                    inserts.withLock { $0 += 1 }
                    return sql.contains(name) ? [Scripted.affected(2), .transactionStatus(.idle)] : [Scripted.affected(2)]
                })
                return ("it didn’t stop", inserts.withLock { $0 })
            } catch {
                return ((error as? TransferError)?.message ?? "\(error)", inserts.withLock { $0 })
            }
        }
        let two = try await problem(ending: "Cy")
        #expect(two.message == "The server ended the import’s transaction part way: nothing before row 4 was kept, and the 2 rows from row 4 to row 5 went in on their own and stay.")
        #expect(two.inserts == 2)
        let one = try await problem({ $0.batchSize = 1 }, ending: "Bob")
        #expect(one.message == "The server ended the import’s transaction part way: nothing before row 3 was kept, and row 3 went in on its own and stays.")
        // A kind whose structure changes commit drops the table the import made, and what went into it.
        var committing = Self.dialect()
        committing.capabilities.remove(.transactionalDDL)
        let made = try await problem({ $0.createsTable = true; $0.target.name = "imported" }, dialect: committing, ending: "Cy")
        #expect(made.message == "The server ended the import’s transaction part way, so nothing was imported.")
    }

    @Test("Bulk loads take the rows when the kind has them, splitting a refused load until the refused row is found: catches a bulk import that drops a whole batch for one row")
    func bulkLoad() async throws {
        let bulk = TransferTestBulkLoads(refusing: { $0.first == "4" })
        let csv = "id,name\n" + (1...7).map { "\($0),n\($0)\n" }.joined()
        let (report, session) = try await Self.run(csv, configure: { $0.method = .bulkLoad }, dialect: Self.dialect(bulk: bulk))
        #expect(bulk.rows.map { $0.first ?? nil } == ["1", "2", "3", "5", "6", "7"])
        #expect(bulk.loads.allSatisfy { $0.columns == ["id", "name"] && $0.table == Self.people })
        #expect(report.documents == 6 && report.issues.map(\.location) == ["row 5"])
        #expect(RelationalTransferTest.statements(session).isEmpty)
    }

    @Test("A table the bulk load refuses, or a kind without one, gets INSERTs: catches an import that fails because the fast way isn’t there")
    func bulkFallsBack() async throws {
        var dialect = Self.dialect(bulk: TransferTestBulkLoads())
        dialect.refusedBulkTypes = ["nvarchar(100)"]
        let (_, refused) = try await Self.run("id,name\n1,Ann\n", configure: { $0.method = .bulkLoad }, dialect: dialect)
        #expect(RelationalTransferTest.statements(refused).count == 1)
        let (_, missing) = try await Self.run("id,name\n1,Ann\n", configure: { $0.method = .bulkLoad })
        #expect(RelationalTransferTest.statements(missing).count == 1)
    }

    @Test("Values for an identity column are kept with the kind’s identity insert around the INSERTs: catches ids renumbered on import")
    func identityValues() async throws {
        let (_, session) = try await Self.run("id,name\n7,Ann\n", dialect: Self.dialect(identity: true))
        #expect(RelationalTransferTest.statements(session) == [
            "SET IDENTITY_INSERT [dbo].[people] ON", "INSERT INTO [dbo].[people] ([id], [name]) VALUES (7, N'Ann')", "SET IDENTITY_INSERT [dbo].[people] OFF",
        ])
    }

    @Test("JSON arrays and JSON Lines import by key, a nested value into a JSON column as its JSON, and a line that doesn’t read is reported where it is: catches JSON values flattened to strings")
    func json() async throws {
        let array = #"[{"id": 1, "name": "Ann", "meta": {"a": 1}}, {"id": 2, "name": null, "meta": [1, "x"]}, {"id": "3", "extra": true}]"#
        let (report, session) = try await Self.run(array, name: "people.json", format: .json, dialect: Self.dialect(meta: true))
        #expect(RelationalTransferTest.statements(session) == [
            #"INSERT INTO [dbo].[people] ([id], [name], [meta]) VALUES (1, N'Ann', N'{"a":1}'), (2, NULL, N'[1,"x"]'), (3, NULL, NULL)"#,
        ])
        #expect(report.documents == 3)
        let lines = "{\"id\": 1}\n{\"id\": }\n{\"id\": 3}\n"
        let (broken, _) = try await Self.run(lines, name: "people.jsonl", format: .json)
        #expect(broken.documents == 2 && broken.issues.first?.location == "line 2")
    }

    @Test("Emptying first truncates, or deletes where the server won’t truncate: catches a replace that appends")
    func truncatesFirst() async throws {
        let (_, session) = try await Self.run("id\n1\n", configure: { $0.truncatesFirst = true })
        #expect(RelationalTransferTest.statements(session).first == "TRUNCATE TABLE [dbo].[people]")
        let (_, refused) = try await Self.run("id\n1\n", configure: { $0.truncatesFirst = true }) { sql, _ in
            sql.hasPrefix("TRUNCATE") ? [.message(Scripted.error("Cannot truncate table because it is being referenced by a FOREIGN KEY constraint.", number: 4712))] : nil
        }
        #expect(Array(RelationalTransferTest.statements(refused).prefix(2)) == ["TRUNCATE TABLE [dbo].[people]", "DELETE FROM [dbo].[people]"])
    }

    @Test("Truncate First on a kind with transactional DDL and no emptying of its own truncates inside the import’s transaction, into a table that’s there or one the import makes: catches Redshift’s DELETE reaching other kinds")
    func truncatesInTransaction() async throws {
        let (_, existing) = try await Self.run("id\n1\n", configure: { $0.truncatesFirst = true })
        #expect(existing.calls.filter(\.isDedicated).map(\.sql)
            == ["BEGIN TRANSACTION", "TRUNCATE TABLE [dbo].[people]", "INSERT INTO [dbo].[people] ([id]) VALUES (1)", "COMMIT TRANSACTION"])
        let (_, made) = try await Self.run("id\n1\n", configure: { job in
            job.truncatesFirst = true
            job.createsTable = true
            job.target.name = "imported"
        }) { sql, _ in
            guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
            return Scripted.resultSet(["id"], [], types: [RelationalTestTypes.int])
        }
        let sent = made.calls.filter(\.isDedicated).map(\.sql)
        #expect(sent.first == "BEGIN TRANSACTION" && sent.last == "COMMIT TRANSACTION" && !sent.contains { $0.hasPrefix("DELETE") })
        let create = try #require(sent.firstIndex { $0.hasPrefix("CREATE TABLE [dbo].[imported]") })
        let truncate = try #require(sent.firstIndex(of: "TRUNCATE TABLE [dbo].[imported]"))
        let insert = try #require(sent.firstIndex { $0.hasPrefix("INSERT INTO [dbo].[imported]") })
        #expect(create < truncate && truncate < insert)
    }

    @Test("What can’t work is refused before anything changes: catches an import that half happens")
    func refusals() async throws {
        await #expect(throws: DatabaseError.readOnly) {
            try await RelationalTransferTest.withFolder { folder in
                let file = try RelationalTransferTest.file("p.csv", "id\n1\n", in: folder)
                _ = try await RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: Self.people)
                    .run(session: RelationalTransferTest.session(dialect: Self.dialect(), isReadOnly: true))
            }
        }
        func message(_ configure: @escaping (inout RelationalImportJob) -> Void) async -> String? {
            do {
                _ = try await Self.run("id,doubled\n1,2\n", configure: configure)
                return nil
            } catch {
                return (error as? TransferError)?.message
            }
        }
        #expect(await message { $0.createsTable = true } == "shop.dbo.people is already there. Import into it, or choose another name for the new table.")
        #expect(await message { $0.mapping = ["id", "doubled"] } == "“doubled” is a computed column of shop.dbo.people, so it can’t be written.")
        #expect(await message { $0.target.name = "nowhere" } == "shop.dbo.nowhere isn’t there. Choose a table that is, or create it from the file.")
        #expect(await message { $0.mapping = ["id", "id"] } == "Two of the file’s columns go into “id”. Choose one of them.")
    }

    @Test("The preview finds the delimiter, the columns and their types, and shows the first rows: catches an import sheet that guesses from nothing")
    func preview() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file("p.csv", "id;amount;when;code;flag\n1;3.5;2024-03-01 10:00:00.123;007;true\n2;-12;2024-03-02;010;false\n", in: folder)
            let preview = try RelationalImportJob.preview(of: file, format: .csv(delimiter: "", hasHeader: true, nullText: ""), rows: 1, dialect: TransferTestDialect())
            #expect(preview.delimiter == ";" && preview.rows == [["1", "3.5", "2024-03-01 10:00:00.123", "007", "true"]])
            #expect(preview.columns.map(\.guessedType) == ["int", "decimal(3,1)", "datetime2(3)", "nvarchar(50)", "bit"])
            #expect(preview.columns.map(\.category) == [.integer, .decimal, .timestamp, .text, .boolean])
        }
    }

    @Test("A stop between batches commits what went in: catches a stopped import that throws its rows away")
    func stop() async throws {
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file("p.csv", "id\n1\n2\n3\n", in: folder)
            let stop = TransferStopSignal()
            let session = RelationalTransferTest.session(dialect: Self.dialect()) { sql, _ in
                if sql.hasPrefix("INSERT") { stop.stop() }
                return nil
            }
            var job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: Self.people)
            job.batchSize = 1
            let report = try await job.run(session: session, stop: stop)
            #expect(report.wasStopped && report.documents == 1 && session.sentSQL.last == "COMMIT TRANSACTION")
        }
    }
}

/// Guessing a column’s type from its values.
@Suite("Relational import type guesses", .timeLimit(.minutes(1)))
struct RelationalTypeGuessTests {
    private static func guess(_ values: [String]) -> RelationalImportGuess {
        var guesser = RelationalTypeGuesser(maxFractionDigits: 7)
        for value in values { guesser.add(value) }
        return guesser.guess
    }

    @Test("Numbers get the narrowest exact type, and what no number type holds exactly stays text: catches codes losing their zeros or long numbers rounded")
    func numbers() {
        #expect(Self.guess(["1", "-20"]) == .integer)
        #expect(Self.guess(["1", "3000000000"]) == .bigInteger)
        #expect(Self.guess(["1", "12.345", "-0.5"]) == .decimal(precision: 5, scale: 3))
        #expect(Self.guess([String(repeating: "9", count: 25)]) == .decimal(precision: 25, scale: 0))
        #expect(Self.guess([String(repeating: "9", count: 39)]) == .text(length: 39))
        #expect(Self.guess(["1.5e10", "2"]) == .floatingPoint)
        #expect(Self.guess(["007", "1"]) == .text(length: 3))
        #expect(Self.guess(["-0"]) == .text(length: 2))
    }

    @Test("Dates, times with and without offsets, UUIDs, booleans and JSON are told apart, and mixing them is text: catches an offset dropped or a date column that’s really text")
    func others() {
        #expect(Self.guess(["2024-02-29", "2023-12-31"]) == .date)
        #expect(Self.guess(["2023-02-29"]) == .text(length: 10))
        #expect(Self.guess(["2024-03-01", "2024-03-01 10:00:00.1234567"]) == .timestamp(fractionDigits: 7))
        #expect(Self.guess(["2024-03-01 10:00:00.12345678"]) == .text(length: 28))
        #expect(Self.guess(["2024-03-01T10:00:00Z", "2024-03-01T10:00:00.5-05:30"]) == .timestampWithTimeZone(fractionDigits: 1))
        #expect(Self.guess(["2024-03-01T10:00:00Z", "2024-03-01 10:00"]) == .text(length: 20))
        #expect(Self.guess(["TRUE", "false"]) == .boolean)
        #expect(Self.guess(["0", "1"]) == .integer)
        #expect(Self.guess([#"{"a": 1}"#, "[1, 2]"]) == .json)
        #expect(Self.guess(["6F9619FF-8B86-D011-B42D-00C04FC964FF"]) == .uuid)
        #expect(Self.guess([]) == .text(length: 0))
    }

    @Test("A JSON string is never a number, a boolean or JSON, but may be a date: catches quoted ids typed as numbers")
    func jsonStrings() {
        var guesser = RelationalTypeGuesser(maxFractionDigits: 7)
        guesser.add(json: .string("42"))
        #expect(guesser.guess == .text(length: 2))
        var dates = RelationalTypeGuesser(maxFractionDigits: 7)
        dates.add(json: .string("2024-03-01"))
        dates.add(json: .null)
        #expect(dates.guess == .date)
        var numbers = RelationalTypeGuesser(maxFractionDigits: 7)
        numbers.add(json: .number("1.50"))
        numbers.add(json: .bool(true))
        #expect(numbers.guess == .text(length: 4))
    }

    @Test("SQL Server names each guess, rounding text up and keeping json for servers that have it: catches nvarchar(37) or a json column on SQL Server 2022")
    func sqlServerNames() {
        let dialect = SQLServerDialect(server: nil)
        #expect(dialect.transferTypeName(for: .text(length: 0)) == "nvarchar(50)" && dialect.transferTypeName(for: .text(length: 256)) == "nvarchar(500)")
        #expect(dialect.transferTypeName(for: .text(length: 4001)) == "nvarchar(max)" && dialect.transferTypeName(for: .json) == "nvarchar(max)")
        #expect(SQLServerDialect(server: SQLServerServerInfo(majorVersion: 17)).transferTypeName(for: .json) == "json")
        #expect(dialect.transferTypeName(for: .timestamp(fractionDigits: 3)) == "datetime2(3)" && dialect.transferTypeName(for: .decimal(precision: 5, scale: 2)) == "decimal(5,2)")
        #expect(RelationalImportGuess.boolean.standardTypeName == "boolean" && RelationalImportGuess.text(length: 9).standardTypeName == "text")
    }
}
