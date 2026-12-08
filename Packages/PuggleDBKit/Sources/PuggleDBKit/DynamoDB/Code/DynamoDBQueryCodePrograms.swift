import Foundation

/// The programs, one per language. Each makes a DynamoDB client for the profile's region and endpoint with the keys
/// the AWS SDK finds (or DynamoDB local's placeholder key), sends the call, reads every page, and prints each item.
/// What the program can't do the connection's way is said in a comment at the top.
enum DynamoDBQueryCodePrograms {
    typealias Input = DynamoDBQueryCodeInput
    typealias Language = DynamoDBQueryCode.Language

    /// The program in `language`, with its notes in a comment at the top.
    static func program(_ input: Input, language: Language) -> String {
        var notes = input.notes
        let lines: [String] = switch language {
        case .python: python(input, notes: &notes)
        case .javascript: javascript(input, notes: &notes)
        case .java: java(input, notes: &notes)
        case .csharp: csharp(input, notes: &notes)
        case .go: go(input, notes: &notes)
        case .ruby: ruby(input, notes: &notes)
        case .php: php(input, notes: &notes)
        case .rust: rust(input, notes: &notes)
        }
        let prefix = language == .python || language == .ruby ? "# " : "// "
        // A note may hold a name from the connection: every line of it is a comment, and nothing in it ends the comment
        // early (PHP's `?>`) or turns into a line break (Java's `\u000a`).
        var header = notes.commentLines().flatMap { $0.split(whereSeparator: \.isNewline) }.map { line -> String in
            var line = String(line)
            if language == .php { line = line.replacingOccurrences(of: "?>", with: "? >") }
            if language == .java, line.contains("\\u") { line = line.replacingOccurrences(of: "\\", with: "\\\\") }
            return prefix + line
        }
        if !header.isEmpty { header.append("") }
        // PHP's comments go after its opening tag.
        if language == .php { return (["<?php", ""] + header + lines).joined(separator: "\n") + "\n" }
        return (header + lines).joined(separator: "\n") + "\n"
    }

    // MARK: The call's members

    /// A member of the call, by DynamoDB's name, with its value.
    enum Member {
        case string(String)
        case bool(Bool)
        case int(Int)
        /// A number the program keeps in a variable of this name: a parallel Scan's segment.
        case variable(String)
        /// `ExpressionAttributeNames`.
        case names([(placeholder: String, name: String)])
        /// `ExpressionAttributeValues`.
        case values([(placeholder: String, value: DynamoDBValue)])
        /// `Parameters`.
        case parameters([DynamoDBValue])
    }

    /// The call's operation ("ExecuteStatement", "Query", "Scan") and the members it sends, in DynamoDB's order, without
    /// the paging member.
    static func members(_ call: Input.Call) -> (operation: String, members: [(name: String, value: Member)]) {
        switch call {
        case .executeStatement(let execute):
            var members: [(name: String, value: Member)] = [("Statement", .string(execute.statement))]
            if !execute.parameters.isEmpty { members.append(("Parameters", .parameters(execute.parameters))) }
            if execute.consistentRead { members.append(("ConsistentRead", .bool(true))) }
            return ("ExecuteStatement", members)
        case .read(let read):
            var members: [(name: String, value: Member)] = [("TableName", .string(read.tableName))]
            if let index = read.indexName { members.append(("IndexName", .string(index))) }
            if let expression = read.keyConditionExpression { members.append(("KeyConditionExpression", .string(expression))) }
            if let expression = read.filterExpression { members.append(("FilterExpression", .string(expression))) }
            if let expression = read.projectionExpression { members.append(("ProjectionExpression", .string(expression))) }
            if !read.names.isEmpty { members.append(("ExpressionAttributeNames", .names(read.names))) }
            if !read.values.isEmpty { members.append(("ExpressionAttributeValues", .values(read.values))) }
            if read.consistentRead { members.append(("ConsistentRead", .bool(true))) }
            if let forward = read.scanIndexForward { members.append(("ScanIndexForward", .bool(forward))) }
            if let limit = read.limit { members.append(("Limit", .int(limit))) }
            if let segments = read.totalSegments { members += [("Segment", .variable("segment")), ("TotalSegments", .int(segments))] }
            return (read.operationName, members)
        }
    }

    /// A parallel Scan's number of segments, which the program reads one after another; nil for any other call.
    static func segments(_ call: Input.Call) -> Int? {
        if case .read(let read) = call { read.totalSegments } else { nil }
    }

    /// Puts `lines[range]` (the request and the loop that reads its pages) in a loop over a parallel Scan's segments:
    /// `header` before them, `footer` after (none for Python), and each line in between indented by `indent` (blank lines
    /// kept blank).
    static func segmentLoop(_ lines: inout [String], _ range: Range<Int>, header: [String], footer: String?, indent: String) {
        let body = lines[range].map { $0.isEmpty ? $0 : indent + $0 }
        lines.replaceSubrange(range, with: header + body + (footer.map { [$0] } ?? []))
    }

    /// The reply's paging member and the request's: NextToken for ExecuteStatement, LastEvaluatedKey and
    /// ExclusiveStartKey for a Query or a Scan.
    static func paging(_ call: Input.Call) -> (reply: String, request: String, isKey: Bool) {
        switch call {
        case .executeStatement: ("NextToken", "NextToken", false)
        case .read: ("LastEvaluatedKey", "ExclusiveStartKey", true)
        }
    }

    // MARK: Names

    /// A DynamoDB name as the AWS SDKs for Python's resources, Ruby and Rust spell it: `ExclusiveStartKey` as
    /// `exclusive_start_key`.
    static func snakeCase(_ name: String) -> String {
        var result = ""
        let characters = Array(name)
        for (index, character) in characters.enumerated() {
            if character.isUppercase, index > 0,
               characters[index - 1].isLowercase || (index + 1 < characters.count && characters[index + 1].isLowercase && characters[index - 1].isUppercase) {
                result += "_"
            }
            result += character.lowercased()
        }
        return result
    }

    /// A DynamoDB name as the AWS SDK for Java spells its builder's methods: `ExclusiveStartKey` as `exclusiveStartKey`.
    static func camelCase(_ name: String) -> String {
        name.prefix(1).lowercased() + name.dropFirst()
    }

    // MARK: Text

    /// Whether text holds a character a string literal escapes, so it can't go in a raw or multi-line literal as it is.
    static func needsEscape(_ text: String) -> Bool {
        text.unicodeScalars.contains { QueryCodeText.needsEscape($0) && $0 != "\n" && $0 != "\t" }
    }

    /// Bytes as the inside of a string literal with `\xNN` escapes, as Python's bytes, Go's, Ruby's and Rust's byte
    /// strings write them: printable ASCII as it is, except the quote and the backslash.
    static func escapedBytes(_ data: Data) -> String {
        var result = ""
        for byte in data {
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"): result += "\\" + String(UnicodeScalar(byte))
            case 0x20...0x7E: result.unicodeScalars.append(UnicodeScalar(byte))
            default: result += "\\x" + QueryCodeText.hexDigits(byte, width: 2)
            }
        }
        return result
    }
}
