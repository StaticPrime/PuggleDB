import Foundation

/// AWS’s JSON 1.1 protocol (awsJson1_1), which AWS Secrets Manager and Redshift Serverless speak: a `POST /` naming the
/// operation in `X-Amz-Target` (`RedshiftServerless.GetWorkgroup`), with a JSON object in and a JSON object out. Times
/// come as seconds since 1970, or as ISO 8601 text where the API says so. JSON 1.0 (awsJson1_0, Amazon DynamoDB's and
/// Amazon CloudWatch's) is the same but for its content type.
enum AWSJSONProtocol {
    /// The content type of every JSON 1.1 request.
    static let contentType = "application/x-amz-json-1.1"
    /// The content type of every JSON 1.0 request.
    static let contentType10 = "application/x-amz-json-1.0"

    /// The JSON body for `input`: members that are nil are left out, keys are sorted, slashes stay as they are.
    static func body(_ input: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(input)
    }
}

/// A JSON value from an AWS reply, read as leniently as `AWSXMLElement` reads XML: a member that’s missing or of
/// another type is nil, a number in quotes is still a number, and a time is seconds since 1970 or ISO 8601 text.
enum AWSJSONValue: Hashable, Sendable {
    case object([String: AWSJSONValue])
    case array([AWSJSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    /// The value in `data`; nil when it isn’t JSON.
    static func parse(_ data: Data) -> AWSJSONValue? {
        try? JSONDecoder().decode(AWSJSONValue.self, from: data)
    }

    /// The member named `key` of an object; nil for a missing member, and for anything but an object.
    subscript(key: String) -> AWSJSONValue? {
        guard case .object(let members) = self else { return nil }
        return members[key]
    }

    /// The member as text (a number or yes-or-no written out); nil when it’s missing, empty or an object or list.
    func string(_ key: String) -> String? {
        switch self[key] {
        case .string(let text): text.isEmpty ? nil : text
        case .number(let number): number == number.rounded() && abs(number) < 1e15 ? String(Int64(number)) : String(number)
        case .bool(let value): value ? "true" : "false"
        default: nil
        }
    }

    /// The member as a number with a fraction; nil when it’s missing or isn’t a number.
    func double(_ key: String) -> Double? {
        switch self[key] {
        case .number(let number): number
        case .string(let text): Double(text.trimmingCharacters(in: .whitespaces))
        default: nil
        }
    }

    /// The member as a whole number; nil when it’s missing or isn’t a number.
    func int(_ key: String) -> Int? {
        guard let number = double(key), number.isFinite, abs(number) < 9e15 else { return nil }
        return Int(number)
    }

    /// The member as a yes or no; nil when it’s missing.
    func bool(_ key: String) -> Bool? {
        switch self[key] {
        case .bool(let value): value
        case .string(let text): text.lowercased() == "true"
        case .number(let number): number != 0
        default: nil
        }
    }

    /// The member as a time: seconds since 1970, or ISO 8601 text; nil when it’s missing or isn’t one.
    func date(_ key: String) -> Date? {
        switch self[key] {
        case .number(let seconds): seconds.isFinite ? Date(timeIntervalSince1970: seconds) : nil
        case .string(let text): AWSTimestamp.date(text)
        default: nil
        }
    }

    /// The member when it’s an object; nil otherwise.
    func object(_ key: String) -> AWSJSONValue? {
        guard case .object = self[key] else { return nil }
        return self[key]
    }

    /// The member’s items when it’s a list; empty otherwise.
    func array(_ key: String) -> [AWSJSONValue] {
        guard case .array(let items) = self[key] else { return [] }
        return items
    }

    /// The member’s items that are text, when it’s a list.
    func strings(_ key: String) -> [String] {
        array(key).compactMap { item in
            guard case .string(let text) = item, !text.isEmpty else { return nil }
            return text
        }
    }
}

extension AWSJSONValue: Decodable {
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let text = try? container.decode(String.self) {
            self = .string(text)
        } else if let items = try? container.decode([AWSJSONValue].self) {
            self = .array(items)
        } else {
            self = .object(try container.decode([String: AWSJSONValue].self))
        }
    }
}

extension AWSHTTPClient {
    /// Sends one JSON 1.1 operation to `service` (its signing name, which also starts its IAM actions:
    /// "redshift-serverless"), signed, with `X-Amz-Target: <target>.<operation>` (`RedshiftServerless.GetWorkgroup`),
    /// and returns the reply’s JSON object. `changes` marks an operation that changes something, tried again only when
    /// AWS throttled it; `contentType` is JSON 1.1's unless a JSON 1.0 service's is given. Throws `AWSServiceError`, with
    /// the code `PuggleDB.UnreadableReply` for a reply that isn’t a JSON object.
    func json(service: String, target: String, operation: String, _ input: some Encodable, region: String, credentials: AWSCredentials,
              changes: Bool = false, contentType: String = AWSJSONProtocol.contentType) async throws -> AWSJSONValue {
        let action = service + ":" + operation
        let body: Data
        do {
            body = try AWSJSONProtocol.body(input)
        } catch {
            throw AWSServiceError(code: AWSServiceError.ownPrefix + "UnwritableRequest", message: "PuggleDB couldn’t write the request to \(action).",
                                  status: 0, action: action, region: AWSRegion.named(region).code)
        }
        let reply = try await send(service: service, region: region, credentials: credentials,
                                   headers: [("content-type", contentType), ("x-amz-target", target + "." + operation)], body: body,
                                   action: action, retriesServerErrors: !changes)
        guard let value = AWSJSONValue.parse(reply.body), case .object = value else {
            throw AWSServiceError.unreadableReply(action: action, status: reply.status, region: AWSRegion.named(region).code)
        }
        return value
    }
}
