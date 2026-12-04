import Foundation

/// What completions know about the connection: names the app has listed, and field names it has sampled.
public struct ShellCompletionContext: Sendable {
    public var databaseNames: [String]
    /// In the current database.
    public var collectionNames: [String]
    /// By collection name; the app fills a cache in the background, so this returns at once.
    public var fieldNames: @Sendable (String) -> [String]

    public init(
        databaseNames: [String] = [],
        collectionNames: [String] = [],
        fieldNames: @escaping @Sendable (String) -> [String] = { _ in [] }
    ) {
        self.databaseNames = databaseNames
        self.collectionNames = collectionNames
        self.fieldNames = fieldNames
    }
}

/// The completions for a position: the range of the partial word they replace, and the candidates.
public struct ShellCompletions: Sendable {
    /// UTF-16 range of the partial word before the cursor (empty at the cursor when there's none).
    public var range: NSRange
    public var items: [ShellCompletion]

    public init(range: NSRange, items: [ShellCompletion]) {
        self.range = range
        self.items = items
    }
}

public struct ShellCompletion: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case collection, database, field, method, `operator`, constructor, keyword, helper
    }

    /// What replaces the partial word.
    public var text: String
    public var kind: Kind
    /// A short description, such as a method's arguments: "find(filter, projection)".
    public var detail: String?

    public init(text: String, kind: Kind, detail: String? = nil) {
        self.text = text
        self.kind = kind
        self.detail = detail
    }
}

extension MongoShell {
    /// Completions for the text before `cursor` (UTF-16 offset): the range to replace and the candidates.
    ///
    /// After `db.`, collection names and database methods; after `db.<collection>.`, collection methods; after a cursor
    /// (`find(…).`), cursor methods; in a document's key position inside `find(`, `updateOne(`, `$match:` and the like,
    /// the collection's field names, and operators when the word starts with `$`; after `use `, database names; at the
    /// start of a statement, shell commands, `db`, constructors and JavaScript keywords.
    public static func completions(in script: String, cursor: Int, context: ShellCompletionContext) -> ShellCompletions {
        ShellCompleter(script: script, cursor: cursor, context: context).completions()
    }
}

/// Works out what's being typed at the cursor from the tokens before it.
struct ShellCompleter {
    private let units: [UInt16]
    private let cursor: Int
    private let context: ShellCompletionContext
    private let tokens: [JavaScriptTokenizer.Token]

    init(script: String, cursor: Int, context: ShellCompletionContext) {
        let all = Array(script.utf16)
        self.cursor = min(max(cursor, 0), all.count)
        units = Array(all[0..<self.cursor])
        self.context = context
        var lexer = JavaScriptLexer(units)
        tokens = lexer.run().filter { $0.kind != .comment }
    }

    func completions() -> ShellCompletions {
        if let command = commandCompletions() { return command }
        // The partial word: an identifier, or the text of a string the cursor is inside.
        var partial = ""
        var range = NSRange(location: cursor, length: 0)
        var before = tokens[...]
        var inString = false
        if let last = tokens.last, NSMaxRange(last.range) == cursor {
            let text = self.text(last)
            let isString = last.kind == .string || (last.kind == .queryOperator && isQuote(text.utf16.first))
            switch last.kind {
            case .identifier, .keyword, .constructor, .queryOperator:
                if !isString {
                    partial = text
                    range = last.range
                    before = tokens.dropLast()
                } else if !isClosedString(last) {
                    inString = true
                    partial = String(text.dropFirst())
                    range = NSRange(location: last.range.location + 1, length: last.range.length - 1)
                    before = tokens.dropLast()
                }
            case .string:
                if !isClosedString(last) {
                    inString = true
                    partial = String(text.dropFirst())
                    range = NSRange(location: last.range.location + 1, length: last.range.length - 1)
                    before = tokens.dropLast()
                }
            default:
                break
            }
        }
        let candidates = self.candidates(before: Array(before), partial: partial, inString: inString)
        return ShellCompletions(range: range, items: Self.filter(candidates, by: partial))
    }

    // MARK: Shell commands

