import Foundation

// MARK: Reading search commands

/// One option of an `FT.SEARCH` or `FT.AGGREGATE` command and the arguments that belong to it.
struct RedisSearchOption: Hashable, Sendable {
    /// The option word in capitals (`RETURN`, `SORTBY`, `REDUCE`…).
    var name: String
    var arguments: [Data]

    func text(_ index: Int) -> String? {
        index < arguments.count ? String(decoding: arguments[index], as: UTF8.self) : nil
    }

    var texts: [String] { arguments.map { String(decoding: $0, as: UTF8.self) } }
}

/// Why a search command’s options couldn’t be read.
struct RedisSearchCommandError: Error, Hashable, Sendable {
    var message: String
}

/// Splits the options of search commands by their grammar, so flags like `WITHSCORES` are found where they are
/// options and not inside a query, a `RETURN` list or a parameter’s value.
enum RedisSearchCommandReading {
    /// A cursor over arguments.
    struct Cursor {
        var arguments: [Data]
        var position = 0

        var isAtEnd: Bool { position >= arguments.count }
        var peekText: String? { isAtEnd ? nil : String(decoding: arguments[position], as: UTF8.self) }

        mutating func next() -> Data? {
            guard !isAtEnd else { return nil }
            defer { position += 1 }
            return arguments[position]
        }

        mutating func take(_ count: Int, for option: String) throws(RedisSearchCommandError) -> [Data] {
            guard count >= 0, position + count <= arguments.count else {
                throw RedisSearchCommandError(message: "\(option) needs \(count) more argument\(count == 1 ? "" : "s").")
            }
            defer { position += count }
            return Array(arguments[position..<(position + count)])
        }

        mutating func takeCount(for option: String) throws(RedisSearchCommandError) -> [Data] {
            guard let first = next(), let count = Int(String(decoding: first, as: UTF8.self)) else {
                throw RedisSearchCommandError(message: "\(option) needs a count of the arguments that follow it.")
            }
            return [first] + (try take(count, for: option))
        }

        mutating func takeIf(_ word: String) -> Bool {
            guard let peekText, peekText.caseInsensitiveCompare(word) == .orderedSame else { return false }
            position += 1
            return true
        }
    }

    static let searchFlags: Set<String> = ["NOCONTENT", "VERBATIM", "NOSTOPWORDS", "WITHSCORES", "WITHPAYLOADS", "WITHSORTKEYS", "INORDER",
                                           "EXPLAINSCORE"]
    static let searchFixed: [String: Int] = ["FILTER": 3, "GEOFILTER": 5, "SLOP": 1, "TIMEOUT": 1, "LANGUAGE": 1, "EXPANDER": 1, "SCORER": 1,
                                             "PAYLOAD": 1, "DIALECT": 1, "FORMAT": 1, "LIMIT": 2]
    static let searchCounted: Set<String> = ["INKEYS", "INFIELDS", "RETURN", "PARAMS"]

    /// The options of `FT.SEARCH`, after the index and the query.
    static func searchOptions(_ arguments: [Data]) throws(RedisSearchCommandError) -> [RedisSearchOption] {
        var cursor = Cursor(arguments: arguments)
        var options: [RedisSearchOption] = []
        while let word = cursor.next().map({ String(decoding: $0, as: UTF8.self).uppercased() }) {
            if searchFlags.contains(word) {
                options.append(RedisSearchOption(name: word, arguments: []))
            } else if let count = searchFixed[word] {
                options.append(RedisSearchOption(name: word, arguments: try cursor.take(count, for: word)))
            } else if searchCounted.contains(word) {
                options.append(RedisSearchOption(name: word, arguments: try cursor.takeCount(for: word)))
            } else if word == "SORTBY" {
                var values = try cursor.take(1, for: word)
                if cursor.takeIf("ASC") { values.append(Data("ASC".utf8)) } else if cursor.takeIf("DESC") { values.append(Data("DESC".utf8)) }
                if cursor.takeIf("WITHCOUNT") { values.append(Data("WITHCOUNT".utf8)) }
                options.append(RedisSearchOption(name: word, arguments: values))
            } else if word == "SUMMARIZE" || word == "HIGHLIGHT" {
                var values: [Data] = []
                while let next = cursor.peekText?.uppercased() {
                    if next == "FIELDS" {
                        _ = cursor.next()
                        values.append(Data("FIELDS".utf8))
                        values += try cursor.takeCount(for: "\(word) FIELDS")
                    } else if word == "SUMMARIZE", next == "FRAGS" || next == "LEN" || next == "SEPARATOR" {
                        _ = cursor.next()
                        values += [Data(next.utf8)] + (try cursor.take(1, for: "\(word) \(next)"))
                    } else if word == "HIGHLIGHT", next == "TAGS" {
                        _ = cursor.next()
                        values += [Data(next.utf8)] + (try cursor.take(2, for: "HIGHLIGHT TAGS"))
                    } else {
                        break
                    }
                }
                options.append(RedisSearchOption(name: word, arguments: values))
            } else {
                throw RedisSearchCommandError(message: "“\(word)” isn’t an option of FT.SEARCH.")
            }
        }
        return options
    }

