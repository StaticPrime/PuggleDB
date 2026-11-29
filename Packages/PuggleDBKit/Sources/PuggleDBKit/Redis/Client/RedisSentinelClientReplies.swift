import Foundation

/// Reads what sentinels answer.
enum RedisSentinelClientReplies {
    /// The groups in a `SENTINEL MASTERS` reply: one map (or flat array, in RESP2) per group, with `name`, `ip`,
    /// `port`, `flags`, `num-slaves` and `num-other-sentinels`.
    static func groups(from reply: RedisValue) -> [RedisSentinelGroup] {
        (reply.elements ?? []).compactMap { entry in
            guard let name = entry.field("name")?.string, let host = entry.field("ip")?.string,
                  let port = entry.field("port")?.int else { return nil }
            let flags = (entry.field("flags")?.string ?? "").split(separator: ",").map(String.init)
            return RedisSentinelGroup(
                name: name, primary: RedisNode(host: host, port: Int(port), role: .primary),
                replicaCount: entry.field("num-slaves")?.int.map { Int($0) } ?? 0,
                sentinelCount: (entry.field("num-other-sentinels")?.int.map { Int($0) } ?? 0) + 1, flags: flags
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// "Found 1 group: mymaster.", "Found 2 groups: cache and mymaster.", "The sentinel watches no groups yet."
    static func groupsSentence(_ groups: [RedisSentinelGroup]) -> String {
        guard !groups.isEmpty else { return "The sentinel watches no groups yet." }
        let names = groups.map(\.name).formatted(.list(type: .and))
        return groups.count == 1 ? "Found 1 group: \(names)." : "Found \(groups.count) groups: \(names)."
    }
}