    /// `use <database>` and `show <what>`, on a line of their own.
    private func commandCompletions() -> ShellCompletions? {
        var lineStart = cursor
        while lineStart > 0, !JavaScriptLexer.isLineTerminator(units[lineStart - 1]) { lineStart -= 1 }
        let line = String(decoding: units[lineStart..<cursor], as: UTF16.self)
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        let words = trimmed.split(separator: " ", omittingEmptySubsequences: false)
        guard words.count == 2, let first = words.first, words[1].allSatisfy({ !$0.isWhitespace }) else { return nil }
        let partial = String(words[1])
        let range = NSRange(location: cursor - partial.utf16.count, length: partial.utf16.count)
        switch first {
        case "use":
            let items = context.databaseNames.map { ShellCompletion(text: $0, kind: .database) }
            return ShellCompletions(range: range, items: Self.filter(items, by: partial))
        case "show":
            let items = Self.showArguments.map { ShellCompletion(text: $0.0, kind: .helper, detail: $0.1) }
            return ShellCompletions(range: range, items: Self.filter(items, by: partial))
        default:
            return nil
        }
    }

    // MARK: Context

    private func candidates(before: [JavaScriptTokenizer.Token], partial: String, inString: Bool) -> [ShellCompletion] {
        guard let previous = before.last else { return inString ? [] : statementStart() }
        let previousText = text(previous)
        if inString {
            return stringCandidates(before: before, partial: partial)
        }
        if previousText == "." || previousText == "?." {
            return memberCandidates(receiver: receiver(endingBefore: before.count - 1, in: before))
        }
        if let object = objectContext(before: before) {
            return objectCandidates(object, partial: partial)
        }
        switch previous.kind {
        case .punctuation where [";", "}", ")"].contains(previousText):
            return lineBreak(before: previous) ? statementStart() : expressionStart()
        case .shellCommand:
            return statementStart()
        case .identifier, .number, .string, .template, .regex, .constructor, .queryOperator:
            return lineBreak(before: previous) ? statementStart() : []
        default:
            return expressionStart()
        }
    }

    private func lineBreak(before token: JavaScriptTokenizer.Token) -> Bool {
        var index = NSMaxRange(token.range)
        while index < units.count {
            if JavaScriptLexer.isLineTerminator(units[index]) { return true }
            index += 1
        }
        return false
    }

    private func statementStart() -> [ShellCompletion] {
        Self.helpers + Self.globals + Self.constructors + Self.statementKeywords
    }

    private func expressionStart() -> [ShellCompletion] {
        Self.globals + Self.constructors + Self.expressionKeywords
    }

    /// Inside a string: a collection's or database's name where one goes, a field name where a key or `$field` goes.
    private func stringCandidates(before: [JavaScriptTokenizer.Token], partial: String) -> [ShellCompletion] {
        guard let previous = before.last else { return [] }
        let previousText = text(previous)
        if previousText == "(", before.count >= 2 {
            switch text(before[before.count - 2]) {
            case "getCollection": return context.collectionNames.map { ShellCompletion(text: $0, kind: .collection) }
            case "getSiblingDB", "getDB": return context.databaseNames.map { ShellCompletion(text: $0, kind: .database) }
            default: break
            }
        }
        if previousText == "[", before.count >= 2, text(before[before.count - 2]) == "db" {
            return context.collectionNames.map { ShellCompletion(text: $0, kind: .collection) }
        }
        guard let object = objectContext(before: before) else { return [] }
        if object.isKey {
            return fieldCandidates(object.collection, quoted: false) + (partial.hasPrefix("$") ? operators(for: object.purpose) : [])
        }
        // A value inside an aggregation: `"$price"`, a field path.
        if partial.hasPrefix("$"), object.purpose != .filter, let collection = object.collection {
            return context.fieldNames(collection).map { ShellCompletion(text: "$" + $0, kind: .field) }
        }
        return []
    }

    // MARK: Members

    /// What a member access is on, read back from the `.`: `db`, a collection, a cursor, or something else.
    private enum Receiver {
        case database
        /// Another database (`db.getSiblingDB(…)`), whose collections completions don't know.
        case otherDatabase
        case collection(String)
        case findCursor
        case aggregationCursor
        case global(String)
        case unknown
    }

    private func memberCandidates(receiver: Receiver) -> [ShellCompletion] {
        switch receiver {
        case .database:
            let collections = context.collectionNames.map { name in
                ShellCompletion(text: Self.isMemberPath(name) ? name : "getCollection(\(ShellSyntaxFormatter.quoted(name)))", kind: .collection)
            }
            return collections + Self.databaseMethods
        case .otherDatabase:
            return Self.databaseMethods
        case .collection:
            return Self.collectionMethods
        case .findCursor:
            return Self.findCursorMethods
        case .aggregationCursor:
            return Self.aggregationCursorMethods
        case .global(let name):
            return Self.globalMembers[name] ?? []
        case .unknown:
            return []
        }
    }