    /// The options and steps of `FT.AGGREGATE`, after the index and the query, in order. A `GROUPBY`’s reducers
    /// follow it as `REDUCE` options.
    static func aggregateOptions(_ arguments: [Data]) throws(RedisSearchCommandError) -> [RedisSearchOption] {
        var cursor = Cursor(arguments: arguments)
        var options: [RedisSearchOption] = []
        while let word = cursor.next().map({ String(decoding: $0, as: UTF8.self).uppercased() }) {
            switch word {
            case "VERBATIM", "ADDSCORES":
                options.append(RedisSearchOption(name: word, arguments: []))
            case "TIMEOUT", "DIALECT", "SCORER", "FORMAT", "FILTER":
                options.append(RedisSearchOption(name: word, arguments: try cursor.take(1, for: word)))
            case "LIMIT":
                options.append(RedisSearchOption(name: word, arguments: try cursor.take(2, for: word)))
            case "APPLY":
                let expression = try cursor.take(1, for: word)
                guard cursor.takeIf("AS") else { throw RedisSearchCommandError(message: "APPLY needs AS and a name for its result.") }
                options.append(RedisSearchOption(name: word, arguments: expression + (try cursor.take(1, for: "APPLY … AS"))))
            case "LOAD":
                if cursor.peekText == "*" {
                    options.append(RedisSearchOption(name: word, arguments: [try cursor.take(1, for: word)[0]]))
                } else {
                    options.append(RedisSearchOption(name: word, arguments: try cursor.takeCount(for: word)))
                }
            case "PARAMS", "GROUPBY":
                options.append(RedisSearchOption(name: word, arguments: try cursor.takeCount(for: word)))
            case "REDUCE":
                var values = try cursor.take(1, for: word)
                values += try cursor.takeCount(for: "REDUCE")
                if cursor.takeIf("AS") { values += [Data("AS".utf8)] + (try cursor.take(1, for: "REDUCE … AS")) }
                options.append(RedisSearchOption(name: word, arguments: values))
            case "SORTBY":
                var values = try cursor.takeCount(for: word)
                if cursor.takeIf("MAX") { values += [Data("MAX".utf8)] + (try cursor.take(1, for: "SORTBY … MAX")) }
                options.append(RedisSearchOption(name: word, arguments: values))
            case "WITHCURSOR":
                var values: [Data] = []
                while let next = cursor.peekText?.uppercased(), next == "COUNT" || next == "MAXIDLE" {
                    _ = cursor.next()
                    values += [Data(next.utf8)] + (try cursor.take(1, for: "WITHCURSOR \(next)"))
                }
                options.append(RedisSearchOption(name: word, arguments: values))
            default:
                throw RedisSearchCommandError(message: "“\(word)” isn’t an option of FT.AGGREGATE.")
            }
        }
        return options
    }

    /// The equivalent `FT.SEARCH` or `FT.AGGREGATE` arguments (name, index, query, options) of an `FT.PROFILE`
    /// command, and which it profiles; nil when it isn’t one.
    static func profiledCommand(_ arguments: [Data]) -> (kind: String, arguments: [Data])? {
        guard arguments.count >= 5, String(decoding: arguments[0], as: UTF8.self).uppercased() == "FT.PROFILE" else { return nil }
        let kind = String(decoding: arguments[2], as: UTF8.self).uppercased()
        var index = 3
        if String(decoding: arguments[index], as: UTF8.self).uppercased() == "LIMITED" { index += 1 }
        guard index < arguments.count, String(decoding: arguments[index], as: UTF8.self).uppercased() == "QUERY" else { return nil }
        let name = kind == "AGGREGATE" ? "FT.AGGREGATE" : kind == "HYBRID" ? "FT.HYBRID" : "FT.SEARCH"
        return (kind, [Data(name.utf8), arguments[1]] + arguments[(index + 1)...])
    }
}
