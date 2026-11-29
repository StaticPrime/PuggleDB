import Foundation
import Testing
@testable import PuggleDBKit

/// JSON documents: reading values exactly, paths in both syntaxes, replies in every shape, lazy loading one level at
/// a time, edits, making keys, and servers without JSON.
@Suite("Redis JSON documents", .timeLimit(.minutes(1)))
struct RedisJSONDocumentTests {
    typealias F = RedisModuleKeyFixtures
    let key = RedisKey("doc")

    /// A command line as the session records it.
    static func line(_ name: String, _ arguments: String...) -> String {
        RedisCommand(name, arguments: arguments.map { RedisArgument($0) }).description
    }

    // MARK: Values

    @Test("JSON reads with numbers' exact text and members in order: catches big integers rounded through Double")
    func exactValues() throws {
        let value = try RedisJSONDocumentValue(parsing: #"{"big":18446744073709551615,"f":1.50,"e":-2E-7,"z":0,"a":[true,false,null],"b":"x","b":"y"}"#)
        guard case .object(let members) = value else { Issue.record("not an object"); return }
        #expect(members.map(\.name) == ["big", "f", "e", "z", "a", "b", "b"])
        #expect(members[0].value == .number("18446744073709551615"))
        #expect(members[1].value == .number("1.50"))
        #expect(members[1].value.type == .number && members[0].value.type == .integer && members[2].value.type == .number)
        #expect(value.text == #"{"big":18446744073709551615,"f":1.50,"e":-2E-7,"z":0,"a":[true,false,null],"b":"x","b":"y"}"#)
        #expect(value[.member("b")] == .string("x"))
        #expect(value.value(at: RedisJSONPath([.member("a"), .index(2)])) == .null)
        #expect(value.value(at: RedisJSONPath([.member("a"), .index(3)])) == nil)
        #expect(value.count == 7 && RedisJSONDocumentValue.string("é😀").count == 2)
    }

    @Test("Strings read every escape, surrogate pairs included, and write back with only the escapes JSON needs")
    func strings() throws {
        let value = try RedisJSONDocumentValue(parsing: #""q\" b\\ s\/ \b\f\n\r\t \u00e9 \ud83d\ude00 \u0001""#)
        #expect(value == .string("q\" b\\ s/ \u{08}\u{0C}\n\r\t é 😀 \u{01}"))
        #expect(value.text == #""q\" b\\ s/ \b\f\n\r\t é 😀 \u0001""#)
        #expect(try RedisJSONDocumentValue(parsing: value.text) == value)
    }

    @Test("Text that isn't JSON says why and where: catches a bad edit sent to the server", arguments: [
        ("{\"a\":}", 6), ("[1,]", 4), ("{'a':1}", 2), ("01", 2), ("1.", 3), ("-", 2), ("\"open", 6), ("[1] 2", 5), ("nul", 1),
        ("\"\\x\"", 2), ("\"\\ud83d\"", 8), ("\"a\u{01}\"", 3), ("{\"a\" 1}", 6), ("", 1),
    ])
    func invalidJSON(_ text: String, _ position: Int) {
        do {
            _ = try RedisJSONDocumentValue(parsing: text)
            Issue.record("\(text) read as JSON")
        } catch {
            guard case .invalidJSON(_, let at) = error else { Issue.record("wrong error \(error)"); return }
            #expect(at == position, "\(text)")
        }
    }

    @Test("Values nested deeper than any Redis document are refused rather than overflowing the stack")
    func depthLimit() {
        let deep = String(repeating: "[", count: 300) + String(repeating: "]", count: 300)
        #expect(throws: RedisJSONDocumentError.self) { try RedisJSONDocumentValue(parsing: deep) }
        let fine = String(repeating: "[", count: 128) + String(repeating: "]", count: 128)
        #expect((try? RedisJSONDocumentValue(parsing: fine)) != nil)
    }

    @Test("Pretty JSON indents nested values and keeps empty containers on one line")
    func pretty() throws {
        let value = try RedisJSONDocumentValue(parsing: #"{"a":1,"b":[1,{"c":null}],"e":{},"f":[]}"#)
        #expect(value.pretty() == """
            {
              "a": 1,
              "b": [
                1,
                {
                  "c": null
                }
              ],
              "e": {},
              "f": []
            }
            """)
        #expect(RedisJSONDocumentValue.array([.number("1")]).pretty(indent: 4) == "[\n    1\n]")
    }

    // MARK: Paths

    @Test("Paths write plain names after a dot and any other name in brackets with quotes and backslashes escaped: catches $.a.b reaching the wrong member")
    func pathText() {
        let path = RedisJSONPath([.member("store"), .member("a.b"), .index(0), .member("say \"hi\" \\ now"), .member("café"), .member("_x9")])
        #expect(path.text(.jsonPath) == #"$.store["a.b"][0]["say \"hi\" \\ now"]["café"]._x9"#)
        #expect(path.text(.legacy) == #".store["a.b"][0]["say \"hi\" \\ now"]["café"]._x9"#)
        #expect(RedisJSONPath.root.text(.jsonPath) == "$" && RedisJSONPath.root.text(.legacy) == ".")
        #expect(RedisJSONPath([.member("9lives")]).text(.legacy) == #"["9lives"]"#)
        #expect(RedisJSONPath([.index(1)]).text(.legacy) == "[1]")
        #expect(RedisJSONPath([.member("")]).text(.jsonPath) == #"$[""]"#)
        #expect(path.parent?.last == .member("café") && RedisJSONPath.root.parent == nil)
        #expect(RedisJSONPath.root.appending(member: "a").appending(index: 2) == RedisJSONPath([.member("a"), .index(2)]))
    }

    @Test("JSON 2 and later get JSONPath; JSON 1 and unknown versions get legacy paths")
    func syntaxChoice() {
        #expect(RedisJSONPathSyntax(server: F.server(version: RedisVersion(8), protocolVersion: .resp2, jsonVersion: RedisVersion(2, 0, 6), modules: [])) == .jsonPath)
        #expect(RedisJSONPathSyntax(server: F.server(version: RedisVersion(6), protocolVersion: .resp2, jsonVersion: RedisVersion(1, 0, 8), modules: [])) == .legacy)
        #expect(RedisJSONPathSyntax(server: F.server(version: RedisVersion(7), protocolVersion: .resp2, jsonVersion: nil, modules: [])) == .legacy)
    }

    // MARK: Replies

    @Test("JSON.TYPE reads in every shape: RESP2 and RESP3, JSONPath and legacy, and nothing there")
    func typeReplies() {
        #expect(RedisJSONDocuments.type(from: .array([.bulk("object")])) == .object)
        #expect(RedisJSONDocuments.type(from: .array([.array([.bulk("array")])])) == .array)
        #expect(RedisJSONDocuments.type(from: .bulk("integer")) == .integer)
        #expect(RedisJSONDocuments.type(from: .simple("boolean")) == .boolean)
        #expect(RedisJSONDocuments.type(from: .array([])) == nil)
        #expect(RedisJSONDocuments.type(from: .null) == nil)
        #expect(RedisJSONDocuments.length(from: .array([.integer(3)])) == 3)
        #expect(RedisJSONDocuments.length(from: .array([.null])) == nil)
        #expect(RedisJSONDocuments.length(from: .integer(4)) == 4)
        #expect(throws: Never.self) { try RedisJSONDocuments.memberNames(from: .array([.null]), syntax: .jsonPath) }
        #expect((try? RedisJSONDocuments.memberNames(from: .array([.array([.bulk("only")])]), syntax: .jsonPath)) == ["only"])
        #expect((try? RedisJSONDocuments.memberNames(from: .array([.bulk("a"), .bulk("b")]), syntax: .legacy)) == ["a", "b"])
    }

    @Test("Values read from JSONPath arrays and legacy replies; a missing path is nil in both")
    func values() async throws {
        let modern = F.session(replies: [
            Self.line("JSON.GET", "doc", "$.a"): .bulk("[9007199254740993]"),
            Self.line("JSON.GET", "doc", "$.nope"): .bulk("[]"),
            Self.line("JSON.GET", "gone", "$"): .null,
        ])
        let documents = RedisJSONDocuments(session: modern, database: 0)
        #expect(documents.syntax == .jsonPath)
        #expect(try await documents.value(of: key, at: RedisJSONPath([.member("a")])) == .number("9007199254740993"))
        #expect(try await documents.value(of: key, at: RedisJSONPath([.member("nope")])) == nil)
        #expect(try await documents.value(of: RedisKey("gone")) == nil)
        let legacy = F.session(jsonVersion: RedisVersion(1, 0, 8), replies: [
            Self.line("JSON.GET", "doc", ".a"): .bulk("{\"x\":1}"),
            Self.line("JSON.GET", "doc", ".nope"): .error(RedisError(message: "ERR Path '.nope' does not exist")),
            Self.line("JSON.GET", "doc"): .bulk("{\"a\":{\"x\":1}}"),
        ])
        let old = RedisJSONDocuments(session: legacy, database: 0)
        #expect(old.syntax == .legacy)
        #expect(try await old.value(of: key, at: RedisJSONPath([.member("a")])) == .object([RedisJSONDocumentMember(name: "x", value: .number("1"))]))
        #expect(try await old.value(of: key, at: RedisJSONPath([.member("nope")])) == nil)
        #expect(try await old.documentText(of: key) == "{\"a\":{\"x\":1}}")
    }

    // MARK: Lazy loading

    @Test("A small document opens whole; a big one by size or by length opens one level: catches huge documents loaded at once")
    func contentChoice() async throws {
        let small = F.session(replies: [
            Self.line("JSON.TYPE", "doc", "$"): .array([.bulk("object")]),
            Self.line("JSON.DEBUG", "MEMORY", "doc", "$"): .array([.integer(300)]),
            Self.line("JSON.OBJLEN", "doc", "$"): .array([.integer(2)]),
            Self.line("JSON.ARRLEN", "doc", "$"): .array([.null]),
            Self.line("JSON.GET", "doc", "$"): .bulk(#"[{"a":1,"b":"x"}]"#),
        ])
        let whole = try await RedisJSONDocuments(session: small, database: 0).content(of: key)
        #expect(whole == .whole(try RedisJSONDocumentValue(parsing: #"{"a":1,"b":"x"}"#)))

        let big = F.session { line in
            switch line {
            case Self.line("JSON.TYPE", "doc", "$"): .array([.bulk("object")])
            case Self.line("JSON.DEBUG", "MEMORY", "doc", "$"): .array([.integer(5000)])
            case Self.line("JSON.OBJLEN", "doc", "$"): .array([.integer(3)])
            case Self.line("JSON.ARRLEN", "doc", "$"): .array([.null])
            case Self.line("JSON.OBJKEYS", "doc", "$"): .array([.array([.bulk("list"), .bulk("name"), .bulk("n")])])
            case Self.line("JSON.TYPE", "doc", "$.list"): .array([.bulk("array")])
            case Self.line("JSON.TYPE", "doc", "$.name"): .array([.bulk("string")])
            case Self.line("JSON.TYPE", "doc", "$.n"): .array([.bulk("integer")])
            case Self.line("JSON.ARRLEN", "doc", "$.list"): .array([.integer(1000)])
            case Self.line("JSON.STRLEN", "doc", "$.name"): .array([.integer(3)])
            case Self.line("JSON.GET", "doc", "$.name"): .bulk(#"["pug"]"#)
            case Self.line("JSON.GET", "doc", "$.n"): .bulk("[12345678901234567890]")
            default: .error(RedisError(message: "ERR not scripted: \(line)"))
            }
        }
        let content = try await RedisJSONDocuments(session: big, database: 0).content(of: key)
        guard case .level(let level) = content else { Issue.record("loaded whole"); return }
        #expect(level.type == .object && level.childCount == 3)
        #expect(level.children == [
            RedisJSONDocumentChild(path: RedisJSONPath([.member("list")]), type: .array, length: 1000),
            RedisJSONDocumentChild(path: RedisJSONPath([.member("name")]), type: .string, length: 3, value: .string("pug")),
            RedisJSONDocumentChild(path: RedisJSONPath([.member("n")]), type: .integer, value: .number("12345678901234567890")),
        ])
        #expect(level.children[0].name == "list" && level.children[0].index == nil)
        #expect(!big.sentLines.contains(Self.line("JSON.GET", "doc", "$")))
    }

    @Test("A long array opens one level even when its size can't be measured, and loads only the range asked for")
    func lazyArrays() async throws {
        let session = F.session(protocolVersion: .resp3) { line in
            switch line {
            case Self.line("JSON.TYPE", "doc", "$"): return .array([.array([.bulk("array")])])
            case Self.line("JSON.DEBUG", "MEMORY", "doc", "$"): return .error(RedisError(message: "NOPERM no permissions to run the 'json.debug' command"))
            case Self.line("JSON.OBJLEN", "doc", "$"): return .array([.null])
            case Self.line("JSON.ARRLEN", "doc", "$"): return .array([.integer(500)])
            case Self.line("JSON.TYPE", "doc", "$[10]"): return .array([.array([.bulk("number")])])
            case Self.line("JSON.TYPE", "doc", "$[11]"): return .array([.array([.bulk("object")])])
            case Self.line("JSON.GET", "doc", "$[10]"): return .bulk("[1.5]")
            case Self.line("JSON.OBJLEN", "doc", "$[11]"): return .array([.integer(4)])
            default:
                if line.hasPrefix("JSON.TYPE doc $[") { return .array([.array([.bulk("integer")])]) }
                if line.hasPrefix("JSON.GET doc $["), let index = Int(line.dropFirst("JSON.GET doc $[".count).dropLast()) { return .bulk("[\(index)]") }
                return .error(RedisError(message: "ERR not scripted: \(line)"))
            }
        }
        let documents = RedisJSONDocuments(session: session, database: 0)
        guard case .level(let all) = try await documents.content(of: key) else { Issue.record("loaded whole"); return }
        #expect(all.childCount == 500 && all.children.count == 500)
        #expect(all.children[10].value == .number("1.5") && all.children[11].length == 4 && all.children[499].value == .number("499"))
        let level = try await documents.level(of: key, range: 10..<12)
        #expect(level.childCount == 500)
        #expect(level.children.map(\.index) == [10, 11])
        #expect(level.children[0].value == .number("1.5") && level.children[1].length == 4 && level.children[1].value == nil)
        let tail = try await documents.level(of: key, range: 498..<900)
        #expect(tail.children.map(\.index) == [498, 499])
    }

    @Test("A server without JSON.DEBUG is judged by length alone rather than called unavailable: catches documents unreadable where the command is renamed away")
    func noDebugCommand() async throws {
        let session = F.session(replies: [
            Self.line("JSON.TYPE", "doc", "$"): .array([.bulk("object")]),
            Self.line("JSON.DEBUG", "MEMORY", "doc", "$"): F.unknownCommand("JSON.DEBUG"),
            Self.line("JSON.OBJLEN", "doc", "$"): .array([.integer(1)]),
            Self.line("JSON.ARRLEN", "doc", "$"): .array([.null]),
            Self.line("JSON.GET", "doc", "$"): .bulk(#"[{"a":1}]"#),
        ])
        #expect(try await RedisJSONDocuments(session: session, database: 0).content(of: key) == .whole(.object([RedisJSONDocumentMember(name: "a", value: .number("1"))])))
    }

    @Test("Opening a scalar loads it, and a missing key says nothing is there")
    func scalarsAndMissing() async throws {
        let session = F.session(jsonVersion: RedisVersion(1, 0, 8), replies: [
            Self.line("JSON.TYPE", "doc", "."): .bulk("string"),
            Self.line("JSON.DEBUG", "MEMORY", "doc", "."): .integer(40),
            Self.line("JSON.OBJLEN", "doc", "."): .error(RedisError(message: "WRONGTYPE wrong type of path value - expected object")),
            Self.line("JSON.ARRLEN", "doc", "."): .error(RedisError(message: "ERR wrong type")),
            Self.line("JSON.GET", "doc", "."): .bulk("\"hello\""),
            Self.line("JSON.TYPE", "gone", "."): .null,
            Self.line("JSON.DEBUG", "MEMORY", "gone", "."): .null,
            Self.line("JSON.OBJLEN", "gone", "."): .null,
            Self.line("JSON.ARRLEN", "gone", "."): .null,
        ])
        let documents = RedisJSONDocuments(session: session, database: 0)
        #expect(try await documents.content(of: key) == .whole(.string("hello")))
        await #expect(throws: RedisJSONDocumentError.notFound(.root)) { try await documents.content(of: RedisKey("gone")) }
    }

    // MARK: Editing

    @Test("JSON.SET writes compact JSON with NX or XX, and false means nothing was written; bad JSON never leaves")
    func setting() async throws {
        let session = F.session(replies: [
            Self.line("JSON.SET", "doc", #"$["a.b"]"#, #"{"x":[1,2]}"#): .ok,
            Self.line("JSON.SET", "doc", "$.n", "1", "NX"): .null,
            Self.line("JSON.SET", "doc", "$.n", "2", "XX"): .ok,
        ])
        let documents = RedisJSONDocuments(session: session, database: 0)
        #expect(try await documents.set(json: "{ \"x\": [1, 2] }", at: RedisJSONPath([.member("a.b")]), in: key))
        #expect(try await !documents.set(.number("1"), at: RedisJSONPath([.member("n")]), in: key, condition: .ifMissing))
        #expect(try await documents.set(.number("2"), at: RedisJSONPath([.member("n")]), in: key, condition: .ifExisting))
        await #expect(throws: RedisJSONDocumentError.self) { try await documents.set(json: "{bad", in: key) }
        #expect(session.sentLines.count == 3)
    }

    @Test("Deleting at the root reports the key gone; deleting a member doesn't: catches a deleted key left in the list")
    func deleting() async throws {
        let session = F.session(replies: [
            Self.line("JSON.DEL", "doc", "$"): .integer(1),
            "EXISTS doc": .integer(0),
            Self.line("JSON.DEL", "other", "$.a"): .integer(1),
            "EXISTS other": .integer(1),
        ])
        let documents = RedisJSONDocuments(session: session, database: 0)
        #expect(try await documents.delete(at: .root, in: key) == RedisJSONDocumentRemoval(removed: 1, keyDeleted: true))
        #expect(try await documents.delete(at: RedisJSONPath([.member("a")]), in: RedisKey("other")) == RedisJSONDocumentRemoval(removed: 1, keyDeleted: false))
    }

    @Test("Appending and inserting return the array's new length, and say when the value isn't an array")
    func arrays() async throws {
        let session = F.session(replies: [
            Self.line("JSON.ARRAPPEND", "doc", "$.list", "3", #""x""#): .array([.integer(5)]),
            Self.line("JSON.ARRINSERT", "doc", "$.list", "0", "0"): .array([.integer(6)]),
            Self.line("JSON.ARRAPPEND", "doc", "$.s", "3"): .array([.null]),
        ])
        let documents = RedisJSONDocuments(session: session, database: 0)
        let list = RedisJSONPath([.member("list")])
        #expect(try await documents.append([.number("3"), .string("x")], toArrayAt: list, in: key) == 5)
        #expect(try await documents.insert([.number("0")], intoArrayAt: list, before: 0, in: key) == 6)
        await #expect(throws: RedisJSONDocumentError.wrongType(RedisJSONPath([.member("s")]), expected: .array)) {
            try await documents.append([.number("3")], toArrayAt: RedisJSONPath([.member("s")]), in: key)
        }
    }

    @Test("Adding to a number reads RESP2 JSONPath text, legacy text and RESP3 arrays, and refuses an amount that isn't a number")
    func incrementing() async throws {
        let path = RedisJSONPath([.member("n")])
        let modern = F.session(replies: [Self.line("JSON.NUMINCRBY", "doc", "$.n", "2"): .bulk("[3]")])
        #expect(try await RedisJSONDocuments(session: modern, database: 0).incrementNumber(at: path, in: key, by: "2") == .number("3"))
        let legacy = F.session(jsonVersion: RedisVersion(1, 0, 8), replies: [Self.line("JSON.NUMINCRBY", "doc", ".n", "1.5"): .bulk("6.5")])
        #expect(try await RedisJSONDocuments(session: legacy, database: 0).incrementNumber(at: path, in: key, by: " 1.5 ") == .number("6.5"))
        let resp3 = F.session(protocolVersion: .resp3, replies: [Self.line("JSON.NUMINCRBY", "doc", "$.n", "2"): .array([.integer(5)])])
        #expect(try await RedisJSONDocuments(session: resp3, database: 0).incrementNumber(at: path, in: key, by: "2") == .number("5"))
        let notNumber = F.session(replies: [Self.line("JSON.NUMINCRBY", "doc", "$.n", "2"): .bulk("[null]")])
        await #expect(throws: RedisJSONDocumentError.wrongType(path, expected: .number)) {
            try await RedisJSONDocuments(session: notNumber, database: 0).incrementNumber(at: path, in: key, by: "2")
        }
        await #expect(throws: RedisJSONDocumentError.invalidNumber("two")) {
            try await RedisJSONDocuments(session: modern, database: 0).incrementNumber(at: path, in: key, by: "two")
        }
    }

    @Test("Making a JSON key checks the name, writes with NX at the root, then sets the TTL and reports a refused EXPIRE")
    func creating() async throws {
        let session = F.session(replies: [
            "EXISTS doc": .integer(0),
            Self.line("JSON.SET", "doc", "$", #"{"a":1}"#, "NX"): .ok,
            "EXPIRE doc 30": .error(RedisError(message: "NOPERM this user has no permissions to run the 'expire' command")),
            "EXISTS taken": .integer(1),
            "EXISTS raced": .integer(0),
            Self.line("JSON.SET", "raced", "$", "1", "NX"): .null,
            "EXISTS legacy": .integer(0),
        ])
        let documents = RedisJSONDocuments(session: session, database: 0)
        let created = try await documents.create(key, json: #"{"a": 1}"#, ttl: 30)
        #expect(created.expiryError?.code == "NOPERM")
        await #expect(throws: RedisJSONDocumentError.keyExists(RedisKey("taken"))) { try await documents.create(RedisKey("taken"), value: .number("1")) }
        await #expect(throws: RedisJSONDocumentError.keyExists(RedisKey("raced"))) { try await documents.create(RedisKey("raced"), value: .number("1")) }
        await #expect(throws: RedisJSONDocumentError.self) { try await documents.create(RedisKey("x"), value: .null, ttl: -1) }
        let legacy = F.session(jsonVersion: RedisVersion(1, 0, 8), replies: ["EXISTS doc": .integer(0), Self.line("JSON.SET", "doc", ".", "[]", "NX"): .ok])
        #expect(try await RedisJSONDocuments(session: legacy, database: 0).create(key, value: .array([])) == RedisJSONDocumentCreation())
    }

    @Test("A server without JSON says so instead of 'unknown command': catches the module-missing case shown as a raw error")
    func unavailable() async throws {
        let session = F.session(jsonVersion: nil) { line in
            line.hasPrefix("EXISTS") ? .integer(0) : F.unknownCommand(String(line.prefix { $0 != " " }))
        }
        let documents = RedisJSONDocuments(session: session, database: 0)
        await #expect(throws: RedisJSONDocumentError.unavailable) { try await documents.type(of: key) }
        await #expect(throws: RedisJSONDocumentError.unavailable) { try await documents.content(of: key) }
        await #expect(throws: RedisJSONDocumentError.unavailable) { try await documents.delete(at: .root, in: key) }
        await #expect(throws: RedisJSONDocumentError.unavailable) { try await documents.create(key, value: .null) }
    }
}
