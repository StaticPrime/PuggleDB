import Foundation
import Testing
@testable import PuggleDBKit

/// Opens connections over in-memory transports, counting them, and can hold opens until released.
private final class Opener: Sendable {
    private let opened = LockedValue(0)
    private let gate = LockedValue<CheckedContinuation<Void, Never>?>(nil)
    private let holds = LockedValue(false)
    let address = ServerAddress(host: "pool", port: 1)

    var count: Int { opened.value }

    func holdOpens() { holds.set(true) }

    func releaseOpen() {
        holds.set(false)
        gate.withLock { $0?.resume(); $0 = nil }
    }

    func open() async throws -> WireConnection {
        if holds.value {
            await withCheckedContinuation { continuation in gate.set(continuation) }
        }
        let id = opened.withLock { value in
            value += 1
            return value
        }
        let server = ServerDescription(address: address, hello: ["isWritablePrimary": .bool(true), "maxWireVersion": .int32(21)], roundTripTime: .zero)
        let transport = InMemoryTransport(handler: ScriptedServer(), address: address.hostAddress)
        return WireConnection(id: id, server: server, transport: transport, socketTimeout: nil)
    }
}

/// The per-server pool: reuse, limits, a fair queue, and connections that can't be trusted again.
@Suite("Connection pool", .timeLimit(.minutes(1)))
struct ConnectionPoolTests {
    @Test("An idle connection is lent again instead of opening another")
    func reuse() async throws {
        let opener = Opener()
        let pool = ConnectionPool(address: opener.address, maxSize: 3) { try await opener.open() }
        let first = try await pool.checkOut()
        await pool.checkIn(first)
        let second = try await pool.checkOut()
        #expect(second === first)
        #expect(opener.count == 1)
        await pool.checkIn(second)
        #expect(await pool.idleCount == 1)
    }

    @Test("A broken connection is closed when it comes back, not lent again")
    func brokenConnections() async throws {
        let opener = Opener()
        let pool = ConnectionPool(address: opener.address, maxSize: 3) { try await opener.open() }
        let connection = try await pool.checkOut()
        connection.close()
        await pool.checkIn(connection)
        #expect(await pool.openCount == 0)
        let next = try await pool.checkOut()
        #expect(next !== connection)
        #expect(opener.count == 2)
    }

    @Test("At the limit, requests wait first-in, first-out, and get the connection handed back")
    func queue() async throws {
        let opener = Opener()
        let pool = ConnectionPool(address: opener.address, maxSize: 1) { try await opener.open() }
        let held = try await pool.checkOut()
        let order = LockedValue<[Int]>([])
        var waiters: [Task<Void, any Error>] = []
        // Each joins the queue before the next starts.
        for number in 1...3 {
            waiters.append(Task {
                let connection = try await pool.checkOut()
                order.withLock { $0.append(number) }
                await pool.checkIn(connection)
            })
            _ = try await Live.eventually(within: .seconds(5)) { await pool.waitingCount == number }
        }
        await pool.checkIn(held)
        for waiter in waiters { try await waiter.value }
        #expect(order.value == [1, 2, 3])
        #expect(opener.count == 1)
    }

    @Test("A request cancelled while waiting leaves the queue without opening anything")
    func cancelledWaiter() async throws {
        let opener = Opener()
        let pool = ConnectionPool(address: opener.address, maxSize: 1) { try await opener.open() }
        let held = try await pool.checkOut()
        let waiter = Task { try await pool.checkOut() }
        _ = try await Live.eventually(within: .seconds(5)) { await pool.waitingCount == 1 }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiter.value }
        #expect(await pool.waitingCount == 0)
        await pool.checkIn(held)
        #expect(opener.count == 1)
        #expect(await pool.idleCount == 1)
    }

    @Test("After a slot frees, a waiter opens its own connection and no newer request jumps ahead")
    func slotHandOff() async throws {
        let opener = Opener()
        let pool = ConnectionPool(address: opener.address, maxSize: 1) { try await opener.open() }
        let held = try await pool.checkOut()
        let waiter = Task { try await pool.checkOut() }
        _ = try await Live.eventually(within: .seconds(5)) { await pool.waitingCount == 1 }
        held.close()
        await pool.checkIn(held)
        let connection = try await waiter.value
        #expect(connection !== held)
        #expect(await pool.openCount == 1)
        await pool.checkIn(connection)
    }

    @Test("clear() closes idle connections and those lent before it when they come back")
    func clear() async throws {
        let opener = Opener()
        let pool = ConnectionPool(address: opener.address, maxSize: 3) { try await opener.open() }
        let idle = try await pool.checkOut()
        let lent = try await pool.checkOut()
        await pool.checkIn(idle)
        await pool.clear()
        #expect(idle.isBroken)
        await pool.checkIn(lent)
        #expect(lent.isBroken)
        #expect(await pool.openCount == 0)
    }

    @Test("close() closes every connection, fails waiters with CancellationError, and refuses new requests")
    func close() async throws {
        let opener = Opener()
        let pool = ConnectionPool(address: opener.address, maxSize: 1) { try await opener.open() }
        let lent = try await pool.checkOut()
        let waiter = Task { try await pool.checkOut() }
        _ = try await Live.eventually(within: .seconds(5)) { await pool.waitingCount == 1 }
        await pool.close()
        #expect(lent.isBroken)
        await #expect(throws: CancellationError.self) { _ = try await waiter.value }
        await #expect(throws: CancellationError.self) { _ = try await pool.checkOut() }
        await pool.checkIn(lent)
    }

    @Test("A connection that finishes opening after the pool closed is closed, not lent")
    func openAfterClose() async throws {
        let opener = Opener()
        opener.holdOpens()
        let pool = ConnectionPool(address: opener.address, maxSize: 1) { try await opener.open() }
        let request = Task { try await pool.checkOut() }
        _ = try await Live.eventually(within: .seconds(5)) { await pool.openCount == 0 }
        try await Task.sleep(for: .milliseconds(50))
        await pool.close()
        opener.releaseOpen()
        await #expect(throws: CancellationError.self) { _ = try await request.value }
    }
}
