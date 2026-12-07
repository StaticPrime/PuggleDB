import AuroraStandIn
import Foundation

/// What the fake AWS endpoint's APIs and the test identity providers share: AWS's timestamps, pages of lists, request
/// parameters, and replies and errors in each protocol's shape.
enum RedshiftStandInAWSFormat {
    /// "2026-12-07T10:00:00.123Z": the Query protocol's timestamps, and Redshift Serverless's ISO 8601 ones.
    static func iso(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// "2026-12-07T10:00:00Z": AWS STS's timestamps.
    static func isoSeconds(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle())
    }

    /// Seconds since 1970, as JSON 1.1's plain timestamps are sent.
    static func epoch(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded() / 1000
    }

    /// "384.5": a number with a fraction as AWS writes it in XML.
    static func number(_ value: Double) -> String {
        String(value)
    }

    /// The page of `items` that starts at `marker` (nil: the first), holding at most `size`, and the marker of the next
    /// page when there is one. Markers are base64 of "standin:<offset>". Throws `invalid` for a marker this endpoint
    /// didn't give.
    static func page<Item>(_ items: [Item], size: Int, marker: String?, invalid: RedshiftStandInAWSError) throws(RedshiftStandInAWSError)
        -> (items: [Item], next: String?) {
        var start = 0
        if let marker, !marker.isEmpty {
            guard let decoded = Data(base64Encoded: marker).map({ String(decoding: $0, as: UTF8.self) }), decoded.hasPrefix("standin:"),
                  let offset = Int(decoded.dropFirst("standin:".count)), (0...items.count).contains(offset) else { throw invalid }
            start = offset
        }
        let end = min(items.count, start + max(1, size))
        let next = end < items.count ? Data("standin:\(end)".utf8).base64EncodedString() : nil
        return (Array(items[start..<end]), next)
    }

    /// A temporary password like AWS's: 48 random bytes in base64, so it holds "/", "+" and "=" as AWS's can.
    static func password() -> String {
        Data(RedshiftStandInDigest.randomBytes(48)).base64EncodedString()
    }

    /// Random upper-case letters and digits, as AWS's access key IDs end with.
    static func keyCharacters(_ count: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        return String(RedshiftStandInDigest.randomBytes(count).map { letters[Int($0) % letters.count] })
    }

