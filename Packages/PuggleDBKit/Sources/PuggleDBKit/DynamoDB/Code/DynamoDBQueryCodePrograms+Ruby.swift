import Foundation

/// Ruby, on the AWS SDK for Ruby's DynamoDB client, with its values as DynamoDB JSON (`simple_attributes: false`)
/// rather than Ruby's own, so every type is sent as written.
extension DynamoDBQueryCodePrograms {
    static func ruby(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { RubyQueryCode.string(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        var lines = ["# Gems: aws-sdk-dynamodb.", "require \"aws-sdk-dynamodb\"", ""]
        if case .executeStatement(let execute) = input.call {
            lines += rubyStatement(execute.statement) + [""]
        }

        var options: [String] = []
        if !input.region.isEmpty { options.append("region: " + string(input.region)) }
        if let endpoint = input.endpoint { options.append("endpoint: " + string(endpoint)) }
        switch input.keys {
        case .found: break
        case .profile(let name): options.append("profile: " + string(name))
        case .placeholder(let id, let secret): options.append("credentials: Aws::Credentials.new(" + string(id) + ", " + string(secret) + ")")
        }
        if input.usesFIPS { options.append("use_fips_endpoint: true") }
        if input.usesDualStack { options.append("use_dualstack_endpoint: true") }
        options.append("simple_attributes: false")
        lines.append("client = Aws::DynamoDB::Client.new(")
        lines += options.enumerated().map { "  " + $0.element + ($0.offset < options.count - 1 ? "," : "") }
        lines += [")", ""]
        let start = lines.count
        lines.append("request = {")
        for (name, value) in members {
            let written: [String] = switch value {
            case .string(let text): [name == "Statement" ? "STATEMENT" : string(text)]
            case .bool(let flag): [flag ? "true" : "false"]
            case .int(let number): ["\(number)"]
            case .variable(let variable): [variable]
            case .names(let names): ["{"] + names.map { "    " + string($0.placeholder) + " => " + string($0.name) + "," } + ["  }"]
            case .values(let values): ["{"] + values.map { "    " + string($0.placeholder) + " => " + rubyValue($0.value) + "," } + ["  }"]
            case .parameters(let values): ["["] + values.map { "    " + rubyValue($0) + "," } + ["  ]"]
            }
            lines.append("  " + snakeCase(name) + ": " + written[0])
            lines += written.dropFirst()
            lines[lines.count - 1] += ","
        }
        let replyMember = snakeCase(paging.reply)
        lines.append("}")
        lines.append("loop do")
        lines.append("  reply = client.\(snakeCase(operation))(request)")
        lines.append("  reply.items.each { |item| p item.transform_values(&:to_h) }")
        if paging.isKey {
            lines.append("  break if reply.\(replyMember).nil? || reply.\(replyMember).empty?")
            lines.append("  request[:\(snakeCase(paging.request))] = reply.\(replyMember).transform_values(&:to_h)")
        } else {
            lines.append("  break if reply.\(replyMember).nil?")
            lines.append("  request[:\(snakeCase(paging.request))] = reply.\(replyMember)")
        }
        lines.append("end")
        if let count = segments(input.call) {
            segmentLoop(&lines, start..<lines.count, header: ["\(count).times do |segment|"], footer: "end", indent: "  ")
        }
        return lines
    }

    /// A value as DynamoDB JSON in a hash: numbers as text, binary data as a binary string.
    static func rubyValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { RubyQueryCode.string(text) }
        func bytes(_ data: Data) -> String { "\"" + escapedBytes(data).replacingOccurrences(of: "#", with: "\\#") + "\".b" }
        return switch value {
        case .string(let text): "{ s: " + string(text) + " }"
        case .number(let number): "{ n: " + string(number.text) + " }"
        case .binary(let data): "{ b: " + bytes(data) + " }"
        case .stringSet(let texts): "{ ss: [" + texts.map(string).joined(separator: ", ") + "] }"
        case .numberSet(let numbers): "{ ns: [" + numbers.map { string($0.text) }.joined(separator: ", ") + "] }"
        case .binarySet(let datas): "{ bs: [" + datas.map(bytes).joined(separator: ", ") + "] }"
        case .map(let item):
            item.isEmpty ? "{ m: {} }" : "{ m: { " + item.attributes.map { string($0.name) + " => " + rubyValue($0.value) }.joined(separator: ", ") + " } }"
        case .list(let values): "{ l: [" + values.map(rubyValue).joined(separator: ", ") + "] }"
        case .null: "{ null: true }"
        case .bool(let flag): "{ bool: " + (flag ? "true" : "false") + " }"
        }
    }

    /// `STATEMENT = …`: a heredoc that reads its text as written for a statement of several lines, when no line of it
    /// would end the heredoc; a string otherwise.
    private static func rubyStatement(_ statement: String) -> [String] {
        let lines = statement.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "PARTIQL" }), !needsEscape(statement) else {
            return ["STATEMENT = " + RubyQueryCode.string(statement)]
        }
        return ["STATEMENT = <<~'PARTIQL'"] + lines.map { $0.isEmpty ? "" : "  " + $0 } + ["PARTIQL"]
    }
}
