import Foundation

/// The error replies the sample server sends, worded exactly as Redis words them.
enum RedisSampleError {
    /// An error reply with Redis's whole message.
    static func reply(_ message: String) -> RedisValue { .error(RedisError(message: message)) }

    static let wrongType = reply("WRONGTYPE Operation against a key holding the wrong kind of value")
    static let syntax = reply("ERR syntax error")
    static let notInteger = reply("ERR value is not an integer or out of range")
    static let notFloat = reply("ERR value is not a valid float")
    static let noSuchKey = reply("ERR no such key")
    static let indexOutOfRange = reply("ERR index out of range")
    static let databaseOutOfRange = reply("ERR DB index is out of range")
    static let invalidCursor = reply("ERR invalid cursor")
    static let overflow = reply("ERR increment or decrement would overflow")
    static let notPositive = reply("ERR value is out of range, must be positive")
    static let invalidStreamID = reply("ERR Invalid stream ID specified as stream command argument")
    static let streamKeyMissing = reply("ERR The XGROUP subcommand requires the key to exist. Note that for CREATE you may want to use the MKSTREAM option to create an empty stream automatically.")
    static let jsonWrongKeyType = reply("Existing key has wrong Redis type")

    /// The wrong-number-of-arguments error for a command (or `container|subcommand`).
    static func wrongArity(_ name: String) -> RedisValue {
        reply("ERR wrong number of arguments for '\(name.lowercased())' command")
    }

    /// The invalid-expire-time error for a command.
    static func invalidExpire(_ command: String) -> RedisValue {
        reply("ERR invalid expire time in '\(command.lowercased())' command")
    }

    /// The unknown-subcommand error, naming the subcommand as typed.
    static func unknownSubcommand(_ subcommand: Data, of command: String) -> RedisValue {
        reply("ERR unknown subcommand '\(RedisSampleText.string(subcommand.prefix(128)))'. Try \(command.uppercased()) HELP.")
    }

    /// Redis's answer to a command it doesn't have, listing the first arguments (about 128 characters of them).
    static func unknownCommand(_ arguments: [Data]) -> RedisValue {
        let name = RedisSampleText.string(arguments.first?.prefix(128) ?? Data())
        var listed = ""
        for argument in arguments.dropFirst() {
            guard listed.utf8.count < 128 else { break }
            let budget = 128 - listed.utf8.count
            listed += "'" + RedisSampleText.string(argument.prefix(budget)) + "' "
        }
        guard arguments.count > 1 else { return reply("ERR unknown command '\(name)'") }
        return reply("ERR unknown command '\(name)', with args beginning with: \(listed)")
    }
}

/// Builds replies in the protocol the connection speaks: RESP3's maps, sets, doubles and verbatim strings, or their
/// RESP2 forms (flat arrays and bulk strings).
struct RedisSampleReplyBuilder {
    /// 2 or 3.
    let protocolVersion: Int

    var isRESP3: Bool { protocolVersion == 3 }

    /// A map: RESP3's map, or a flat key, value, key, value… array.
    func map(_ pairs: [(RedisValue, RedisValue)]) -> RedisValue {
        if isRESP3 { return .map(pairs.map { RedisPair(key: $0.0, value: $0.1) }) }
        return .array(pairs.flatMap { [$0.0, $0.1] })
    }

    /// A map with text keys.
    func map(_ pairs: KeyValuePairs<String, RedisValue>) -> RedisValue {
        map(pairs.map { (RedisValue.bulk($0.key), $0.value) })
    }

    /// A map with text keys, in the given order.
    func map(named pairs: [(String, RedisValue)]) -> RedisValue {
        map(pairs.map { (RedisValue.bulk($0.0), $0.1) })
    }

    /// A set: RESP3's set, or an array.
    func set(_ members: [Data]) -> RedisValue {
        let values = members.map { RedisValue.bulk($0) }
        return isRESP3 ? .set(values) : .array(values)
    }

    /// A double: RESP3's double, or its text as a bulk string.
    func double(_ value: Double) -> RedisValue {
        isRESP3 ? .double(value == 0 ? 0 : value) : .bulk(RedisSampleNumbers.data(value))
    }

    /// Text for people (INFO, CLIENT LIST): RESP3's verbatim string, or a bulk string.
    func verbatim(_ text: String) -> RedisValue {
        isRESP3 ? .verbatim(format: "txt", text: text) : .bulk(text)
    }

    /// Members with their scores: pairs in RESP3, or member, score, member, score… in RESP2.
    func withScores(_ entries: [(Data, Double)]) -> RedisValue {
        if isRESP3 { return .array(entries.map { .array([.bulk($0.0), .double($0.1 == 0 ? 0 : $0.1)]) }) }
        return .array(entries.flatMap { [RedisValue.bulk($0.0), .bulk(RedisSampleNumbers.data($0.1))] })
    }

    /// Fields with their values: pairs in RESP3, or field, value… in RESP2 (`HRANDFIELD … WITHVALUES`).
    func pairs(_ entries: [(Data, Data)]) -> RedisValue {
        if isRESP3 { return .array(entries.map { .array([.bulk($0.0), .bulk($0.1)]) }) }
        return .array(entries.flatMap { [RedisValue.bulk($0.0), .bulk($0.1)] })
    }
}

extension RedisValue {
    /// An integer reply from a count.
    static func number(_ value: Int) -> RedisValue { .integer(Int64(value)) }
    /// RESP2's yes or no: 1 or 0.
    static func flag(_ value: Bool) -> RedisValue { .integer(Int64(value ? 1 : 0)) }
    static let okStatus = RedisValue.simple("OK")
    static let emptyArray = RedisValue.array([])
}
