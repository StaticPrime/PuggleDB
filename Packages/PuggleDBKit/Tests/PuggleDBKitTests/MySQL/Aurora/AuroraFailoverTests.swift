import Foundation
import Network
import Testing
@testable import PuggleDBKit

/// How a failover, a restarting instance and a rotated secret look from a connection, so the client reconnects, waits
/// or reads the secret again, and never loops on a refusal that trying again can’t fix.
@Suite("Aurora failover", .timeLimit(.minutes(1)))
struct AuroraFailoverTests {
    static func gathered(_ number: Int, _ sqlState: String = "HY000") -> RelationalStatementError {
        RelationalStatementError(RelationalMessage(severity: .error, code: sqlState, number: number, message: "error \(number)"))
    }

    @Test("Transport closes and connection-exception SQLSTATEs are lost connections: catches a reset socket not taken for a failover")
    func transportCloses() {
        for error: any Error in [NWError.posix(.ECONNRESET), NWError.posix(.EPIPE), POSIXError(.ENOTCONN), POSIXError(.ETIMEDOUT),
                                 MySQLServerError(code: 2006, message: "MySQL server has gone away"), Self.gathered(2013),
                                 MySQLServerError(code: 1047, sqlState: "08S01", message: "Unknown command"), Self.gathered(1158, "08S01"),
                                 DatabaseError.connection(message: "The connection closed.")] {
            #expect(AuroraFailover.isLostConnection(error) && AuroraFailover.shouldReconnect(after: error), "\(error)")
        }
        for error: any Error in [NWError.posix(.ECONNREFUSED), POSIXError(.ENOENT), MySQLServerError(code: 1064, sqlState: "42000", message: "syntax"),
                                 Self.gathered(1290), CancellationError(), DatabaseError.readOnly] {
            #expect(!AuroraFailover.isLostConnection(error), "\(error)")
        }
    }

    @Test("A refused connection is an instance restarting, so the client keeps trying: catches giving up the moment the old writer goes down")
    func refusedConnections() {
        #expect(AuroraFailover.shouldReconnect(after: NWError.posix(.ECONNREFUSED)) && AuroraFailover.shouldReconnect(after: POSIXError(.ECONNREFUSED)))
        #expect(AuroraFailover.shouldReconnect(after: MySQLServerError(code: 2003, message: "Can’t connect to MySQL server")))
        #expect(!AuroraFailover.shouldReconnect(after: POSIXError(.ENOENT)) && !AuroraFailover.shouldReconnect(after: NWError.dns(-65554)))
    }

    @Test("Read-only refusals reconnect only on a connection meant for the writer, gathered or not: catches a reader endpoint reconnecting forever")
    func readOnly() {
        for number in [1290, 1792, 1836] {
            #expect(AuroraFailover.isReadOnlyAfterFailover(Self.gathered(number)) && AuroraFailover.shouldReconnect(after: Self.gathered(number)))
            #expect(!AuroraFailover.shouldReconnect(after: MySQLServerError(code: number, message: "read only"), expectingWriter: false))
        }
    }

    @Test("Only a refused password reads the secret again, and no access refusal ever reconnects: catches a rotated secret leaving a connection dead")
    func secretRotation() {
        #expect(AuroraFailover.shouldRefetchSecret(after: MySQLServerError(code: 1045, sqlState: "28000", message: "Access denied for user 'admin'@'%'")))
        #expect(AuroraFailover.shouldRefetchSecret(after: Self.gathered(1045, "28000")))
        for error: any Error in [MySQLServerError(code: 1044, message: "no database"), Self.gathered(1142), MySQLServerError(code: 2013, message: "lost"),
                                 Self.gathered(1290), DatabaseError.connection(message: "gone"), CancellationError()] {
            #expect(!AuroraFailover.shouldRefetchSecret(after: error), "\(error)")
        }
        for number in [1044, 1045, 1142, 1227, 1698] {
            #expect(!AuroraFailover.shouldReconnect(after: MySQLServerError(code: number, sqlState: "28000", message: "denied")))
        }
    }
}