    /// Upper-case letters and digits always the same for `text`, as AWS's unique IDs end with.
    static func stableCharacters(_ count: Int, for text: String) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        return String(RedshiftStandInDigest.sha256(Array(text.utf8)).prefix(count).map { letters[Int($0) % letters.count] })
    }

    // MARK: Replies

    /// A Query protocol reply: `<ActionResponse xmlns=…><ActionResult>…</ActionResult><ResponseMetadata>…`.
    static func queryDocument(_ action: String, namespace: String, requestID: String, _ body: (inout StandInXML) -> Void) -> StandInHTTPServer.Response {
        var xml = StandInXML()
        xml.open(action + "Response", namespace: namespace)
        xml.group(action + "Result", body)
        xml.group("ResponseMetadata") { $0.element("RequestId", requestID) }
        xml.close(action + "Response")
        return StandInHTTPServer.Response(status: 200, headers: [("Content-Type", "text/xml"), ("x-amzn-RequestId", requestID)], body: Data(xml.text.utf8))
    }

    /// A Query protocol error: `<ErrorResponse><Error><Type/><Code/><Message/></Error><RequestId/></ErrorResponse>`.
    static func queryError(_ error: RedshiftStandInAWSError, namespace: String, requestID: String) -> StandInHTTPServer.Response {
        var xml = StandInXML()
        xml.open("ErrorResponse", namespace: namespace)
        xml.group("Error") { inner in
            inner.element("Type", error.status >= 500 ? "Receiver" : "Sender")
            inner.element("Code", error.code)
            inner.element("Message", error.message)
        }
        xml.element("RequestId", requestID)
        xml.close("ErrorResponse")
        return StandInHTTPServer.Response(status: error.status, headers: [("Content-Type", "text/xml"), ("x-amzn-RequestId", requestID)],
                                          body: Data(xml.text.utf8))
    }

    /// A JSON reply with `contentType` ("application/x-amz-json-1.1" for JSON 1.1, "application/json" for REST JSON).
    static func json(_ object: [String: Any], status: Int = 200, contentType: String = "application/x-amz-json-1.1",
                     requestID: String) -> StandInHTTPServer.Response {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return StandInHTTPServer.Response(status: status, headers: [("Content-Type", contentType), ("x-amzn-RequestId", requestID)], body: body)
    }

    /// A JSON 1.1 error: `{"__type": code, "message": …}`, with the code in `x-amzn-ErrorType` too, and the resource a
    /// Redshift Serverless `ResourceNotFoundException` names.
    static func jsonError(_ error: RedshiftStandInAWSError, requestID: String) -> StandInHTTPServer.Response {
        var object: [String: Any] = ["__type": error.code, "message": error.message]
        if let resourceName = error.resourceName { object["resourceName"] = resourceName }
        var response = json(object, status: error.status, requestID: requestID)
        response.headers.append(("x-amzn-ErrorType", error.code))
        return response
    }

    /// An IAM Identity Center OIDC error, OAuth's way: `{"error": "invalid_grant", "error_description": …}`, with the
    /// code in `x-amzn-ErrorType`.
    static func oauthError(_ error: RedshiftStandInAWSError, requestID: String) -> StandInHTTPServer.Response {
        var response = json(["error": oauthName(of: error.code), "error_description": error.message], status: error.status, contentType: "application/json",
                            requestID: requestID)
        response.headers.append(("x-amzn-ErrorType", error.code))
        return response
    }

    /// IAM Identity Center portal's error: `{"message": …}`, with the code in `x-amzn-ErrorType`.
    static func portalError(_ error: RedshiftStandInAWSError, requestID: String) -> StandInHTTPServer.Response {
        var response = json(["message": error.message], status: error.status, contentType: "application/json", requestID: requestID)
        response.headers.append(("x-amzn-ErrorType", error.code))
        return response
    }

    /// OAuth's name for an error code: "invalid_grant" for InvalidGrantException.
    static func oauthName(of code: String) -> String {
        var name = ""
        for character in code.hasSuffix("Exception") ? String(code.dropLast("Exception".count)) : code {
            if character.isUppercase, !name.isEmpty { name += "_" }
            name += character.lowercased()
        }
        return name
    }

    /// An HTML page with a title and a few short paragraphs, escaped.
    static func htmlPage(_ title: String, _ paragraphs: [String], status: Int = 200) -> StandInHTTPServer.Response {
        let text = paragraphs.map { "<p>" + StandInXML.escape($0) + "</p>" }.joined()
        return html(title, body: text, status: status)
    }

    /// An HTML page around `body`, which is already HTML.
    static func html(_ title: String, body: String, status: Int = 200) -> StandInHTTPServer.Response {
        let page = "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><title>" + StandInXML.escape(title) + "</title>"
            + "<style>body{font:15px -apple-system,sans-serif;margin:3em auto;max-width:40em;padding:0 1em}code{font-size:13px}</style>"
            + "</head><body><h1>" + StandInXML.escape(title) + "</h1>" + body + "</body></html>"
        return StandInHTTPServer.Response(status: status, headers: [("Content-Type", "text/html; charset=utf-8"), ("Cache-Control", "no-store")],
                                          body: Data(page.utf8))
    }

    /// A redirect to `location`.
    static func redirect(_ location: String) -> StandInHTTPServer.Response {
        StandInHTTPServer.Response(status: 302, headers: [("Location", location), ("Cache-Control", "no-store")], body: Data())
    }

    /// `url` with `parameters` added to its query, and "/" as its path when it has none.
    static func url(_ url: String, adding parameters: [(String, String)]) -> String {
        guard var components = URLComponents(string: url) else { return url }
        if components.path.isEmpty { components.path = "/" }
        let added = parameters.map { escaped($0.0) + "=" + escaped($0.1) }.joined(separator: "&")
        components.percentEncodedQuery = [components.percentEncodedQuery, added].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "&")
        return components.string ?? url
    }

    /// A form body (`application/x-www-form-urlencoded`).
    static func form(_ fields: [(String, String)]) -> Data {
        Data(fields.map { escaped($0.0) + "=" + escaped($0.1) }.joined(separator: "&").utf8)
    }

    /// `text` percent-encoded but for ASCII letters, digits and `-._~`.
    static func escaped(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? text
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    // MARK: Reading JSON

    /// A JSON body's object; nil when the body isn't a JSON object. An empty body is an empty object.
    static func object(_ body: Data) -> [String: Any]? {
        guard !body.isEmpty else { return [:] }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// A JSON value as a whole number; nil when it isn't one.
    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.rounded() == double, abs(double) < 1e15 else { return nil }
        return Int(double)
    }
}

