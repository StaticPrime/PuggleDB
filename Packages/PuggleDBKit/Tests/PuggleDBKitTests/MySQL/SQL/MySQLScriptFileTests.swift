import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL scripts run from a file through the shared script runner, read a little at a time: statements one at a time,
/// `DELIMITER` regions kept across reads, lines counted from the file’s start, read-only refusals.
@Suite("MySQL scripts from files", .timeLimit(.minutes(1)))
struct MySQLScriptFileTests {
    /// A dump-like script: data, a procedure and a trigger under `$$`, an event under `;;`, a dumped trigger in `/*!`
    /// comments, and statements after them.
    static let script = """
    SET NAMES utf8mb4;
    INSERT INTO t VALUES (1, 'a;b'), (2, 'c$$d');
    DELIMITER $$
    DROP PROCEDURE IF EXISTS p$$
    CREATE PROCEDURE p()
    BEGIN
      SELECT 'é';
      SELECT 2;
    END$$
    SELECT 3$$
    DELIMITER ;;
    /*!50003 CREATE*/ /*!50003 TRIGGER trg BEFORE INSERT ON t FOR EACH ROW BEGIN SET NEW.a = 1; END */;;
    CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO BEGIN DELETE FROM t; END ;;
    DELIMITER ;
    SELECT 4;

    """

    @Test("A file read in chunks of any size runs the same statements, each once, at the script’s lines: catches a DELIMITER region broken at a read’s edge")
    func chunkedFile() async throws {
        let whole = try MySQLScript(Self.script).statements
        try await RelationalTransferTest.withFolder { folder in
            let file = try RelationalTransferTest.file("dump.sql", Self.script, in: folder)
            for size in [1, 3, 7, 16, 64, 4096] {
                let session = ScriptedRelationalSession(kind: .auroraMySQL, dialect: MySQLDialect(server: nil), serverDescription: "MySQL 8.0.42",
                                                        serverVersion: "8.0.42", user: "admin") { _, _, _ in [] }
                let lines = LockedValue<[Int]>([])
                let connection = try await session.openConnection(to: "shop")
                var running = RelationalScriptRunning(options: .init(stopsOnError: false), connection: connection, dialect: session.dialect, isReadOnly: false,
                                                      stop: TransferStopSignal(), batch: { result in lines.withLock { $0.append(result.line) } }, progress: { _ in })
                let report = try await running.run(.file(file), chunkSize: size)
                #expect(session.sentSQL == whole.map(\.text), "chunks of \(size)")
                #expect(lines.value == whole.map(\.startLine), "chunks of \(size)")
                #expect(report.failed == 0 && report.documents == whole.count, "chunks of \(size)")
            }
        }
    }

    @Test("A read-only connection refuses a file’s writes without sending them and runs its reads: catches a write in a script slipping through")
    func readOnlyFile() async throws {
        let session = ScriptedRelationalSession(kind: .auroraMySQL, dialect: MySQLDialect(server: nil), isReadOnly: true, defaultDatabase: "shop") { _, _, _ in [] }
        let connection = try await session.openConnection(to: "shop")
        let failures = LockedValue<[String]>([])
        var running = RelationalScriptRunning(options: .init(stopsOnError: false), connection: connection, dialect: session.dialect, isReadOnly: true,
                                              stop: TransferStopSignal(), batch: { result in if let error = result.error { failures.withLock { $0.append(error) } } },
                                              progress: { _ in })
        let report = try await running.run(.text("SELECT 1;\nDELETE FROM t;\nSHOW TABLES;"), chunkSize: 64)
        #expect(session.sentSQL == ["SELECT 1", "SHOW TABLES"])
        #expect(failures.value == ["This connection is read-only, so it can’t run DELETE."] && report.failed == 1)
    }
}
