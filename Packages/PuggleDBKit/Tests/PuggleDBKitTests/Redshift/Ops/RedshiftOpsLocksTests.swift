import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift operations: locks and transactions")
struct RedshiftOpsLocksTests {
    static let columns = ["txn_owner", "txn_db", "xid", "pid", "start_epoch", "lock_mode", "lockable_object_type", "relation", "granted"]
    static let tableLockColumns = ["table_id", "last_commit_epoch", "last_update_epoch", "lock_owner", "lock_owner_pid", "owner_start_epoch",
                                   "owner_end_epoch", "lock_status"]

    /// bob's transaction 9001 holds an exclusive lock on sales (108) and reads returns (109); alice's 9002 waits to write
    /// sales; carol's 9003 reads returns; bob's 9004 waits for a transaction.
    static var transactions: [RelationalEvent] { Scripted.resultSet(columns, transactionRows) }

    static let transactionRows: [RelationalRow] = [
        ["bob", "dev", "9001", "201", OpsScript.epoch(OpsScript.now.addingTimeInterval(-600)), "AccessExclusiveLock", "relation", "108", "t"],
        ["bob", "dev", "9001", "201", OpsScript.epoch(OpsScript.now.addingTimeInterval(-600)), "AccessShareLock", "relation", "109", "t"],
        ["bob", "dev", "9001", "201", OpsScript.epoch(OpsScript.now.addingTimeInterval(-600)), "ExclusiveLock", "transactionid", nil, "t"],
        ["alice", "dev", "9002", "202", OpsScript.epoch(OpsScript.now.addingTimeInterval(-60)), "ShareRowExclusiveLock", "relation", "108", "f"],
        ["alice", "dev", "9002", "202", OpsScript.epoch(OpsScript.now.addingTimeInterval(-60)), "ShareRowExclusiveLock", "relation", "109", "f"],
        ["carol", "dev", "9003", "203", OpsScript.epoch(OpsScript.now.addingTimeInterval(-30)), "AccessShareLock", "relation", "109", "t"],
        ["bob", "dev", "9004", "204", OpsScript.epoch(OpsScript.now), "ShareLock", "transactionid", nil, "f"],
    ]

