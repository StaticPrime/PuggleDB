import Foundation

/// Python, on the AWS SDK for Python's low-level DynamoDB client, whose values are DynamoDB JSON.
extension DynamoDBQueryCodePrograms {
    static func python(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { PythonQueryCode.string(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        var lines: [String] = ["import boto3"]
        let config = [input.usesFIPS ? "use_fips_endpoint=True" : nil, input.usesDualStack ? "use_dualstack_endpoint=True" : nil].compactMap { $0 }
        if !config.isEmpty { lines.append("from botocore.config import Config") }
        lines.append("")
        if case .executeStatement(let execute) = input.call {
            lines.append("STATEMENT = " + pythonStatement(execute.statement))
            lines.append("")
        }

        var arguments = ["\"dynamodb\""]
        if !input.region.isEmpty { arguments.append("region_name=" + string(input.region)) }
        if let endpoint = input.endpoint { arguments.append("endpoint_url=" + string(endpoint)) }
        if case .placeholder(let id, let secret) = input.keys {
            arguments.append("aws_access_key_id=" + string(id))
            arguments.append("aws_secret_access_key=" + string(secret))
        }
        if !config.isEmpty { arguments.append("config=Config(" + config.joined(separator: ", ") + ")") }
        let maker = if case .profile(let name) = input.keys { "boto3.Session(profile_name=" + string(name) + ").client" } else { "boto3.client" }
        lines.append("client = \(maker)(")
        lines += arguments.map { "    " + $0 + "," }
        lines.append(")")
        lines.append("")

        let start = lines.count
        lines.append("request = {")
        for (name, value) in members {
            let written: [String] = switch value {
            case .string(let text): [name == "Statement" ? "STATEMENT" : string(text)]
            case .bool(let flag): [flag ? "True" : "False"]
            case .int(let number): ["\(number)"]
            case .variable(let variable): [variable]
            case .names(let names): ["{"] + names.map { "        " + string($0.placeholder) + ": " + string($0.name) + "," } + ["    }"]
            case .values(let values): ["{"] + values.map { "        " + string($0.placeholder) + ": " + pythonValue($0.value) + "," } + ["    }"]
            case .parameters(let values): ["["] + values.map { "        " + pythonValue($0) + "," } + ["    ]"]
            }
            lines.append("    " + string(name) + ": " + written[0])
            lines += written.dropFirst()
            lines[lines.count - 1] += ","
        }
        lines += [
            "}",
            "while True:",
            "    reply = client.\(snakeCase(operation))(**request)",
            "    for item in reply.get(\"Items\", []):",
            "        print(item)",
            "    if \"\(paging.reply)\" not in reply:",
            "        break",
            "    request[\"\(paging.request)\"] = reply[\"\(paging.reply)\"]",
        ]
        if let count = segments(input.call) {
            segmentLoop(&lines, start..<lines.count, header: ["for segment in range(\(count)):"], footer: nil, indent: "    ")
        }
        return lines
    }

    /// A value as the low-level client takes it: DynamoDB JSON as a dict, numbers as text, binary data as bytes.
    static func pythonValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { PythonQueryCode.string(text) }
        func bytes(_ data: Data) -> String { "b\"" + escapedBytes(data) + "\"" }
        return switch value {
        case .string(let text): "{\"S\": " + string(text) + "}"
        case .number(let number): "{\"N\": " + string(number.text) + "}"
        case .binary(let data): "{\"B\": " + bytes(data) + "}"
        case .stringSet(let texts): "{\"SS\": [" + texts.map(string).joined(separator: ", ") + "]}"
        case .numberSet(let numbers): "{\"NS\": [" + numbers.map { string($0.text) }.joined(separator: ", ") + "]}"
        case .binarySet(let datas): "{\"BS\": [" + datas.map(bytes).joined(separator: ", ") + "]}"
        case .map(let item): "{\"M\": {" + item.attributes.map { string($0.name) + ": " + pythonValue($0.value) }.joined(separator: ", ") + "}}"
        case .list(let values): "{\"L\": [" + values.map(pythonValue).joined(separator: ", ") + "]}"
        case .null: "{\"NULL\": True}"
        case .bool(let flag): "{\"BOOL\": " + (flag ? "True" : "False") + "}"
        }
    }

    /// A statement of several lines in triple quotes when nothing in it needs an escape; a plain string otherwise.
    private static func pythonStatement(_ statement: String) -> String {
        guard statement.contains("\n"), !statement.contains("\"\"\""), !statement.contains("\\"), !needsEscape(statement) else {
            return PythonQueryCode.string(statement)
        }
        return "\"\"\"\n" + statement + "\n\"\"\""
    }
}