    /// One link of a member chain: `db`, `orders`, `find(…)`, or a collection named in a string (`getCollection("…")`,
    /// `db["…"]`).
    private enum Link: Equatable {
        case name(String)
        case call(String)
        case named(String)
    }

    /// The chain ending at `index`, read backwards: `db.orders.find(…).sort(…)` is db, orders, find(…), sort(…). Nil
    /// when it's anything but names, calls and dots.
    private func chain(endingAt index: Int, in tokens: [JavaScriptTokenizer.Token]) -> [Link]? {
        var links: [Link] = []
        var position = index
        while position >= 0 {
            let token = tokens[position]
            let text = self.text(token)
            if text == ")" {
                guard let open = matchingOpen(of: position, in: tokens), open >= 1, isWord(tokens[open - 1]) else { return nil }
                let name = self.text(tokens[open - 1])
                if name == "getCollection", open + 2 == position, isStringLiteral(tokens[open + 1]) {
                    links.insert(.named(keyText(tokens[open + 1])), at: 0)
                } else {
                    links.insert(.call(name), at: 0)
                }
                position = open - 2
            } else if text == "]" {
                // `db["orders"]`: no dot before the `[`.
                guard let open = matchingOpen(of: position, in: tokens), open + 2 == position, isStringLiteral(tokens[open + 1]) else { return nil }
                links.insert(.named(keyText(tokens[open + 1])), at: 0)
                position = open - 1
                continue
            } else if isWord(token) {
                links.insert(.name(text), at: 0)
                position -= 1
            } else {
                return nil
            }
            guard position >= 0, [".", "?."].contains(self.text(tokens[position])) else { break }
            position -= 1
        }
        return links.isEmpty ? nil : links
    }

    private func isWord(_ token: JavaScriptTokenizer.Token) -> Bool {
        [.identifier, .keyword, .constructor].contains(token.kind)
    }

    private func isStringLiteral(_ token: JavaScriptTokenizer.Token) -> Bool {
        token.kind == .string || (token.kind == .queryOperator && isQuote(text(token).utf16.first))
    }

    /// What the chain before the `.` at `dot` is.
    private func receiver(endingBefore dot: Int, in tokens: [JavaScriptTokenizer.Token]) -> Receiver {
        guard let links = chain(endingAt: dot - 1, in: tokens), let first = links.first else { return .unknown }
        guard first == .name("db") else {
            if links.count == 1, case .name(let name) = first { return .global(name) }
            return .unknown
        }
        guard links.count > 1 else { return .database }
        if links[1] == .call("getSiblingDB") { return links.count == 2 ? .otherDatabase : .unknown }
        guard let collection = collectionName(of: links) else { return .unknown }
        let rest = links.drop { link in
            if case .call = link { return false }
            return true
        }
        guard let method = rest.first, case .call(let methodName) = method else { return .collection(collection) }
        let modifiers = rest.dropFirst().map { link -> String? in
            if case .call(let name) = link { return name }
            return nil
        }
        switch methodName {
        case "find":
            return modifiers.allSatisfy { $0.map(Self.findCursorChainable.contains) == true } ? .findCursor : .unknown
        case "aggregate":
            return modifiers.allSatisfy { $0.map(Self.aggregationCursorChainable.contains) == true } ? .aggregationCursor : .unknown
        default:
            return .unknown
        }
    }

    /// The collection a chain starting at `db` names: the names before its first call, `db.logs.archive` is
    /// logs.archive.
    private func collectionName(of links: [Link]) -> String? {
        guard links.first == .name("db"), links.count >= 2 else { return nil }
        if case .named(let name) = links[1] { return name }
        var names: [String] = []
        for link in links.dropFirst() {
            guard case .name(let name) = link else { break }
            names.append(name)
        }
        return names.isEmpty ? nil : names.joined(separator: ".")
    }

    private func matchingOpen(of close: Int, in tokens: [JavaScriptTokenizer.Token]) -> Int? {
        var depth = 0
        var index = close
        while index >= 0 {
            switch text(tokens[index]) {
            case ")", "]", "}": depth += 1
            case "(", "[", "{":
                depth -= 1
                if depth == 0 { return index }
            default: break
            }
            index -= 1
        }
        return nil
    }

    // MARK: Documents

    /// What a document literal is for, which decides the keys and operators that fit it.
    enum Purpose: Equatable {
        /// A query filter: field names and query operators.
        case filter
        /// An update document's top level: update operators.
        case update
        /// An aggregation stage's top level: stage names.
        case stage
        /// Field names, and aggregation expression operators.
        case fields
        /// A field's condition inside a filter, `{ status: { … } }`: query operators.
        case condition
    }