    @Test("SVV_TRANSACTIONS' rows group into transactions with their locks; STV_LOCKS and table names are read in statements of their own")
    func sql() {
        #expect(RedshiftOpsLocks.transactionsSQL.contains("FROM svv_transactions ORDER BY txn_start, xid"))
        #expect(RedshiftOpsLocks.tableLocksSQL.contains("lock_owner_pid") && RedshiftOpsLocks.tableLocksSQL.contains("FROM stv_locks"))
        #expect(RedshiftOpsLocks.tableNamesSQL([109, 108, 109]) ==
            "SELECT c.oid, n.nspname, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid IN (108, 109)")
        #expect(RedshiftOpsLocks.tableNamesSQL([]) == nil)
        let list = RedshiftOpsLocks.transactions(from: Scripted.result(Self.columns, [
            ["bob", "dev", "1", "10", nil, "AccessShareLock", "relation", "5", "t"], ["bob", "dev", "1", "10", nil, "ExclusiveLock", "transactionid", nil, "t"],
            ["eve", "dev", "2", "11", nil, "ExclusiveLock", "transactionid", nil, "t"],
        ]), excluding: 11)
        #expect(list.count == 1 && list[0].locks.map(\.mode) == ["AccessShareLock", "ExclusiveLock"] && list[0].heldTables.map(\.tableID) == [5])
    }

    @Test("A wait is blocked for certain by an ACCESS EXCLUSIVE holder, likely by a mode that conflicts, and only possibly when no holder's does: catches a reader named as the blocker of a writer it doesn't block")
    func waits() throws {
        let list = RedshiftOpsLocks.transactions(from: Scripted.result(Self.columns, Self.transactionRows))
        let waits = RedshiftOpsLocks.waits(in: list)
        #expect(waits.count == 3)
        let onSales = try #require(waits.first { $0.lock.tableID == 108 })
        #expect(onSales.waiter.transactionID == 9002 && onSales.holders.map(\.transaction.transactionID) == [9001])
        #expect(onSales.holders[0].confidence == .certain && onSales.holders[0].mode == "AccessExclusiveLock")
        let onReturns = try #require(waits.first { $0.lock.tableID == 109 })
        #expect(onReturns.holders.map(\.transaction.transactionID) == [9001, 9003] && onReturns.holders.allSatisfy { $0.confidence == .possible })
        let onTransaction = try #require(waits.first { $0.lock.objectType == "transactionid" })
        #expect(onTransaction.waiter.transactionID == 9004 && onTransaction.holders.isEmpty)
        #expect(RedshiftOpsLocks.confidence(wanted: "ShareRowExclusiveLock", held: "ShareRowExclusiveLock") == .likely)
        #expect(RedshiftOpsLocks.confidence(wanted: "AccessShareLock", held: "ShareRowExclusiveLock") == .possible)
        #expect(RedshiftOpsLocks.confidence(wanted: "SomeNewLock", held: "AccessExclusiveLock") == .certain)
        #expect(RedshiftOpsLocks.modeTitle("ShareRowExclusiveLock") == "Share Row Exclusive")
    }

    @Test("A superuser on a provisioned cluster sees table updates named from PG_CLASS, and which transactions are idle: catches a transaction left open shown as working")
    func superuser() async throws {
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.superusers,
            "FROM svv_transactions": Self.transactions,
            "FROM stv_locks": Scripted.resultSet(Self.tableLockColumns, [
                ["108", nil, OpsScript.epoch(OpsScript.now), "9001", "201", OpsScript.epoch(OpsScript.now.addingTimeInterval(-600)), nil, "Holding write lock    "],
                ["4242", nil, nil, "9001", "201", nil, nil, "Holding delete lock"],
            ]),
            "FROM sys_query_history": Scripted.resultSet(["session_id", "user_id", "query_text"], [["203", "103", "select * from returns"]]),
            "FROM pg_class": Scripted.resultSet(["oid", "nspname", "relname"], [["108", "public", "sales"], ["109", "public", "returns"]]),
        ])
        let snapshot = try await RedshiftOpsLocks.read(on: session, deployment: .provisioned)
        #expect(snapshot.problems.isEmpty && snapshot.tableLocksVisibility == .shown && snapshot.tableLocksVisibility.note.isEmpty)
        #expect(snapshot.tableLocks.map(\.tableName) == ["public.sales", "table 4242"] && snapshot.tableLocks[0].status == "Holding write lock")
        let bob = try #require(snapshot.transactions.first { $0.transactionID == 9001 })
        #expect(bob.activity == .idle && bob.locks.compactMap(\.tableID) == [108, 109] && bob.locks[0].tableName == "public.sales")
        #expect(snapshot.transactions.first { $0.transactionID == 9003 }?.activity == .running("select * from returns"))
        #expect(snapshot.blockingTransactions.map(\.transactionID) == [9001])
        #expect(!snapshot.transactionsMayBeOwnOnly)
        #expect(session.sentSQL.last?.contains("pg_class") == true)
    }

    @Test("A regular user is told plainly that STV_LOCKS is a superuser's, whether it comes back empty or refused, and others' transactions aren't called idle")
    func regularUser() async throws {
        let replies: KeyValuePairs<String, [RelationalEvent]> = [
            "FROM pg_user": OpsScript.users,
            "FROM svv_transactions": Scripted.resultSet(Self.columns, [
                ["alice", "dev", "1", "10", nil, "ExclusiveLock", "transactionid", nil, "t"],
                ["alice", "dev", "2", "11", nil, "ExclusiveLock", "transactionid", nil, "t"],
            ]),
            "FROM stv_locks": Scripted.resultSet(Self.tableLockColumns, []),
            "FROM sys_query_history": Scripted.resultSet(["session_id", "user_id", "query_text"], [["11", "100", "select 1"]]),
        ]
        let snapshot = try await RedshiftOpsLocks.read(on: OpsScript.session(replies), deployment: .provisioned)
        #expect(snapshot.tableLocksVisibility == .superuserOnly && snapshot.tableLocksVisibility.note.contains("Only a superuser"))
        #expect(snapshot.transactions.map(\.activity) == [.idle, .running("select 1")] && snapshot.transactionsMayBeOwnOnly)

        let refused = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "FROM svv_transactions": Scripted.resultSet(Self.columns, [["bob", "dev", "3", "12", nil, "ExclusiveLock", "transactionid", nil, "t"]]),
            "FROM stv_locks": OpsScript.error("42501", "permission denied for relation stv_locks"),
            "FROM sys_query_history": Scripted.resultSet(["session_id", "user_id", "query_text"], []),
        ])
        let other = try await RedshiftOpsLocks.read(on: refused, deployment: .provisioned)
        #expect(other.tableLocksVisibility == .superuserOnly && other.transactions.map(\.activity) == [.unknown])
        #expect(!other.transactionsMayBeOwnOnly, "bob's row shows alice sees others'")
    }

    @Test("On Serverless STV_LOCKS isn't asked for, and the tool says why")
    func serverless() async throws {
        let session = OpsScript.session([
            "FROM pg_user": OpsScript.users,
            "FROM svv_transactions": Scripted.resultSet(Self.columns, []),
            "FROM sys_query_history": OpsScript.error("XX000", "out of luck"),
        ])
        let snapshot = try await RedshiftOpsLocks.read(on: session, deployment: .serverless)
        #expect(snapshot.tableLocksVisibility == .notOnServerless && snapshot.tableLocksVisibility.note.contains("Serverless has no STV_LOCKS"))
        #expect(!session.sentSQL.contains { $0.contains("stv_locks") })
        #expect(snapshot.problems == ["The running statements couldn’t be read, so idle transactions can’t be told apart: out of luck"])
    }
}
