import Foundation
import Testing
@testable import PuggleDBKit

/// The turns SQL Server’s live suites take, without a server: these tests share a count of those running.
private enum SQLServerTurnCount {
    private static let running = LockedValue(0)

    /// Counts the test in while it runs, and tells how many ran beside it.
    static func alone() async throws -> Int {
        let beside = running.withLock { value -> Int in
            value += 1
            return value - 1
        }
        try await Task.sleep(for: .milliseconds(20))
        running.withLock { $0 -= 1 }
        return beside
    }
}

@Suite("SQL Server live turns", .oneAtATime, .timeLimit(.minutes(1)))
struct SQLServerLiveTurnsTests {
    @Test("A live test never runs beside another of its suite: catches tests that fail each other through the server they share", arguments: 0..<8)
    func oneSuite(_ number: Int) async throws {
        #expect(try await SQLServerTurnCount.alone() == 0)
    }
}

@Suite("SQL Server live turns, another suite", .oneAtATime, .timeLimit(.minutes(1)))
struct SQLServerLiveTurnsOtherTests {
    @Test("A live test never runs beside another suite’s: catches the profiler’s suite reading what another sends", arguments: 0..<8)
    func anotherSuite(_ number: Int) async throws {
        #expect(try await SQLServerTurnCount.alone() == 0)
    }
}
