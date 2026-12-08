import Foundation

/// PHP, on the AWS SDK for PHP's DynamoDB client, whose values are DynamoDB JSON as arrays.
extension DynamoDBQueryCodePrograms {
    static func php(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { PHPQueryCode.string(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        var lines = ["// Composer: aws/aws-sdk-php.", "require __DIR__ . '/vendor/autoload.php';", "", "use Aws\\DynamoDb\\DynamoDbClient;", ""]
        if case .executeStatement(let execute) = input.call {
            lines += phpStatement(execute.statement) + [""]
        }

        var options = ["'version' => 'latest'"]
        if !input.region.isEmpty { options.append("'region' => " + string(input.region)) }
        if let endpoint = input.endpoint { options.append("'endpoint' => " + string(endpoint)) }
        switch input.keys {
        case .found: break
        case .profile(let name): options.append("'profile' => " + string(name))
        case .placeholder(let id, let secret): options.append("'credentials' => ['key' => " + string(id) + ", 'secret' => " + string(secret) + "]")
        }
        if input.usesFIPS { options.append("'use_fips_endpoint' => true") }
        if input.usesDualStack { options.append("'use_dual_stack_endpoint' => true") }
        lines.append("$client = new DynamoDbClient([")
        lines += options.map { "    " + $0 + "," }
        lines += ["]);", ""]
        let start = lines.count
        lines.append("$request = [")
        for (name, value) in members {
            let written: [String] = switch value {
            case .string(let text): [name == "Statement" ? "$statement" : string(text)]
            case .bool(let flag): [flag ? "true" : "false"]
            case .int(let number): ["\(number)"]
            case .variable(let variable): ["$" + variable]
            case .names(let names): ["["] + names.map { "        " + string($0.placeholder) + " => " + string($0.name) + "," } + ["    ]"]
            case .values(let values): ["["] + values.map { "        " + string($0.placeholder) + " => " + phpValue($0.value) + "," } + ["    ]"]
            case .parameters(let values): ["["] + values.map { "        " + phpValue($0) + "," } + ["    ]"]
            }
            lines.append("    '" + name + "' => " + written[0])
            lines += written.dropFirst()
            lines[lines.count - 1] += ","
        }
        lines += [
            "];",
            "while (true) {",
            "    $reply = $client->\(camelCase(operation))($request);",
            "    foreach ($reply['Items'] ?? [] as $item) {",
            "        echo json_encode($item, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE), PHP_EOL;",
            "    }",
            "    if (empty($reply['\(paging.reply)'])) {",
            "        break;",
            "    }",
            "    $request['\(paging.request)'] = $reply['\(paging.reply)'];",
            "}",
        ]
        if let count = segments(input.call) {
            segmentLoop(&lines, start..<lines.count, header: ["for ($segment = 0; $segment < \(count); $segment++) {"], footer: "}", indent: "    ")
        }
        return lines
    }

    /// A value as DynamoDB JSON in an array: numbers as text, binary data from base64.
    static func phpValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { PHPQueryCode.string(text) }
        func bytes(_ data: Data) -> String { "base64_decode('" + data.base64EncodedString() + "')" }
        return switch value {
        case .string(let text): "['S' => " + string(text) + "]"
        case .number(let number): "['N' => " + string(number.text) + "]"
        case .binary(let data): "['B' => " + bytes(data) + "]"
        case .stringSet(let texts): "['SS' => [" + texts.map(string).joined(separator: ", ") + "]]"
        case .numberSet(let numbers): "['NS' => [" + numbers.map { string($0.text) }.joined(separator: ", ") + "]]"
        case .binarySet(let datas): "['BS' => [" + datas.map(bytes).joined(separator: ", ") + "]]"
        case .map(let item): "['M' => [" + item.attributes.map { string($0.name) + " => " + phpValue($0.value) }.joined(separator: ", ") + "]]"
        case .list(let values): "['L' => [" + values.map(phpValue).joined(separator: ", ") + "]]"
        case .null: "['NULL' => true]"
        case .bool(let flag): "['BOOL' => " + (flag ? "true" : "false") + "]"
        }
    }

    /// `$statement = …`: a nowdoc for a statement of several lines, when no line of it would end the nowdoc; a string
    /// otherwise.
    private static func phpStatement(_ statement: String) -> [String] {
        let lines = statement.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("PARTIQL") }), !needsEscape(statement) else {
            return ["$statement = " + PHPQueryCode.string(statement) + ";"]
        }
        return ["$statement = <<<'PARTIQL'"] + lines.map(String.init) + ["PARTIQL;"]
    }
}
