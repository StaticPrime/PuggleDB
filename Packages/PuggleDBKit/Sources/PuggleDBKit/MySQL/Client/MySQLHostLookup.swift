import Foundation
import os

/// Looks up a host’s addresses on this Mac before a MySQL connection opens, so Test Connection’s Looking-up step and
/// the connecting progress (`MySQLConnectProgress.resolving`) say what’s happening, and a name with no address fails
/// with its own sentence before anything is sent. The connection then names the host again, and Network.framework finds
/// the addresses in the system’s cache.
enum MySQLHostLookup {
    /// Looks up `host` with the system’s resolver, honoring the Mac’s DNS and VPN settings, within `limit` (nil: no
    /// limit). Returns its addresses as text, each once, in the resolver’s order. Throws `DatabaseError.connection`:
    /// “Couldn’t find db.example.com: DNS has no address for it.”, or `CancellationError`.
    static func addresses(of host: String, within limit: Duration?) async throws -> [String] {
        let outcome = Outcome()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                outcome.wait(continuation)
                // getaddrinfo blocks, so it runs on a queue of its own rather than on Swift’s cooperative threads.
                DispatchQueue.global(qos: .userInitiated).async {
                    outcome.finish(Result { try lookUpNow(host) })
                }
                if let limit {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit.inSeconds) {
                        outcome.finish(.failure(DatabaseError.connection(message: "Couldn’t look up \(host) within \(limit.wholeSecondsText): DNS didn’t answer.")))
                    }
                }
            }
        } onCancel: {
            outcome.finish(.failure(CancellationError()))
        }
    }

    /// `getaddrinfo` for TCP, any address family; the addresses as numeric text.
    static func lookUpNow(_ host: String) throws -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &list)
        guard status == 0, let list else {
            if status == EAI_NONAME { throw DatabaseError.connection(message: "Couldn’t find \(host): DNS has no address for it.") }
            throw DatabaseError.connection(message: "Couldn’t look up \(host) (\(String(cString: gai_strerror(status)))).")
        }
        defer { freeaddrinfo(list) }
        var addresses: [String] = []
        var entry: UnsafeMutablePointer<addrinfo>? = list
        while let current = entry {
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 {
                let address = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !addresses.contains(address) { addresses.append(address) }
            }
            entry = current.pointee.ai_next
        }
        guard !addresses.isEmpty else { throw DatabaseError.connection(message: "Couldn’t find \(host): DNS has no address for it.") }
        return addresses
    }

    /// What Test Connection’s Looking-up step says once the addresses are found: “Found localhost at 127.0.0.1 and ::1.”
    static func summary(of host: String, _ addresses: [String]) -> String {
        switch addresses.count {
        case 1: "Found \(host) at \(addresses[0])."
        case 2: "Found \(host) at \(addresses[0]) and \(addresses[1])."
        default: "Found \(host) at \(addresses[0]), \(addresses[1]) and \(addresses.count - 2) more."
        }
    }

    /// Resumes the lookup’s continuation once, with the first outcome: the addresses, a failure, the time limit, or a
    /// cancel that may come before the continuation exists.
    private final class Outcome: Sendable {
        private let state = OSAllocatedUnfairLock<(continuation: CheckedContinuation<[String], any Error>?, result: Result<[String], any Error>?, done: Bool)>(
            initialState: (nil, nil, false)
        )

        func wait(_ continuation: CheckedContinuation<[String], any Error>) {
            let ready = state.withLock { state -> Result<[String], any Error>? in
                if let result = state.result {
                    state.result = nil
                    return result
                }
                state.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }

        func finish(_ result: Result<[String], any Error>) {
            let continuation = state.withLock { state -> CheckedContinuation<[String], any Error>? in
                guard !state.done else { return nil }
                state.done = true
                guard let continuation = state.continuation else {
                    state.result = result
                    return nil
                }
                state.continuation = nil
                return continuation
            }
            continuation?.resume(with: result)
        }
    }
}

extension MySQLConnector {
    /// Test Connection’s Looking-up step (`resolving`) and `MySQLConnectProgress.resolving`: the host’s addresses, looked
    /// up on this Mac before the first connection opens, within the connect timeout. Skipped, saying why, when this Mac
    /// doesn’t look the name up: an IP address, a name the SSH server or the proxy looks up, or one a test map sends to
    /// an address of its own. Throws the lookup’s sentence (the step fails with it).
    func lookUpHost(_ host: String, profile: MySQLProfile, steps: StepReporter, progress: (@Sendable (MySQLConnectProgress) -> Void)?) async throws {
        if NetworkTransport.isIPAddress(host) {
            steps.skipped(.resolving, "Not needed: \(host) is an IP address.")
            return
        }
        if profile.usesSSH {
            steps.skipped(.resolving, "Not needed: the SSH server looks up \(host).")
            return
        }
        if profile.proxy != nil {
            steps.skipped(.resolving, "Not needed: the proxy looks up \(host).")
            return
        }
        if NetworkHostOverrides.isActive {
            steps.skipped(.resolving, "Not needed: \(host) goes to an address set for testing.")
            return
        }
        steps.running(.resolving, "Looking up \(host)…")
        progress?(.resolving(host: host))
        let addresses = try await hostLookup(host, Self.connectTimeout(profile))
        steps.succeeded(.resolving, MySQLHostLookup.summary(of: host, addresses))
    }
}
