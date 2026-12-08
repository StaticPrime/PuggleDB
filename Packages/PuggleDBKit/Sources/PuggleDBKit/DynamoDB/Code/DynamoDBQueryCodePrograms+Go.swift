import Foundation

/// Go, on the AWS SDK for Go's DynamoDB client, whose values are `types.AttributeValue` members. Laid out as gofmt
/// lays it out, with the keys of a literal's one-line entries aligned.
extension DynamoDBQueryCodePrograms {
    static func go(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { GoQueryCode.string(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        var lines = [
            "package main",
            "",
            "import (",
            "\t\"context\"",
            "\t\"encoding/json\"",
            "\t\"fmt\"",
            "\t\"log\"",
            "",
            "\t\"github.com/aws/aws-sdk-go-v2/aws\"",
            "\t\"github.com/aws/aws-sdk-go-v2/config\"",
        ]
        if case .placeholder = input.keys { lines.append("\t\"github.com/aws/aws-sdk-go-v2/credentials\"") }
        lines += [
            "\t\"github.com/aws/aws-sdk-go-v2/service/dynamodb\"",
            "\t\"github.com/aws/aws-sdk-go-v2/service/dynamodb/types\"",
            ")",
            "",
        ]
        if case .executeStatement(let execute) = input.call {
            lines += ["const statement = " + goStatement(execute.statement), ""]
        }

        var options: [String] = []
        if !input.region.isEmpty { options.append("config.WithRegion(" + string(input.region) + ")") }
        switch input.keys {
        case .found: break
        case .profile(let name): options.append("config.WithSharedConfigProfile(" + string(name) + ")")
        case .placeholder(let id, let secret):
            options.append("config.WithCredentialsProvider(credentials.NewStaticCredentialsProvider(" + string(id) + ", " + string(secret) + ", \"\"))")
        }
        if input.usesFIPS { options.append("config.WithUseFIPSEndpoint(aws.FIPSEndpointStateEnabled)") }
        if input.usesDualStack { options.append("config.WithUseDualStackEndpoint(aws.DualStackEndpointStateEnabled)") }
        lines += ["func main() {", "\tctx := context.Background()"]
        if options.isEmpty {
            lines.append("\tcfg, err := config.LoadDefaultConfig(ctx)")
        } else {
            lines.append("\tcfg, err := config.LoadDefaultConfig(ctx,")
            lines += options.map { "\t\t" + $0 + "," }
            lines.append("\t)")
        }
        lines += ["\tif err != nil {", "\t\tlog.Fatal(err)", "\t}"]
        if let endpoint = input.endpoint {
            lines += [
                "\tclient := dynamodb.NewFromConfig(cfg, func(o *dynamodb.Options) {",
                "\t\to.BaseEndpoint = aws.String(" + string(endpoint) + ")",
                "\t})",
            ]
        } else {
            lines.append("\tclient := dynamodb.NewFromConfig(cfg)")
        }

        var fields: [(key: String, lines: [String])] = []
        for (name, value) in members {
            let written: [String] = switch value {
            case .string(let text): ["aws.String(" + (name == "Statement" ? "statement" : string(text)) + ")"]
            case .bool(let flag): ["aws.Bool(" + (flag ? "true" : "false") + ")"]
            case .int(let number): ["aws.Int32(\(number))"]
            case .variable(let variable): ["aws.Int32(" + variable + ")"]
            case .names(let names):
                ["map[string]string{"] + goFields(names.map { (string($0.placeholder), [string($0.name)]) }, indent: "") + ["}"]
            case .values(let values):
                ["map[string]types.AttributeValue{"] + goFields(values.map { (string($0.placeholder), [goValue($0.value)]) }, indent: "") + ["}"]
            case .parameters(let values):
                ["[]types.AttributeValue{"] + values.map { goValue($0) + "," } + ["}"]
            }
            fields.append((name, written))
        }
        let start = lines.count
        lines.append("\tinput := &dynamodb.\(operation)Input{")
        lines += goFields(fields, indent: "\t\t")
        lines.append("\t}")
        let done = paging.isKey ? "len(reply.\(paging.reply)) == 0" : "reply.\(paging.reply) == nil"
        lines += [
            "\tfor {",
            "\t\treply, err := client.\(operation)(ctx, input)",
            "\t\tif err != nil {",
            "\t\t\tlog.Fatal(err)",
            "\t\t}",
            "\t\tfor _, item := range reply.Items {",
            "\t\t\tfields := map[string]any{}",
            "\t\t\tfor name, value := range item {",
            "\t\t\t\tfields[name] = plain(value)",
            "\t\t\t}",
            "\t\t\ttext, err := json.Marshal(fields)",
            "\t\t\tif err != nil {",
            "\t\t\t\tlog.Fatal(err)",
            "\t\t\t}",
            "\t\t\tfmt.Println(string(text))",
            "\t\t}",
            "\t\tif \(done) {",
            "\t\t\tbreak",
            "\t\t}",
            "\t\tinput.\(paging.request) = reply.\(paging.reply)",
            "\t}",
        ]
        if let count = segments(input.call) {
            segmentLoop(&lines, start..<lines.count, header: ["\tfor segment := int32(0); segment < \(count); segment++ {"], footer: "\t}", indent: "\t")
        }
        lines += [
            "}",
            "",
            "// plain returns a value as DynamoDB JSON, for printing.",
            "func plain(value types.AttributeValue) any {",
            "\tswitch v := value.(type) {",
            "\tcase *types.AttributeValueMemberS:",
            "\t\treturn map[string]any{\"S\": v.Value}",
            "\tcase *types.AttributeValueMemberN:",
            "\t\treturn map[string]any{\"N\": v.Value}",
            "\tcase *types.AttributeValueMemberB:",
            "\t\treturn map[string]any{\"B\": v.Value}",
            "\tcase *types.AttributeValueMemberSS:",
            "\t\treturn map[string]any{\"SS\": v.Value}",
            "\tcase *types.AttributeValueMemberNS:",
            "\t\treturn map[string]any{\"NS\": v.Value}",
            "\tcase *types.AttributeValueMemberBS:",
            "\t\treturn map[string]any{\"BS\": v.Value}",
            "\tcase *types.AttributeValueMemberM:",
            "\t\tfields := map[string]any{}",
            "\t\tfor name, member := range v.Value {",
            "\t\t\tfields[name] = plain(member)",
            "\t\t}",
            "\t\treturn map[string]any{\"M\": fields}",
            "\tcase *types.AttributeValueMemberL:",
            "\t\tmembers := make([]any, len(v.Value))",
            "\t\tfor i, member := range v.Value {",
            "\t\t\tmembers[i] = plain(member)",
            "\t\t}",
            "\t\treturn map[string]any{\"L\": members}",
            "\tcase *types.AttributeValueMemberNULL:",
            "\t\treturn map[string]any{\"NULL\": v.Value}",
            "\tcase *types.AttributeValueMemberBOOL:",
            "\t\treturn map[string]any{\"BOOL\": v.Value}",
            "\tdefault:",
            "\t\treturn nil",
            "\t}",
            "}",
        ]
        return lines
    }

    /// A literal's entries, `key: value,` each, laid out as gofmt lays them out: the values of one-line entries in a run
    /// start in one column, and an entry of several lines (its value's lines after the first indented by `indent`) ends
    /// the run. A key much longer or shorter than those before it starts a new run, as gofmt's ratio rule has it.
    static func goFields(_ entries: [(key: String, lines: [String])], indent: String) -> [String] {
        // Which entries start a new run of aligned keys, by gofmt's rule.
        var startsRun = Array(repeating: true, count: entries.count)
        var previousSize = 0
        var logSum = 0.0
        var count = 0
        for (index, entry) in entries.enumerated() {
            let size = entry.lines.count == 1 ? entry.key.count : 0
            var formFeed = true
            if previousSize > 0, size > 0 {
                if count == 0 || (previousSize <= 40 && size <= 40) {
                    formFeed = false
                } else {
                    let ratio = Double(size) / exp(logSum / Double(count))
                    formFeed = 2.5 * ratio <= 1 || 2.5 <= ratio
                }
            }
            startsRun[index] = formFeed
            if size > 0 {
                logSum += log(Double(size))
                count += 1
            }
            previousSize = size
        }
        var result: [String] = []
        var index = 0
        while index < entries.count {
            let entry = entries[index]
            guard entry.lines.count == 1, entries.count > 1 else {
                result.append(indent + entry.key + ": " + entry.lines[0])
                result += entry.lines.dropFirst().dropLast().map { indent + "\t" + $0 }
                if entry.lines.count > 1 { result.append(indent + entry.lines[entry.lines.count - 1]) }
                result[result.count - 1] += ","
                index += 1
                continue
            }
            var end = index + 1
            while end < entries.count, entries[end].lines.count == 1, !startsRun[end] { end += 1 }
            let width = entries[index..<end].map(\.key.count).max() ?? 0
            for run in entries[index..<end] {
                result.append(indent + run.key + ":" + String(repeating: " ", count: width - run.key.count + 1) + run.lines[0] + ",")
            }
            index = end
        }
        return result
    }

    /// A value as a `types.AttributeValue` member: numbers as text, binary data as a byte string.
    static func goValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { GoQueryCode.string(text) }
        func bytes(_ data: Data) -> String { "[]byte(\"" + escapedBytes(data) + "\")" }
        return switch value {
        case .string(let text): "&types.AttributeValueMemberS{Value: " + string(text) + "}"
        case .number(let number): "&types.AttributeValueMemberN{Value: " + string(number.text) + "}"
        case .binary(let data): "&types.AttributeValueMemberB{Value: " + bytes(data) + "}"
        case .stringSet(let texts): "&types.AttributeValueMemberSS{Value: []string{" + texts.map(string).joined(separator: ", ") + "}}"
        case .numberSet(let numbers): "&types.AttributeValueMemberNS{Value: []string{" + numbers.map { string($0.text) }.joined(separator: ", ") + "}}"
        case .binarySet(let datas): "&types.AttributeValueMemberBS{Value: [][]byte{" + datas.map(bytes).joined(separator: ", ") + "}}"
        case .map(let item):
            "&types.AttributeValueMemberM{Value: map[string]types.AttributeValue{"
                + item.attributes.map { string($0.name) + ": " + goValue($0.value) }.joined(separator: ", ") + "}}"
        case .list(let values): "&types.AttributeValueMemberL{Value: []types.AttributeValue{" + values.map(goValue).joined(separator: ", ") + "}}"
        case .null: "&types.AttributeValueMemberNULL{Value: true}"
        case .bool(let flag): "&types.AttributeValueMemberBOOL{Value: " + (flag ? "true" : "false") + "}"
        }
    }

    /// A raw string for a statement of several lines, when nothing in it needs an escape; an interpreted one otherwise.
    private static func goStatement(_ statement: String) -> String {
        guard statement.contains("\n"), !statement.contains("`"), !needsEscape(statement) else { return GoQueryCode.string(statement) }
        return "`" + statement + "`"
    }
}
