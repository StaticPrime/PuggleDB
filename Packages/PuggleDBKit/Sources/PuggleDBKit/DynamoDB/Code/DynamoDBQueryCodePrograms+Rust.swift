import Foundation

/// Rust, on the AWS SDK for Rust's DynamoDB client, whose values are `AttributeValue` variants, with an async runtime
/// for its `main`.
extension DynamoDBQueryCodePrograms {
    static func rust(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        func string(_ text: String) -> String { PGQueryCodePrograms.rustString(text) }
        let (operation, members) = members(input.call)
        let paging = paging(input.call)
        var body: [String] = []
        if case .executeStatement(let execute) = input.call {
            body += ["const STATEMENT: &str = " + rustRawString(execute.statement) + ";", ""]
        }
        body += [
            "#[tokio::main]",
            "async fn main() -> Result<(), Box<dyn std::error::Error>> {",
        ]
        var loader: [String] = []
        if !input.region.isEmpty { loader.append(".region(Region::new(" + string(input.region) + "))") }
        if let endpoint = input.endpoint { loader.append(".endpoint_url(" + string(endpoint) + ")") }
        switch input.keys {
        case .found: break
        case .profile(let name): loader.append(".profile_name(" + string(name) + ")")
        case .placeholder(let id, let secret):
            // When the call is too long for one line, its arguments go one to a line, as rustfmt has them.
            let arguments = [string(id), string(secret), "None", "None", "\"placeholder\""]
            let call = ".credentials_provider(Credentials::new(" + arguments.joined(separator: ", ") + "))"
            loader.append(call.count + 8 <= 100 ? call
                : ".credentials_provider(Credentials::new(\n" + arguments.map { "            " + $0 + ",\n" }.joined() + "        ))")
        }
        if input.usesFIPS { loader.append(".use_fips(true)") }
        if input.usesDualStack { loader.append(".use_dual_stack(true)") }
        body += rustChain("let config = ", "aws_config::defaults(BehaviorVersion::latest())", loader + [".load()", ".await"])
        body.append("    let client = Client::new(&config);")
        var calls = [".\(snakeCase(operation))()"]
        for (name, value) in members {
            let method = snakeCase(name)
            switch value {
            case .string(let text): calls.append(".\(method)(" + (name == "Statement" ? "STATEMENT" : string(text)) + ")")
            case .bool(let flag): calls.append(".\(method)(\(flag))")
            case .int(let number): calls.append(".\(method)(\(number))")
            case .variable(let variable): calls.append(".\(method)(\(variable))")
            case .names(let names): calls += names.map { ".\(method)(" + string($0.placeholder) + ", " + string($0.name) + ")" }
            case .values(let values): calls += values.map { ".\(method)(" + string($0.placeholder) + ", " + rustValue($0.value) + ")" }
            case .parameters(let values): calls += values.map { ".\(method)(" + rustValue($0) + ")" }
            }
        }
        // A parallel Scan's request and loop go in a loop over its segments, a level further in.
        let count = segments(input.call)
        let start = body.count
        body += rustChain("let mut request = ", "client", calls, indent: count == nil ? "    " : "        ")
        let loop = body.count
        body += [
            "    loop {",
            "        let reply = request.clone().send().await?;",
            "        for item in reply.items() {",
            "            println!(\"{item:?}\");",
            "        }",
            "        match reply.\(snakeCase(paging.reply))() {",
        ]
        if paging.isKey {
            body += [
                "            Some(key) if !key.is_empty() => {",
                "                request = request.set_\(snakeCase(paging.request))(Some(key.clone()))",
                "            }",
            ]
        } else {
            body.append("            Some(token) => request = request.\(snakeCase(paging.request))(token),")
        }
        body += [
            "            _ => break,",
            "        }",
            "    }",
        ]
        if let count {
            // The request is laid out at its depth already; the loop goes in a level.
            segmentLoop(&body, loop..<body.count, header: [], footer: "    }", indent: "    ")
            body.insert("    for segment in 0..\(count) {", at: start)
        }
        body += [
            "    Ok(())",
            "}",
        ]

        let text = body.joined(separator: "\n")
        var uses = ["aws_sdk_dynamodb::Client"]
        uses.append(text.contains("Region::new(") ? "aws_config::{BehaviorVersion, Region}" : "aws_config::BehaviorVersion")
        if text.contains("Credentials::new(") { uses.append("aws_sdk_dynamodb::config::Credentials") }
        if text.contains("Blob::new(") { uses.append("aws_sdk_dynamodb::primitives::Blob") }
        if text.contains("AttributeValue::") { uses.append("aws_sdk_dynamodb::types::AttributeValue") }
        if text.contains("HashMap::") { uses.append("std::collections::HashMap") }
        // In rustfmt's order: path by path, a module's name before a type's.
        let sortKey = { (path: String) in path.split(separator: ":").map { ($0.first?.isUppercase == true ? "1" : "0") + $0 }.joined(separator: ":") }
        let useLines = uses.sorted { sortKey($0).utf8.lexicographicallyPrecedes(sortKey($1).utf8) }.map { "use " + $0 + ";" }
        return ["// Cargo.toml: aws-config, aws-sdk-dynamodb, tokio (with the \"macros\" and \"rt-multi-thread\" features)."] + useLines + [""] + body
    }

