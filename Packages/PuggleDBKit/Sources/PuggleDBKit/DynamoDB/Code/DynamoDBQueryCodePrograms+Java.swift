import Foundation

/// Java, on the AWS SDK for Java's DynamoDB client, whose values are built with `AttributeValue.builder()`.
extension DynamoDBQueryCodePrograms {
    static func java(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { JavaQueryCode.string(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        let indent = "            "
        var body: [String] = []
        if case .executeStatement(let execute) = input.call {
            body += ["    private static final String STATEMENT = " + string(execute.statement) + ";", ""]
        }
        body += [
            "    public static void main(String[] args) {",
            "        try (DynamoDbClient client = DynamoDbClient.builder()",
        ]
        var builder: [String] = []
        if !input.region.isEmpty { builder.append(".region(Region.of(" + string(input.region) + "))") }
        if let endpoint = input.endpoint { builder.append(".endpointOverride(URI.create(" + string(endpoint) + "))") }
        switch input.keys {
        case .found: break
        case .profile(let name): builder.append(".credentialsProvider(ProfileCredentialsProvider.create(" + string(name) + "))")
        case .placeholder(let id, let secret):
            builder.append(".credentialsProvider(StaticCredentialsProvider.create(AwsBasicCredentials.create(" + string(id) + ", " + string(secret) + ")))")
        }
        if input.usesFIPS { builder.append(".fipsEnabled(true)") }
        if input.usesDualStack { builder.append(".dualstackEnabled(true)") }
        builder.append(".build()) {")
        body += builder.map { "                " + $0 }

        let start = body.count
        body.append("            \(operation)Request.Builder request = \(operation)Request.builder()")
        for (name, value) in members {
            let method = camelCase(name)
            let written: [String] = switch value {
            case .string(let text): ["." + method + "(" + (name == "Statement" ? "STATEMENT" : string(text)) + ")"]
            case .bool(let flag): ["." + method + "(" + (flag ? "true" : "false") + ")"]
            case .int(let number): ["." + method + "(\(number))"]
            case .variable(let variable): ["." + method + "(" + variable + ")"]
            case .names(let names):
                ["." + method + "(Map.ofEntries("] + javaList(names.map { "Map.entry(" + string($0.placeholder) + ", " + string($0.name) + ")" }) + ["))"]
            case .values(let values):
                ["." + method + "(Map.ofEntries("] + javaList(values.map { "Map.entry(" + string($0.placeholder) + ", " + javaValue($0.value) + ")" }) + ["))"]
            case .parameters(let values):
                ["." + method + "(List.of("] + javaList(values.map(javaValue)) + ["))"]
            }
            body.append(indent + "        " + written[0])
            body += written.dropFirst().dropLast().map { indent + "                " + $0 }
            if written.count > 1 { body.append(indent + "        " + written[written.count - 1]) }
        }
        body[body.count - 1] += ";"
        let more = paging.isKey ? "reply.\(camelCase(paging.reply))().isEmpty()" : "reply.\(camelCase(paging.reply))() == null"
        body += [
            indent + "while (true) {",
            indent + "    \(operation)Response reply = client.\(camelCase(operation))(request.build());",
            indent + "    for (Map<String, AttributeValue> item : reply.items()) {",
            indent + "        System.out.println(item);",
            indent + "    }",
            indent + "    if (\(more)) {",
            indent + "        break;",
            indent + "    }",
            indent + "    request.\(camelCase(paging.request))(reply.\(camelCase(paging.reply))());",
            indent + "}",
        ]
        if let count = segments(input.call) {
            segmentLoop(&body, start..<body.count, header: [indent + "for (int segment = 0; segment < \(count); segment++) {"], footer: indent + "}",
                        indent: "    ")
        }
        body += [
            "        }",
            "    }",
            "}",
        ]

        let text = body.joined(separator: "\n")
        var imports: [String] = []
        if text.contains("URI.create(") { imports.append("java.net.URI") }
        if text.contains("Base64.") { imports.append("java.util.Base64") }
        if text.contains("List.of(") { imports.append("java.util.List") }
        imports.append("java.util.Map")
        if text.contains("AwsBasicCredentials.") { imports.append("software.amazon.awssdk.auth.credentials.AwsBasicCredentials") }
        if text.contains("ProfileCredentialsProvider.") { imports.append("software.amazon.awssdk.auth.credentials.ProfileCredentialsProvider") }
        if text.contains("StaticCredentialsProvider.") { imports.append("software.amazon.awssdk.auth.credentials.StaticCredentialsProvider") }
        if text.contains("SdkBytes.") { imports.append("software.amazon.awssdk.core.SdkBytes") }
        if text.contains("Region.of(") { imports.append("software.amazon.awssdk.regions.Region") }
        imports += [
            "software.amazon.awssdk.services.dynamodb.DynamoDbClient",
            "software.amazon.awssdk.services.dynamodb.model.AttributeValue",
            "software.amazon.awssdk.services.dynamodb.model.\(operation)Request",
            "software.amazon.awssdk.services.dynamodb.model.\(operation)Response",
        ]
        return ["// Maven: software.amazon.awssdk:dynamodb."] + imports.map { "import " + $0 + ";" } + ["", "public class Query {"] + body
    }

    /// Items one per line, with commas between.
    private static func javaList(_ items: [String]) -> [String] {
        items.enumerated().map { $0.element + ($0.offset < items.count - 1 ? "," : "") }
    }

    /// A value built with `AttributeValue.builder()`: numbers as text, binary data from base64.
    static func javaValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { JavaQueryCode.string(text) }
        func bytes(_ data: Data) -> String { "SdkBytes.fromByteArray(Base64.getDecoder().decode(\"" + data.base64EncodedString() + "\"))" }
        let built: String = switch value {
        case .string(let text): "s(" + string(text) + ")"
        case .number(let number): "n(" + string(number.text) + ")"
        case .binary(let data): "b(" + bytes(data) + ")"
        case .stringSet(let texts): "ss(List.of(" + texts.map(string).joined(separator: ", ") + "))"
        case .numberSet(let numbers): "ns(List.of(" + numbers.map { string($0.text) }.joined(separator: ", ") + "))"
        case .binarySet(let datas): "bs(List.of(" + datas.map(bytes).joined(separator: ", ") + "))"
        case .map(let item):
            item.isEmpty ? "m(Map.of())"
                : "m(Map.ofEntries(" + item.attributes.map { "Map.entry(" + string($0.name) + ", " + javaValue($0.value) + ")" }.joined(separator: ", ") + "))"
        case .list(let values): "l(List.of(" + values.map(javaValue).joined(separator: ", ") + "))"
        case .null: "nul(true)"
        case .bool(let flag): "bool(" + (flag ? "true" : "false") + ")"
        }
        return "AttributeValue.builder()." + built + ".build()"
    }
}
