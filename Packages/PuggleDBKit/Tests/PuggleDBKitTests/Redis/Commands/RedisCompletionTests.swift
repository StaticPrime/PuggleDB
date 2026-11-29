import Foundation
import Testing
@testable import PuggleDBKit

/// Completions and argument hints walked from Redis 8’s real command documentation: command names, subcommands,
/// keywords in any order, keys, Search indexes and fields, comments, continued lines, and the CLI’s Tab names.
@Suite("Redis completions", .timeLimit(.minutes(1)))
struct RedisCompletionTests {
    private static let keys: [RedisKey] = [RedisKey("user:1"), RedisKey("user:2"), RedisKey("user list"), RedisKey(Data([0x75, 0xFF]))]
    private static let context = RedisCompletionContext(
        catalog: RedisCommandCatalogFixtures.redis8,
        keyNames: { prefix in keys.filter { $0.text.hasPrefix(prefix) } },
        indexNames: { ["products", "users idx"] },
        indexFields: { index in
            index == "products" ? [RedisCompletionField(name: "city", type: "TAG"), RedisCompletionField(name: "price", type: "NUMERIC"),
                                   RedisCompletionField(name: "title", type: "TEXT")] : []
        })

    /// Completions with the cursor at the end of the text, or at `|` when the text has one.
    private func complete(_ text: String, context: RedisCompletionContext = context) -> RedisCompletions {
        let cursor = (text as NSString).range(of: "|")
        let clean = text.replacingOccurrences(of: "|", with: "")
        return RedisCompletion.completions(in: clean, cursor: cursor.location == NSNotFound ? (clean as NSString).length : cursor.location,
                                           context: context)
    }

    private func labels(_ text: String) -> [String] { complete(text).items.map(\.label) }

    private func help(_ text: String) -> RedisSignatureHelp? {
        RedisCompletion.signatureHelp(in: text, cursor: (text as NSString).length, catalog: RedisCommandCatalogFixtures.redis8)
    }

    // MARK: Command names

    @Test("At the start of a line, command names that start with the word, inserted in capitals with a space: catches lowercase typing finding nothing")
    func commandNames() {
        let completions = complete("set")
        #expect(completions.range == NSRange(location: 0, length: 3))
        #expect(completions.items.first?.label == "SET")
        #expect(completions.items.first?.text == "SET ")
        #expect(completions.items.first?.kind == .command)
        #expect(completions.items.first?.detail?.hasPrefix("key value [NX | XX") == true)
        #expect(completions.items.first?.summary?.hasPrefix("Sets the string value") == true)
        #expect(completions.items.allSatisfy { $0.label.hasPrefix("SET") })
        #expect(labels("se").prefix(2) == ["SELECT", "SET"])
        #expect(complete("DBSI").items.first?.text == "DBSIZE")
    }

    @Test("Search’s most used commands come first among FT.*, deprecated commands last, internal ones never: catches FT._CREATEIFNX at the top of the list")
    func commandOrder() {
        let names = labels("FT.")
        #expect(Array(names.prefix(5)) == ["FT.SEARCH", "FT.AGGREGATE", "FT.CREATE", "FT.EXPLAIN", "FT.PROFILE"])
        #expect(!names.contains("FT._CREATEIFNX"))
        let geo = labels("GEO")
        #expect(geo.last.map { $0.hasPrefix("GEORADIUS") } == true)
        #expect(complete("GEOR").items.allSatisfy { $0.isDeprecated })
    }

    @Test("A container’s name typed in full offers its subcommands written out, and after a space its subcommand words: catches CLIENT LIST not offered")
    func subcommands() {
        let names = labels("CLIENT")
        #expect(names.first == "CLIENT")
        #expect(names.contains("CLIENT LIST") && names.contains("CLIENT KILL"))
        let words = complete("client ")
        #expect(words.items.contains { $0.text == "LIST" && $0.kind == .subcommand })
        #expect(words.range == NSRange(location: 7, length: 0))
        #expect(labels("CLIENT li") == ["LIST"])
        #expect(complete("CLIENT li").items.first?.detail?.hasPrefix("CLIENT LIST [TYPE") == true)
    }

    @Test("A new line starts a new command, and a leading repeat count is skipped: catches a second line completed as the first’s argument")
    func lines() {
        #expect(labels("SET a 1\nINC").first == "INCR")
        #expect(labels("3 INCRB").first == "INCRBY")
        #expect(labels("[pipeline=1]\nPIN") == ["PING"])
        #expect(labels("[pipel|ine=1]").isEmpty)
    }

