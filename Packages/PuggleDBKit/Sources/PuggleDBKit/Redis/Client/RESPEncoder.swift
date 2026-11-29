import Foundation

/// Writes RESP: commands as arrays of bulk strings, the way every Redis client sends them, and replies in either
/// protocol (for servers in tests).
enum RESPEncoder {
    /// One command: `*<count>` then each argument as `$<length>` and its bytes.
    static func command(_ command: RedisCommand, into bytes: inout [UInt8]) {
        header(UInt8(ascii: "*"), command.arguments.count, into: &bytes)
        for argument in command.arguments {
            header(UInt8(ascii: "$"), argument.count, into: &bytes)
            bytes.append(contentsOf: argument)
            bytes.append(contentsOf: crlf)
        }
    }

    /// Commands written one after another, as a pipeline sends them.
    static func commands(_ commands: [RedisCommand]) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(commands.reduce(0) { total, command in
            total + 16 + command.arguments.reduce(0) { $0 + $1.count + 16 }
        })
        for command in commands {
            self.command(command, into: &bytes)
        }
        return bytes
    }

    /// A reply as a server writes it. In RESP2, RESP3's types become what a RESP2 server sends instead: a map a flat
    /// array of keys and values, a set or push an array, a double, big number or verbatim string a bulk string, a
    /// boolean the integer 1 or 0, and null a null bulk string.
    static func reply(_ value: RedisValue, protocol version: RedisProtocolVersion, into bytes: inout [UInt8]) {
        let resp3 = version == .resp3
        switch value {
        case .simple(let text):
            line(UInt8(ascii: "+"), text, into: &bytes)
        case .error(let error):
            if resp3, error.message.contains(where: { $0 == "\r" || $0 == "\n" }) {
                blob(UInt8(ascii: "!"), Data(error.message.utf8), into: &bytes)
            } else {
                line(UInt8(ascii: "-"), error.message.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " "), into: &bytes)
            }
        case .integer(let number):
            line(UInt8(ascii: ":"), String(number), into: &bytes)
        case .bulk(let data):
            blob(UInt8(ascii: "$"), data, into: &bytes)
        case .null:
            if resp3 { line(UInt8(ascii: "_"), "", into: &bytes) } else { line(UInt8(ascii: "$"), "-1", into: &bytes) }
        case .array(let values):
            aggregate(UInt8(ascii: "*"), values, version: version, into: &bytes)
        case .double(let number):
            let text = number.isNaN ? "nan" : number == .infinity ? "inf" : number == -.infinity ? "-inf" : "\(number)"
            if resp3 { line(UInt8(ascii: ","), text, into: &bytes) } else { blob(UInt8(ascii: "$"), Data(RedisArgument.text(number).utf8), into: &bytes) }
        case .boolean(let flag):
            if resp3 { line(UInt8(ascii: "#"), flag ? "t" : "f", into: &bytes) } else { line(UInt8(ascii: ":"), flag ? "1" : "0", into: &bytes) }
        case .bigNumber(let digits):
            if resp3 { line(UInt8(ascii: "("), digits, into: &bytes) } else { blob(UInt8(ascii: "$"), Data(digits.utf8), into: &bytes) }
        case .verbatim(let format, let text):
            if resp3 {
                blob(UInt8(ascii: "="), Data((format.padding(toLength: 3, withPad: " ", startingAt: 0) + ":" + text).utf8), into: &bytes)
            } else {
                blob(UInt8(ascii: "$"), Data(text.utf8), into: &bytes)
            }
        case .map(let pairs):
            if resp3 {
                header(UInt8(ascii: "%"), pairs.count, into: &bytes)
                for pair in pairs {
                    reply(pair.key, protocol: version, into: &bytes)
                    reply(pair.value, protocol: version, into: &bytes)
                }
            } else {
                aggregate(UInt8(ascii: "*"), pairs.flatMap { [$0.key, $0.value] }, version: version, into: &bytes)
            }
        case .set(let values):
            aggregate(resp3 ? UInt8(ascii: "~") : UInt8(ascii: "*"), values, version: version, into: &bytes)
        case .push(let values):
            aggregate(resp3 ? UInt8(ascii: ">") : UInt8(ascii: "*"), values, version: version, into: &bytes)
        }
    }

    /// A reply as a server writes it, as bytes of its own.
    static func reply(_ value: RedisValue, protocol version: RedisProtocolVersion) -> [UInt8] {
        var bytes: [UInt8] = []
        reply(value, protocol: version, into: &bytes)
        return bytes
    }

    // MARK: Pieces

    private static let crlf: [UInt8] = [0x0D, 0x0A]

    private static func header(_ type: UInt8, _ count: Int, into bytes: inout [UInt8]) {
        bytes.append(type)
        bytes.append(contentsOf: String(count).utf8)
        bytes.append(contentsOf: crlf)
    }

    private static func line(_ type: UInt8, _ text: String, into bytes: inout [UInt8]) {
        bytes.append(type)
        bytes.append(contentsOf: text.utf8)
        bytes.append(contentsOf: crlf)
    }

    private static func blob(_ type: UInt8, _ data: Data, into bytes: inout [UInt8]) {
        header(type, data.count, into: &bytes)
        bytes.append(contentsOf: data)
        bytes.append(contentsOf: crlf)
    }

    private static func aggregate(_ type: UInt8, _ values: [RedisValue], version: RedisProtocolVersion, into bytes: inout [UInt8]) {
        header(type, values.count, into: &bytes)
        for value in values {
            reply(value, protocol: version, into: &bytes)
        }
    }
}
