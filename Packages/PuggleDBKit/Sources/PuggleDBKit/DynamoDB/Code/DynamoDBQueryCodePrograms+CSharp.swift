import Foundation

/// C#, on the AWS SDK for .NET's DynamoDB client, whose values are `AttributeValue` objects.
extension DynamoDBQueryCodePrograms {
    static func csharp(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { CSharpQueryCode.string(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        var body: [String] = []
        if case .executeStatement(let execute) = input.call {
            body += ["const string statement = " + string(execute.statement) + ";", ""]
        }

        var config: [String] = []
        if let endpoint = input.endpoint {
            // A service URL replaces the region's endpoint; the region is then only what requests are signed for.
            config.append("ServiceURL = " + string(endpoint))
            if !input.region.isEmpty { config.append("AuthenticationRegion = " + string(input.region)) }
        } else if !input.region.isEmpty {
            config.append("RegionEndpoint = RegionEndpoint.GetBySystemName(" + string(input.region) + ")")
        }
        if input.usesFIPS { config.append("UseFIPSEndpoint = true") }
        if input.usesDualStack { config.append("UseDualstackEndpoint = true") }
        if config.isEmpty {
            body.append("var config = new AmazonDynamoDBConfig();")
        } else {
            body += ["var config = new AmazonDynamoDBConfig", "{"] + config.map { "    " + $0 + "," } + ["};"]
        }
        switch input.keys {
        case .found:
            body.append("using var client = new AmazonDynamoDBClient(config);")
        case .profile(let name):
            body += [
                "if (!new CredentialProfileStoreChain().TryGetAWSCredentials(" + string(name) + ", out var credentials))",
                "{",
                "    throw new InvalidOperationException(" + string("There's no AWS profile named \(name).") + ");",
                "}",
                "using var client = new AmazonDynamoDBClient(credentials, config);",
            ]
        case .placeholder(let id, let secret):
            body.append("using var client = new AmazonDynamoDBClient(new BasicAWSCredentials(" + string(id) + ", " + string(secret) + "), config);")
        }
        body.append("")

        let start = body.count
        body += ["var request = new \(operation)Request", "{"]
        for (name, value) in members {
            let written: [String] = switch value {
            case .string(let text): [name == "Statement" ? "statement" : string(text)]
            case .bool(let flag): [flag ? "true" : "false"]
            case .int(let number): ["\(number)"]
            case .variable(let variable): [variable]
            case .names(let names):
                ["new Dictionary<string, string>", "{"] + names.map { "    [" + string($0.placeholder) + "] = " + string($0.name) + "," } + ["}"]
            case .values(let values):
                ["new Dictionary<string, AttributeValue>", "{"] + values.map { "    [" + string($0.placeholder) + "] = " + csharpValue($0.value) + "," } + ["}"]
            case .parameters(let values):
                ["new List<AttributeValue>", "{"] + values.map { "    " + csharpValue($0) + "," } + ["}"]
            }
            body.append("    " + name + " = " + written[0] + (written.count == 1 ? "," : ""))
            body += written.dropFirst().dropLast().map { "    " + $0 }
            if written.count > 1 { body.append("    " + written[written.count - 1] + ",") }
        }
        let done = paging.isKey ? "reply.\(paging.reply) is not { Count: > 0 }" : "reply.\(paging.reply) == null"
        body += [
            "};",
            "while (true)",
            "{",
            "    var reply = await client.\(operation)Async(request);",
            "    foreach (var item in reply.Items ?? new List<Dictionary<string, AttributeValue>>())",
            "    {",
            "        Console.WriteLine(Document.FromAttributeMap(item).ToJson());",
            "    }",
            "    if (\(done))",
            "    {",
            "        break;",
            "    }",
            "    request.\(paging.request) = reply.\(paging.reply);",
            "}",
        ]
        if let count = segments(input.call) {
            segmentLoop(&body, start..<body.count, header: ["for (var segment = 0; segment < \(count); segment++)", "{"], footer: "}", indent: "    ")
        }

        let text = body.joined(separator: "\n")
        var usings = ["System", "System.Collections.Generic"]
        if text.contains("new MemoryStream(") { usings.append("System.IO") }
        if text.contains("RegionEndpoint.") { usings.append("Amazon") }
        usings += ["Amazon.DynamoDBv2", "Amazon.DynamoDBv2.DocumentModel", "Amazon.DynamoDBv2.Model"]
        if text.contains("BasicAWSCredentials(") { usings.append("Amazon.Runtime") }
        if text.contains("CredentialProfileStoreChain(") { usings.append("Amazon.Runtime.CredentialManagement") }
        return ["// NuGet: AWSSDK.DynamoDBv2."] + usings.map { "using " + $0 + ";" } + [""] + body
    }

    /// A value as an `AttributeValue`: numbers as text, binary data from base64.
    static func csharpValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { CSharpQueryCode.string(text) }
        func bytes(_ data: Data) -> String { "new MemoryStream(Convert.FromBase64String(\"" + data.base64EncodedString() + "\"))" }
        func list(_ type: String, _ items: [String]) -> String {
            items.isEmpty ? "new List<\(type)>()" : "new List<\(type)> { " + items.joined(separator: ", ") + " }"
        }
        let member: String = switch value {
        case .string(let text): "S = " + string(text)
        case .number(let number): "N = " + string(number.text)
        case .binary(let data): "B = " + bytes(data)
        case .stringSet(let texts): "SS = " + list("string", texts.map(string))
        case .numberSet(let numbers): "NS = " + list("string", numbers.map { string($0.text) })
        case .binarySet(let datas): "BS = " + list("MemoryStream", datas.map(bytes))
        case .map(let item):
            item.isEmpty ? "M = new Dictionary<string, AttributeValue>()"
                : "M = new Dictionary<string, AttributeValue> { " + item.attributes.map { "[" + string($0.name) + "] = " + csharpValue($0.value) }
                    .joined(separator: ", ") + " }"
        case .list(let values): "L = " + list("AttributeValue", values.map(csharpValue))
        case .null: "NULL = true"
        case .bool(let flag): "BOOL = " + (flag ? "true" : "false")
        }
        return "new AttributeValue { " + member + " }"
    }
}
