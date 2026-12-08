import Foundation

/// JavaScript on Node.js, on the AWS SDK for JavaScript's DynamoDB client, whose values are DynamoDB JSON.
extension DynamoDBQueryCodePrograms {
    static func javascript(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { JavaScriptQueryCode.string(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        var packages = ["@aws-sdk/client-dynamodb"]
        var lines = ["const { DynamoDBClient, \(operation)Command } = require(\"@aws-sdk/client-dynamodb\");"]
        if case .profile = input.keys {
            packages.append("@aws-sdk/credential-providers")
            lines.append("const { fromIni } = require(\"@aws-sdk/credential-providers\");")
        }
        lines.insert("// npm: " + packages.joined(separator: ", ") + ".", at: 0)
        lines.append("")
        if case .executeStatement(let execute) = input.call {
            lines.append("const statement = " + javascriptStatement(execute.statement) + ";")
            lines.append("")
        }

        var options: [String] = []
        if !input.region.isEmpty { options.append("region: " + string(input.region)) }
        if let endpoint = input.endpoint { options.append("endpoint: " + string(endpoint)) }
        switch input.keys {
        case .found: break
        case .profile(let name): options.append("credentials: fromIni({ profile: " + string(name) + " })")
        case .placeholder(let id, let secret): options.append("credentials: { accessKeyId: " + string(id) + ", secretAccessKey: " + string(secret) + " }")
        }
        if input.usesFIPS { options.append("useFipsEndpoint: true") }
        if input.usesDualStack { options.append("useDualstackEndpoint: true") }

        lines += ["async function main() {", "  const client = new DynamoDBClient({"]
        lines += options.map { "    " + $0 + "," }
        // The request is written where it's sent, so each value is typed as the client's AttributeValue.
        lines.append("  });")
        let start = lines.count
        lines += ["  let next;", "  do {", "    const reply = await client.send(new \(operation)Command({"]
        for (name, value) in members {
            let written: [String] = switch value {
            case .string(let text): [name == "Statement" ? "statement" : string(text)]
            case .bool(let flag): [flag ? "true" : "false"]
            case .int(let number): ["\(number)"]
            case .variable(let variable): [variable]
            case .names(let names): ["{"] + names.map { "        " + string($0.placeholder) + ": " + string($0.name) + "," } + ["      }"]
            case .values(let values): ["{"] + values.map { "        " + string($0.placeholder) + ": " + javascriptValue($0.value) + "," } + ["      }"]
            case .parameters(let values): ["["] + values.map { "        " + javascriptValue($0) + "," } + ["      ]"]
            }
            lines.append("      " + name + ": " + written[0])
            lines += written.dropFirst()
            lines[lines.count - 1] += ","
        }
        lines += [
            "      \(paging.request): next,",
            "    }));",
            "    for (const item of reply.Items ?? []) {",
            "      console.dir(item, { depth: null });",
            "    }",
            "    next = reply.\(paging.reply);",
            "  } while (next);",
        ]
        if let count = segments(input.call) {
            segmentLoop(&lines, start..<lines.count, header: ["  for (let segment = 0; segment < \(count); segment++) {"], footer: "  }", indent: "  ")
        }
        lines += [
            "}",
            "",
            "main().catch((error) => {",
            "  console.error(error);",
            "  process.exitCode = 1;",
            "});",
        ]
        return lines
    }

    /// A value as the client takes it: DynamoDB JSON as an object, numbers as text, binary data as a Buffer.
    static func javascriptValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { JavaScriptQueryCode.string(text) }
        func bytes(_ data: Data) -> String { "Buffer.from(\"" + data.base64EncodedString() + "\", \"base64\")" }
        func key(_ name: String) -> String {
            let isIdentifier = name.first.map { $0.isLetter || $0 == "_" || $0 == "$" } == true
                && name.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" || $0 == "$" }
            return isIdentifier && name != "__proto__" ? name : string(name)
        }
        return switch value {
        case .string(let text): "{ S: " + string(text) + " }"
        case .number(let number): "{ N: " + string(number.text) + " }"
        case .binary(let data): "{ B: " + bytes(data) + " }"
        case .stringSet(let texts): "{ SS: [" + texts.map(string).joined(separator: ", ") + "] }"
        case .numberSet(let numbers): "{ NS: [" + numbers.map { string($0.text) }.joined(separator: ", ") + "] }"
        case .binarySet(let datas): "{ BS: [" + datas.map(bytes).joined(separator: ", ") + "] }"
        case .map(let item):
            item.isEmpty ? "{ M: {} }" : "{ M: { " + item.attributes.map { key($0.name) + ": " + javascriptValue($0.value) }.joined(separator: ", ") + " } }"
        case .list(let values): "{ L: [" + values.map(javascriptValue).joined(separator: ", ") + "] }"
        case .null: "{ NULL: true }"
        case .bool(let flag): "{ BOOL: " + (flag ? "true" : "false") + " }"
        }
    }

    /// A template literal for a statement of several lines, when nothing in it needs an escape; a plain string
    /// otherwise.
    private static func javascriptStatement(_ statement: String) -> String {
        guard statement.contains("\n"), !statement.contains("`"), !statement.contains("${"), !statement.contains("\\"), !needsEscape(statement) else {
            return JavaScriptQueryCode.string(statement)
        }
        return "`\n" + statement + "\n`"
    }
}