    /// A `let` at `indent` whose value is a chain of calls on `start`, laid out as rustfmt lays it out: on one line when
    /// the chain takes at most 60 characters, the line at most 100 and no call more than one line, else a call to a line.
    private static func rustChain(_ binding: String, _ start: String, _ calls: [String], indent: String = "    ") -> [String] {
        let chain = start + calls.joined()
        if chain.count <= 60, indent.count + binding.count + chain.count + 1 <= 100, !chain.contains("\n") { return [indent + binding + chain + ";"] }
        var lines = [indent + binding + start] + calls.map { indent + "    " + $0 }
        lines[lines.count - 1] += ";"
        return lines
    }

    /// A value as an `AttributeValue` variant: numbers as text, binary data from a byte string.
    static func rustValue(_ value: DynamoDBValue) -> String {
        func string(_ text: String) -> String { PGQueryCodePrograms.rustString(text) + ".to_string()" }
        func bytes(_ data: Data) -> String { "Blob::new(b\"" + escapedBytes(data) + "\".to_vec())" }
        return switch value {
        case .string(let text): "AttributeValue::S(" + string(text) + ")"
        case .number(let number): "AttributeValue::N(" + string(number.text) + ")"
        case .binary(let data): "AttributeValue::B(" + bytes(data) + ")"
        case .stringSet(let texts): "AttributeValue::Ss(vec![" + texts.map(string).joined(separator: ", ") + "])"
        case .numberSet(let numbers): "AttributeValue::Ns(vec![" + numbers.map { string($0.text) }.joined(separator: ", ") + "])"
        case .binarySet(let datas): "AttributeValue::Bs(vec![" + datas.map(bytes).joined(separator: ", ") + "])"
        case .map(let item):
            item.isEmpty ? "AttributeValue::M(HashMap::new())"
                : "AttributeValue::M(HashMap::from([" + item.attributes.map { "(" + string($0.name) + ", " + rustValue($0.value) + ")" }
                    .joined(separator: ", ") + "]))"
        case .list(let values): "AttributeValue::L(vec![" + values.map(rustValue).joined(separator: ", ") + "])"
        case .null: "AttributeValue::Null(true)"
        case .bool(let flag): "AttributeValue::Bool(\(flag))"
        }
    }

    /// A raw string, with enough `#`s that nothing in it ends it early; an escaped string for text with characters that
    /// need escapes.
    private static func rustRawString(_ text: String) -> String {
        guard !needsEscape(text), !text.contains("\r") else { return PGQueryCodePrograms.rustString(text) }
        var hashes = "#"
        while text.contains("\"" + hashes) { hashes += "#" }
        return "r" + hashes + "\"" + text + "\"" + hashes
    }
}
