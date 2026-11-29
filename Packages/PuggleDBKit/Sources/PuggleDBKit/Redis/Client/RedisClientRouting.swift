import Foundation

/// The commands that go to one node for one unit of a pipeline: the unit itself (a command, or a transaction block
/// that must stay together on one connection), or one slot's share of a multi-key command split across slots.
struct RedisClientPart: Sendable {
    /// The server the commands go to.
    var node: RedisNode
    /// The commands, in order, on one connection.
    var commands: [RedisCommand]
}

/// How a unit's parts' replies become the unit's replies.
enum RedisClientCombine: Sendable {
    /// One part, whose replies are the unit's.
    case whole
    /// Each part's integer reply, added up: DEL, UNLINK, EXISTS and TOUCH split across slots.
    case sum
    /// Each part's array reply put back in the order of the keys (MGET split across slots): for each part, the
    /// positions its elements go to among `count`.
    case gather(positions: [[Int]], count: Int)
}

/// Where a unit goes.
struct RedisClientRouted: Sendable {
    /// The unit's parts, each for one server.
    var parts: [RedisClientPart]
    /// How their replies make the unit's.
    var combine: RedisClientCombine
}

/// Where an error reply says a command should have gone.
enum RedisClientRedirect: Hashable, Sendable {
    /// The slot lives on another node now (`MOVED`), or the sentinels' primary moved (`READONLY` after a failover):
    /// the command goes there, and so does everything after it.
    case moved(RedisNode)
    /// The slot is moving (`ASK`): the command goes there once, after `ASKING` on the same connection.
    case ask(RedisNode)
    /// The slot is moving and its keys are split between two nodes for now (`TRYAGAIN`): the command goes to the same
    /// node again in a moment.
    case again(RedisNode)
}

/// Decides which server each of a session's commands goes to; the session then takes a pooled connection to that
/// server and database. A standalone server takes every command and never redirects; a cluster's router reads slots,
/// splits multi-key commands and follows `MOVED` and `ASK`; the sentinels' router sends everything to the current
/// primary and follows failovers.
protocol RedisClientRouting: Sendable {
    /// The servers behind the session, as known now.
    var topology: RedisTopology { get async }
    /// Whether the servers can change while the session lasts (a cluster, sentinels): when a node can't be reached,
    /// the session asks the router to look again and sends the command where it says.
    var followsTopology: Bool { get }
    /// Where a unit goes: one command, or a transaction block (`WATCH` … `MULTI` … `EXEC`), which stays on one
    /// connection. Throws `DatabaseError` for a unit a cluster can't run (keys in several slots).
    func route(_ unit: [RedisCommand]) async throws -> RedisClientRouted
    /// What an error reply from `node` asks for: a redirect to follow, or nil to return the error as the reply.
    func redirect(for error: RedisError, from node: RedisNode) async -> RedisClientRedirect?
    /// Reads the servers again.
    func refresh() async throws
    /// `node` couldn't be reached, or its connection was lost: the router may read the servers again before the
    /// session tries elsewhere.
    func lost(_ node: RedisNode) async
    /// The router's own description of `node` when commands may go to it, or nil when it isn't (or is no longer) one
    /// of the servers.
    func member(_ node: RedisNode) async -> RedisNode?
    /// The server for work that names none: the server itself, the sentinels' primary, a cluster's first primary.
    var defaultNode: RedisNode? { get async }
    /// Stops whatever the router runs in the background.
    func stop()
}

extension RedisClientRouting {
    func stop() {}
}

/// One server, which takes every command. Errors are returned as they come, `MOVED` and `ASK` from a cluster node
/// reached as standalone too.
struct RedisClientStandaloneRouter: RedisClientRouting {
    /// The server.
    let node: RedisNode

    var topology: RedisTopology {
        get async { .standalone(node) }
    }

    var followsTopology: Bool { false }

    func route(_ unit: [RedisCommand]) async throws -> RedisClientRouted {
        RedisClientRouted(parts: [RedisClientPart(node: node, commands: unit)], combine: .whole)
    }

    func redirect(for error: RedisError, from node: RedisNode) async -> RedisClientRedirect? {
        nil
    }

    func refresh() async throws {}

    func lost(_ node: RedisNode) async {}

    func member(_ node: RedisNode) async -> RedisNode? {
        node.address == self.node.address ? self.node : nil
    }

    var defaultNode: RedisNode? {
        get async { node }
    }
}

/// A pipeline's units: what has to stay together on one connection.
enum RedisClientUnits {
    /// Each command alone, except a transaction, which runs from its `WATCH` or `MULTI` to its `EXEC` or `DISCARD` (or
    /// a `WATCH`'s `UNWATCH`) as one unit.
    static func split(_ commands: [RedisCommand]) -> [[RedisCommand]] {
        var units: [[RedisCommand]] = []
        var block: [RedisCommand]?
        var sawMulti = false
        for command in commands {
            let name = command.name
            if var open = block {
                open.append(command)
                if name == "MULTI" { sawMulti = true }
                if name == "EXEC" || name == "DISCARD" || (name == "UNWATCH" && !sawMulti) {
                    units.append(open)
                    block = nil
                } else {
                    block = open
                }
            } else if name == "WATCH" || name == "MULTI" {
                block = [command]
                sawMulti = name == "MULTI"
            } else {
                units.append([command])
            }
        }
        if let block { units.append(block) }
        return units
    }
}

/// Reads redirects from error replies.
enum RedisClientRedirects {
    /// `MOVED 3999 10.0.0.5:6381` and `ASK 3999 10.0.0.5:6381`: the slot, and the node's host and port. An empty or
    /// unknown host (`:6381`, `?:6381`) means the host of the node that answered.
    static func target(of error: RedisError, from node: RedisNode) -> (slot: Int, host: String, port: Int)? {
        let parts = error.message.split(separator: " ")
        guard parts.count >= 3, let slot = Int(parts[1]), let colon = parts[2].lastIndex(of: ":"),
              let port = Int(parts[2][parts[2].index(after: colon)...]) else { return nil }
        var host = String(parts[2][..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.isEmpty || host == "?" { host = node.host }
        return (slot, host, port)
    }
}