/// A request's Query protocol parameters (its form, or its query), read as AWS reads them.
struct RedshiftStandInQueryParameters: Sendable {
    let pairs: [(name: String, value: String)]

    init(_ pairs: [(name: String, value: String)]) {
        self.pairs = pairs
    }

    /// A parameter's value; nil when it isn't there.
    func string(_ name: String) -> String? {
        pairs.first { $0.name == name }?.value
    }

    /// A parameter's value without the whitespace around it; nil when it isn't there or is empty.
    func text(_ name: String) -> String? {
        guard let value = string(name)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// A parameter's value, or MissingParameter.
    func required(_ name: String) throws(RedshiftStandInAWSError) -> String {
        guard let value = text(name) else { throw .missing(name) }
        return value
    }

    /// A whole number, or InvalidParameterValue for one that isn't.
    func int(_ name: String) throws(RedshiftStandInAWSError) -> Int? {
        guard let text = text(name) else { return nil }
        guard let value = Int(text) else { throw .invalid("Invalid value \(text) for \(name). It must be a whole number.") }
        return value
    }

    /// "true" or "false" (any case), or InvalidParameterValue.
    func bool(_ name: String) throws(RedshiftStandInAWSError) -> Bool? {
        guard let text = text(name) else { return nil }
        switch text.lowercased() {
        case "true": return true
        case "false": return false
        default: throw .invalid("Invalid value \(text) for \(name). It must be true or false.")
        }
    }

    /// A list's items in order: `DbGroups.DbGroup.1`, or `DbGroups.member.1`.
    func list(_ name: String, item: String) -> [String] {
        var items: [(Int, String)] = []
        for pair in pairs where pair.name.hasPrefix(name + ".") {
            let parts = pair.name.split(separator: ".")
            guard parts.count == 3, parts[1] == item || parts[1] == "member", let index = Int(parts[2]) else { continue }
            items.append((index, pair.value))
        }
        return items.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// The key and value pairs of a list of tags (`Tags.Tag.1.Key`, `Tags.Tag.1.Value`).
    func tags(_ name: String = "Tags", item: String = "Tag") -> [(key: String, value: String)] {
        var found: [Int: (key: String?, value: String?)] = [:]
        for pair in pairs where pair.name.hasPrefix(name + ".") {
            let parts = pair.name.split(separator: ".")
            guard parts.count == 4, parts[1] == item || parts[1] == "member", let index = Int(parts[2]) else { continue }
            if parts[3] == "Key" { found[index, default: (nil, nil)].key = pair.value }
            if parts[3] == "Value" { found[index, default: (nil, nil)].value = pair.value }
        }
        return found.keys.sorted().compactMap { index in found[index]?.key.map { ($0, found[index]?.value ?? "") } }
    }

    /// `MaxRecords` within `range` (`fallback` when it isn't there), or InvalidParameterValue.
    func maxRecords(_ range: ClosedRange<Int>, default fallback: Int) throws(RedshiftStandInAWSError) -> Int {
        guard let requested = try int("MaxRecords") else { return fallback }
        guard range.contains(requested) else {
            throw .invalid("MaxRecords must be between \(range.lowerBound) and \(range.upperBound).")
        }
        return requested
    }
}