    // MARK: Keywords

    @Test("After a command’s required arguments come its keywords, filtered by what’s typed: catches SET’s options missing")
    func keywords() {
        let options = labels("SET k v ")
        for keyword in ["NX", "XX", "GET", "EX", "PX", "EXAT", "PXAT", "KEEPTTL", "IFEQ"] {
            #expect(options.contains(keyword), "missing \(keyword)")
        }
        #expect(labels("SET k v e") == ["EX", "EXAT"])
        let ex = complete("SET k v E").items.first
        #expect(ex?.kind == .keyword)
        #expect(ex?.detail == "EX seconds")
        #expect(labels("SET k ").isEmpty)
    }

    @Test("Options may come in any order, and one already typed isn’t offered again: catches NX hidden after EX 10, or offered twice")
    func optionOrder() {
        let afterExpiry = labels("SET k v EX 10 ")
        #expect(afterExpiry.contains("NX") && afterExpiry.contains("GET"))
        #expect(!afterExpiry.contains("EX"))
        let afterNX = labels("SET k v NX ")
        #expect(!afterNX.contains("NX") && afterNX.contains("EX"))
        // Keywords that may repeat are offered again.
        #expect(labels("SORT k GET a ").contains("GET"))
        let zadd = labels("ZADD z CH ")
        #expect(zadd.contains("NX") && zadd.contains("INCR") && !zadd.contains("CH"))
    }

    @Test("Keywords inside blocks and choices follow their keyword: catches CLIENT LIST TYPE offering nothing")
    func nested() {
        #expect(labels("CLIENT LIST TYPE ") == ["NORMAL", "MASTER", "REPLICA", "PUBSUB"])
        #expect(labels("GEOSEARCH places FROMLONLAT 1 2 BYRADIUS 5 ").sorted() == ["FT", "KM", "M", "MI"])
        #expect(labels("XADD s ").contains("MAXLEN"))
        #expect(labels("XADD s MAXLEN ").contains("~"))
    }

    // MARK: Keys, indexes and fields

    @Test("Wherever an argument is a key, the app’s key names, quoted when they need it: catches keys offered for values, or a key with a space inserted bare")
    func keys() {
        let completions = complete("GET u")
        #expect(completions.items.map(\.label) == ["user:1", "user:2", "user list", "u\\xff"])
        #expect(completions.items.map(\.text) == ["user:1", "user:2", "\"user list\"", "\"u\\xff\""])
        #expect(completions.items.allSatisfy { $0.kind == .key })
        #expect(labels("SET k v").isEmpty)
        #expect(labels("DEL a user:").count == 2)
        // Inside quotes the name goes in as it is, after the opening quote.
        let quoted = complete("GET \"user l")
        #expect(quoted.range == NSRange(location: 5, length: 6))
        #expect(quoted.items.map(\.text) == ["user list"])
    }

    @Test("Without documentation, keys follow COMMAND’s key positions: catches no key completion on Redis 5")
    func keysOnOldServers() {
        let context = RedisCompletionContext(catalog: RedisCommandCatalogFixtures.redis5, keyNames: { _ in [RedisKey("list:a")] })
        #expect(complete("LPUSHX ", context: context).items.map(\.label) == ["list:a"])
        #expect(complete("LPUSHX list:a ", context: context).items.isEmpty)
        // Commands PuggleDB’s grammar covers walk it.
        #expect(complete("SET k v ", context: context).items.map(\.label).contains("NX"))
    }

    @Test("Search commands offer index names where the index goes, except FT.CREATE: catches an existing index offered as a new one’s name")
    func indexes() {
        let completions = complete("FT.SEARCH ")
        #expect(completions.items.map(\.label) == ["products", "users idx"])
        #expect(completions.items.map(\.text) == ["products", "\"users idx\""])
        #expect(completions.items.allSatisfy { $0.kind == .index })
        #expect(labels("FT.SEARCH pro") == ["products"])
        #expect(labels("FT.CREATE ").isEmpty)
        #expect(labels("FT.INFO u") == ["users idx"])
    }