    private struct ObjectContext {
        var purpose: Purpose
        var collection: String?
        /// The cursor is where a key goes, not a value.
        var isKey: Bool
    }

    /// The innermost document literal the cursor is in, if any, and what it's for.
    private func objectContext(before: [JavaScriptTokenizer.Token]) -> ObjectContext? {
        var depth = 0
        var index = before.count - 1
        var isKey: Bool?
        while index >= 0 {
            let text = self.text(before[index])
            switch text {
            case ")", "]", "}":
                depth += 1
            case "(", "[":
                if depth == 0 { return nil }
                depth -= 1
            case "{":
                if depth == 0 {
                    let key = isKey ?? true
                    guard let purpose = purpose(ofObjectAt: index, in: before) else { return nil }
                    return ObjectContext(purpose: purpose.purpose, collection: purpose.collection, isKey: key)
                }
                depth -= 1
            case ",":
                if depth == 0, isKey == nil { isKey = true }
            case ":":
                if depth == 0, isKey == nil { isKey = false }
            default:
                break
            }
            index -= 1
        }
        return nil
    }

    /// What the `{` at `open` starts: a value of a key, an argument of a call, or an element of an array (a pipeline's
    /// stage, a condition of `$and`).
    private func purpose(ofObjectAt open: Int, in tokens: [JavaScriptTokenizer.Token]) -> (purpose: Purpose, collection: String?)? {
        guard open > 0 else { return nil }
        if text(tokens[open - 1]) == ":" {
            guard open >= 2 else { return nil }
            let key = keyText(tokens[open - 2])
            let outer = enclosingObjectPurpose(of: open - 2, in: tokens)
            let collection = outer?.collection
            if ["$match", "$elemMatch", "$not"].contains(key) { return (.filter, collection) }
            if key.hasPrefix("$") { return (.fields, collection) }
            return outer?.purpose == .filter ? (.condition, collection) : (.fields, collection)
        }
        guard let opener = innermostOpener(before: open, in: tokens) else { return nil }
        switch text(tokens[opener]) {
        case "(":
            guard let call = enclosingCall(of: open, in: tokens) else { return nil }
            switch (call.name, call.argument) {
            case ("find", 0), ("findOne", 0), ("countDocuments", 0), ("count", 0), ("deleteOne", 0), ("deleteMany", 0), ("updateOne", 0),
                 ("updateMany", 0), ("replaceOne", 0), ("findOneAndUpdate", 0), ("findOneAndReplace", 0), ("findOneAndDelete", 0),
                 ("distinct", 1), ("remove", 0):
                return (.filter, call.collection)
            case ("updateOne", 1), ("updateMany", 1), ("findOneAndUpdate", 1):
                return (.update, call.collection)
            case ("aggregate", _):
                return (.stage, call.collection)
            default:
                return (.fields, call.collection)
            }
        case "[":
            guard opener >= 1 else { return nil }
            if text(tokens[opener - 1]) == ":", opener >= 2 {
                let key = keyText(tokens[opener - 2])
                let outer = enclosingObjectPurpose(of: opener - 2, in: tokens)
                return (["$and", "$or", "$nor"].contains(key) ? .filter : .fields, outer?.collection)
            }
            guard let call = enclosingCall(of: opener, in: tokens) else { return nil }
            return (call.name == "aggregate" ? .stage : .fields, call.collection)
        default:
            return nil
        }
    }

    /// The nearest `(`, `[` or `{` before `index` that's still open there.
    private func innermostOpener(before index: Int, in tokens: [JavaScriptTokenizer.Token]) -> Int? {
        var depth = 0
        var position = index - 1
        while position >= 0 {
            switch text(tokens[position]) {
            case ")", "]", "}": depth += 1
            case "(", "[", "{":
                if depth == 0 { return position }
                depth -= 1
            default: break
            }
            position -= 1
        }
        return nil
    }

    private func enclosingObjectPurpose(of index: Int, in tokens: [JavaScriptTokenizer.Token]) -> (purpose: Purpose, collection: String?)? {
        var depth = 0
        var position = index - 1
        while position >= 0 {
            switch text(tokens[position]) {
            case ")", "]", "}": depth += 1
            case "(", "[":
                if depth == 0 { return nil }
                depth -= 1
            case "{":
                if depth == 0 { return purpose(ofObjectAt: position, in: tokens) }
                depth -= 1
            default: break
            }
            position -= 1
        }
        return nil
    }

