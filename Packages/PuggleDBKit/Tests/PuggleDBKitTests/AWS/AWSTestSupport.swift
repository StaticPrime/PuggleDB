import Foundation
@testable import PuggleDBKit

// Shared by every suite that sets PuggleDB’s AWS test hooks; add to it rather than writing another.

/// The test hooks `AWSServiceEndpoints.override` and `NetworkHostOverrides` belong to the whole test process, and suites
/// run in parallel, so one test at a time may hold them: each waits its turn here, has the hooks set as it asks while
/// its body runs, and leaves them cleared. Every test that sets them, reads them, or connects to a fake AWS name goes
/// through `withOverrides` (or `exclusive`, to see them cleared).
enum AWSTestHooks {
    private static let gate = AsyncGate()

    /// Runs `body` while this test alone holds the hooks: AWS requests go to `endpoint` (nil: nowhere set), and the host
    /// map is `hosts`, so every unmapped name under AWS’s domains is refused even when `hosts` is empty. Both are
    /// cleared afterwards, however `body` ends.
    static func withOverrides<T: Sendable>(aws endpoint: URL? = nil, hosts: [String: (host: String, port: Int)] = [:],
                                           _ body: () async throws -> T) async throws -> T {
        await gate.enter()
        AWSServiceEndpoints.override = endpoint
        NetworkHostOverrides.set(hosts)
        do {
            let result = try await body()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    /// Runs `body` while this test alone holds the hooks, with both cleared: what PuggleDB does without them.
    static func exclusive<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await gate.enter()
        AWSServiceEndpoints.override = nil
        NetworkHostOverrides.clear()
        do {
            let result = try await body()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    private static func release() async {
        AWSServiceEndpoints.override = nil
        NetworkHostOverrides.clear()
        await gate.leave()
    }
}

/// A lock for async code that lets one holder in at a time, the others in the order they came.
actor AsyncGate {
    private var isHeld = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Waits until the gate is free, and holds it.
    func enter() async {
        guard isHeld else {
            isHeld = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Lets the next one in, or frees the gate.
    func leave() {
        if waiting.isEmpty {
            isHeld = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