    @Test("After @ a Search command offers the index’s fields; in the query each comes with its type’s syntax to fill in: catches @fields missing from queries")
    func fields() {
        let plain = complete("FT.SEARCH products @c")
        #expect(plain.items.map(\.text) == ["@city"])
        #expect(plain.items.first?.detail == "TAG")
        let query = complete("FT.SEARCH products \"(@p")
        let item = query.items.first
        #expect(item?.text == "(@price:[range]")
        #expect(item.flatMap { found in found.placeholder.map { (found.text as NSString).substring(with: $0) } } == "range")
        #expect(query.range.location == 20)
        #expect(complete("FT.SEARCH products \"@t").items.first?.text == "@title:(term)")
        #expect(complete("FT.SEARCH nosuch @").items.isEmpty)
    }

    @Test("Arguments that take fields offer them bare, and properties with @: catches GROUPBY completed without its @")
    func fieldArguments() {
        #expect(labels("FT.AGGREGATE products * LOAD 1 ").contains("@city"))
        #expect(complete("FT.AGGREGATE products * LOAD 1 ").items.first { $0.kind == .field }?.text == "city")
        #expect(complete("FT.AGGREGATE products * GROUPBY 1 ").items.first { $0.kind == .field }?.text == "@city")
    }

    // MARK: Comments and continued lines

    @Test("Nothing is offered inside a comment: catches keywords popping up while writing a note")
    func comments() {
        #expect(labels("SET a b // N").isEmpty)
        #expect(labels("// SE").isEmpty)
        #expect(labels("// note\nSET").first == "SET")
        #expect(labels("SET url http://x ").contains("NX"))
    }

    @Test("An indented line continues the command above, past comments and blank lines: catches continued arguments completed as commands")
    func continuedLines() {
        #expect(labels("SET k\n    v\n\n    // the expiry\n    E") == ["EX", "EXAT"])
        #expect(labels("SET k v\n    ").contains("NX"))
    }

    // MARK: Argument hints

    @Test("The hint shows the syntax with the argument at the cursor: catches the highlight stuck on the first argument")
    func signatureHelp() throws {
        let start = try #require(help("SET "))
        #expect(start.command == "SET")
        #expect(start.syntax.hasPrefix("SET key value [NX | XX"))
        #expect(start.activeRange.map { (start.syntax as NSString).substring(with: $0) } == "key")
        #expect(help("SET k")?.activeParameter == 0)
        #expect(help("SET k ")?.activeParameter == 1)
        let options = try #require(help("SET k v "))
        #expect(options.activeRange.map { (options.syntax as NSString).substring(with: $0) }?.hasPrefix("[NX | XX") == true)
        let expiry = try #require(help("SET k v EX "))
        #expect(expiry.activeRange.map { (expiry.syntax as NSString).substring(with: $0) }?.hasPrefix("[EX seconds") == true)
        #expect(help("client list type ")?.activeParameter == 0)
        #expect(help("client list type ")?.command == "CLIENT LIST")
        #expect(help("DBSIZE ")?.activeParameter == nil)
        #expect(help("NOSUCH a ") == nil)
        #expect(help("CLIENT")?.syntax == nil)
        #expect(help("CLIENT ")?.syntax == "CLIENT")
    }

    @Test("The remaining syntax is what’s still to type, after the word at the cursor: catches the CLI’s gray hint repeating typed arguments")
    func remainingSyntax() {
        #expect(help("SET ")?.remainingSyntax.hasPrefix("key value [NX") == true)
        #expect(help("SET k")?.remainingSyntax.hasPrefix("value [NX") == true)
        #expect(help("SET k v ")?.remainingSyntax.hasPrefix("[NX | XX") == true)
        #expect(help("GET k ")?.remainingSyntax == "")
    }

    // MARK: The CLI and shared types

    @Test("Tab cycles through command names that start with the text, one-word names first: catches two-word commands missing from Tab")
    func tabNames() {
        let names = RedisCompletion.commandNames(startingWith: "cli", catalog: RedisCommandCatalogFixtures.redis8)
        #expect(names.first == "CLIENT")
        #expect(names.contains("CLIENT LIST"))
        #expect(RedisCompletion.commandNames(startingWith: "client k", catalog: RedisCommandCatalogFixtures.redis8) == ["CLIENT KILL"])
        #expect(!RedisCompletion.commandNames(startingWith: "_", catalog: RedisCommandCatalogFixtures.redis8).contains("_FT.DEBUG"))
    }

    @Test("Completions convert to the Kit’s shared completion type for editors that show it")
    func shared() {
        let shell = complete("GET u").shellCompletions
        #expect(shell.range == NSRange(location: 4, length: 1))
        #expect(shell.items.first == ShellCompletion(text: "user:1", kind: .collection, detail: nil))
        #expect(complete("SE").shellCompletions.items.first?.kind == .method)
    }
}