    /// The call whose argument list holds `index`: its method's name, the argument's position, and the collection when
    /// it's `db.<collection>.<method>(`.
    private func enclosingCall(of index: Int, in tokens: [JavaScriptTokenizer.Token]) -> (name: String, argument: Int, collection: String?)? {
        var depth = 0
        var argument = 0
        var position = index - 1
        while position >= 0 {
            let text = self.text(tokens[position])
            switch text {
            case ")", "]", "}": depth += 1
            case "[", "{":
                if depth == 0 { return nil }
                depth -= 1
            case ",":
                if depth == 0 { argument += 1 }
            case "(":
                if depth > 0 {
                    depth -= 1
                } else {
                    guard position >= 1 else { return nil }
                    let name = self.text(tokens[position - 1])
                    var collection: String?
                    if position >= 2, [".", "?."].contains(self.text(tokens[position - 2])) {
                        collection = collectionOfChain(endingAt: position - 3, in: tokens)
                    }
                    return (name, argument, collection)
                }
            default: break
            }
            position -= 1
        }
        return nil
    }

    /// The collection of a chain ending at `index`: `db.orders` and `db.orders.find(…).sort` both name orders.
    private func collectionOfChain(endingAt index: Int, in tokens: [JavaScriptTokenizer.Token]) -> String? {
        chain(endingAt: index, in: tokens).flatMap(collectionName)
    }

    private func keyText(_ token: JavaScriptTokenizer.Token) -> String {
        let text = self.text(token)
        if token.kind == .string || (token.kind == .queryOperator && isQuote(text.utf16.first)) {
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    private func objectCandidates(_ object: ObjectContext, partial: String) -> [ShellCompletion] {
        guard object.isKey else {
            return expressionStart()
        }
        let typingOperator = partial.hasPrefix("$")
        switch object.purpose {
        case .filter:
            return typingOperator ? Self.queryOperators : fieldCandidates(object.collection, quoted: true)
        case .condition:
            return Self.queryOperators
        case .update:
            return Self.updateOperators
        case .stage:
            return Self.stages
        case .fields:
            return typingOperator ? Self.expressionOperators : fieldCandidates(object.collection, quoted: true)
        }
    }

    private func operators(for purpose: Purpose) -> [ShellCompletion] {
        switch purpose {
        case .filter, .condition: Self.queryOperators
        case .update: Self.updateOperators
        case .stage: Self.stages
        case .fields: Self.expressionOperators
        }
    }

    private func fieldCandidates(_ collection: String?, quoted: Bool) -> [ShellCompletion] {
        guard let collection else { return [] }
        return context.fieldNames(collection).map { name in
            ShellCompletion(text: quoted && !ShellSyntaxFormatter.isIdentifier(name) ? ShellSyntaxFormatter.quoted(name) : name, kind: .field)
        }
    }

    // MARK: Text

    private func text(_ token: JavaScriptTokenizer.Token) -> String {
        String(decoding: units[token.range.location..<min(NSMaxRange(token.range), units.count)], as: UTF16.self)
    }

    private func isQuote(_ unit: UInt16?) -> Bool {
        unit == 0x22 || unit == 0x27
    }

    private func isClosedString(_ token: JavaScriptTokenizer.Token) -> Bool {
        let text = Array(self.text(token).utf16)
        guard text.count >= 2, text.first == text.last else { return false }
        var backslashes = 0
        var index = text.count - 2
        while index > 0, text[index] == 0x5C {
            backslashes += 1
            index -= 1
        }
        return backslashes.isMultiple(of: 2)
    }

    /// A collection name `db.` can be followed by: identifiers joined by dots (`orders`, `system.views`).
    static func isMemberPath(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.allSatisfy { ShellSyntaxFormatter.isIdentifier(String($0)) }
            && !JavaScriptTokenizer.keywords.contains(String(parts[0]))
            && !databaseMethods.contains { $0.text == String(parts[0]) }
    }

    /// Candidates that start with the partial word: those matching its case first, then the rest, each in their order.
    /// Repeats are told apart scalar by scalar, so two names that differ only in how an accent is written (two tables,
    /// collections or fields the server keeps apart) are each offered.
    static func filter(_ candidates: [ShellCompletion], by partial: String) -> [ShellCompletion] {
        var seen: Set<ScalarName> = []
        let unique = candidates.filter { seen.insert(ScalarName($0.text)).inserted }
        guard !partial.isEmpty else { return unique }
        let exact = unique.filter { $0.text.hasPrefix(partial) && !ScalarName.same($0.text, partial) }
        let lowered = partial.lowercased()
        let loose = unique.filter { !$0.text.hasPrefix(partial) && $0.text.lowercased().hasPrefix(lowered) }
        return exact + loose
    }
}
