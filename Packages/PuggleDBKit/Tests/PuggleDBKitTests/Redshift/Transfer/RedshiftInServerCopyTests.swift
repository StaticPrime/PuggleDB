import Foundation
import Testing
@testable import PuggleDBKit

/// Copies between tables of one Redshift namespace: one INSERT … SELECT on the target's connection, reading another
/// database's table by its three-part name, IDENTITY columns left for Redshift to number.
@Suite("Redshift copies inside a namespace", .timeLimit(.minutes(1)))
struct RedshiftInServerCopyTests {
    private static let source = RedshiftTransferTest.events
    private static let target = RelationalObjectRef(database: "dev", schema: "public", name: "events_copy")
    private static let columns = [
        RelationalTransferTest.column("id", RedshiftTransferTest.bigint, position: 1, isNullable: false, identity: .always),
        RelationalTransferTest.column("note", RedshiftTransferTest.varchar, position: 2),
        RelationalTransferTest.column("ref", RedshiftTransferTest.bigint, position: 3, identity: .byDefault),
    ]

    @Test("The source is named by two parts in the target's database and by three in another, and IDENTITY columns are left out: catches a copy that writes values Redshift refuses")
    func statements() {
        let dialect = RedshiftTransferTest.dialect
        let insert = "INSERT INTO " + RedshiftTransferTest.name(Self.target) + " (" + RedshiftTransferTest.columns("note", "ref") + ") SELECT "
            + RedshiftTransferTest.columns("note", "ref") + " FROM "
        #expect(RedshiftInServerCopy.statement(from: Self.source, to: Self.target, columns: Self.columns, dialect: dialect) == insert + RedshiftTransferTest.name(Self.source))
        let elsewhere = RelationalObjectRef(database: "sales", schema: "public", name: "events")
        #expect(RedshiftInServerCopy.statement(from: elsewhere, to: Self.target, columns: Self.columns, dialect: dialect)
            == insert + dialect.quoteIdentifier("sales") + "." + RedshiftTransferTest.name(elsewhere))
        // Within the target's database, or with none named, the source is the target database's.
        let unnamed = RelationalObjectRef(database: "", schema: "public", name: "events")
        #expect(RedshiftInServerCopy.statement(from: unnamed, to: Self.target, columns: Self.columns, dialect: dialect) == insert + RedshiftTransferTest.name(unnamed))
    }

    @Test("A copy runs on the target's connection and counts the rows Redshift says it copied")
    func copies() async throws {
        let connection = ScriptedRelationalConnection(database: "dev") { _, _, _ in [Scripted.affected(42)] }
        let result = try await RedshiftInServerCopy.copy(from: Self.source, to: Self.target, columns: Self.columns, dialect: RedshiftTransferTest.dialect,
                                                         on: connection, stop: TransferStopSignal())
        #expect(result.rows == 42 && !result.wasStopped && connection.cancelCount == 0)
    }

    @Test("A stopped copy cancels Redshift's statement and fails, as Redshift keeps none of its rows and its transaction is over: catches a copy loop that goes on in an ended transaction")
    func stopped() async throws {
        let connection = RedshiftWaitingConnection()
        let stop = TransferStopSignal()
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            stop.stop()
        }
        let error = await #expect(throws: TransferError.self) {
            _ = try await RedshiftInServerCopy.copy(from: Self.source, to: Self.target, columns: Self.columns, dialect: RedshiftTransferTest.dialect,
                                                    on: connection, stop: stop)
        }
        #expect(error?.message == "The copy was stopped while Amazon Redshift copied the rows, so none of them were kept.")
        #expect(connection.cancelCount == 1 && connection.sentSQL.count == 1)
    }

    @Test("A cluster that can't read across databases says what to do instead; other refusals are Redshift's own words")
    func refusals() async throws {
        let elsewhere = RelationalObjectRef(database: "sales", schema: "public", name: "events")
        let crossing = ScriptedRelationalConnection(database: "dev") { _, _, _ in
            [.message(Scripted.error(#"cross-database reference to database "sales" is not supported"#))]
        }
        let error = await #expect(throws: TransferError.self) {
            _ = try await RedshiftInServerCopy.copy(from: elsewhere, to: Self.target, columns: Self.columns, dialect: RedshiftTransferTest.dialect,
                                                    on: crossing, stop: TransferStopSignal())
        }
        #expect(error?.message == #"Cross-database reference to database "sales" is not supported. Amazon Redshift reads another database’s tables only on RA3 "#
            + "node types and Serverless: copy the table within its own database, or export it and import the file.")
        let refusing = ScriptedRelationalConnection(database: "dev") { _, _, _ in [.message(Scripted.error("permission denied for relation events"))] }
        await #expect(throws: RelationalStatementError.self) {
            _ = try await RedshiftInServerCopy.copy(from: Self.source, to: Self.target, columns: Self.columns, dialect: RedshiftTransferTest.dialect,
                                                    on: refusing, stop: TransferStopSignal())
        }
    }

    @Test("A table whose only columns are IDENTITY columns can't take copied rows, and the copy says so before anything is sent")
    func onlyIdentity() async throws {
        let connection = ScriptedRelationalConnection(database: "dev") { _, _, _ in [Scripted.affected(1)] }
        let error = await #expect(throws: TransferError.self) {
            _ = try await RedshiftInServerCopy.copy(from: Self.source, to: Self.target, columns: [Self.columns[0]], dialect: RedshiftTransferTest.dialect,
                                                    on: connection, stop: TransferStopSignal())
        }
        #expect(error?.message.hasPrefix("dev.public.events_copy’s only columns are IDENTITY columns") == true)
    }

    @Test("Two sessions copy inside Redshift only when they're one session, or work as one user in one namespace: catches a copy that reads another cluster's table of the same name")
    func reachesSame() async throws {
        func session(namespace: String?, user: String) -> RedshiftScriptedSession {
            RedshiftScriptedSession(RedshiftTransferTest.session { sql, _ in
                guard sql == RedshiftInServerCopy.whoSQL else { return nil }
                return Scripted.resultSet(["current_namespace", "current_user"], [[namespace, user]])
            })
        }
        let first = session(namespace: "5a0b6c1e-11aa-4c2b-9d3e-1f2a3b4c5d6e", user: "awsuser")
        #expect(await RedshiftInServerCopy.reachesSame(first, first) && first.scripted.sentSQL.isEmpty)
        #expect(await RedshiftInServerCopy.reachesSame(first, session(namespace: "5a0b6c1e-11aa-4c2b-9d3e-1f2a3b4c5d6e", user: "awsuser")))
        #expect(await !RedshiftInServerCopy.reachesSame(first, session(namespace: "0f9e8d7c-22bb-4c2b-9d3e-1f2a3b4c5d6e", user: "awsuser")))
        #expect(await !RedshiftInServerCopy.reachesSame(first, session(namespace: "5a0b6c1e-11aa-4c2b-9d3e-1f2a3b4c5d6e", user: "loader")))
        #expect(await !RedshiftInServerCopy.reachesSame(session(namespace: nil, user: "awsuser"), session(namespace: nil, user: "awsuser")))
        // Not a Redshift session: not asked at all.
        let other = RedshiftTransferTest.session()
        #expect(await !RedshiftInServerCopy.reachesSame(first, other) && other.sentSQL.isEmpty)
    }

    @Test("Copies from another cluster or workgroup leave IDENTITY columns out for Redshift to number, and a table they make keeps a BY DEFAULT identity as GENERATED BY DEFAULT AS IDENTITY, whose values go in: catches a copied table that refuses its own rows' values")
    func identityBetweenClusters() {
        #expect(!RelationalTransferKind(RedshiftTransferTest.dialect).writesAlwaysIdentity)
        let details = RelationalTableDetails(object: RelationalObject(ref: RedshiftTransferTest.events, kind: .table), columns: [
            RelationalTransferTest.column("id", RedshiftTransferTest.bigint, position: 1, isNullable: false, identity: .always),
            RelationalTransferTest.column("seq", RedshiftTransferTest.bigint, position: 2, isNullable: false, identity: .byDefault),
            RelationalTransferTest.column("note", RedshiftTransferTest.varchar, position: 3),
        ])
        let definition = RelationalTableDefinition(details: details, targetName: "events", maxLength: RedshiftDDL.maxNameBytes)
        let made = definition.columns.map { RedshiftDDL.column($0, names: RedshiftDDLNames()) }
        #expect(made.count == 3 && made[0].contains(" IDENTITY(1, 1)") && !made[0].contains("GENERATED"))
        #expect(made[1].contains(" GENERATED BY DEFAULT AS IDENTITY(1, 1)"))
        let created = RedshiftTransferTest.dialect.createTable(RedshiftTransferTest.events, columns: definition.columns, comment: "")
        #expect(created.first?.contains("\n  id bigint IDENTITY(1, 1) NOT NULL,\n  seq bigint GENERATED BY DEFAULT AS IDENTITY(1, 1) NOT NULL,\n") == true,
                "\(created)")
        #expect(definition.writtenColumns(keepsIdentity: true, writesAlwaysIdentity: false).map(\.name) == ["seq", "note"])
        #expect(definition.writtenColumns(keepsIdentity: false, writesAlwaysIdentity: false).map(\.name) == ["note"])
    }
}
