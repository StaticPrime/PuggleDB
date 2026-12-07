import Foundation

/// The IAM role a COPY or UNLOAD works as: the only authorization PuggleDB writes. Access keys, secret keys and session
/// tokens are never written, so none ever appears in a statement, its review, the query history or a log.
public enum RedshiftIAMRole: Hashable, Sendable, Codable {
    /// `IAM_ROLE default`: the role the cluster or Serverless namespace has as its default.
    case `default`
    /// One role's ARN, or up to ten chained, each taking on the next: `IAM_ROLE 'arn:…:role/a,arn:…:role/b'`.
    case chain([String])

    /// The most roles Redshift chains.
    public static let maxChained = 10

    /// Roles as a person writes them: `default`, or ARNs separated by commas, spaces or lines.
    public init(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "default" {
            self = .default
        } else {
            self = .chain(trimmed.components(separatedBy: CharacterSet(charactersIn: ",").union(.whitespacesAndNewlines)).filter { !$0.isEmpty })
        }
    }

    /// The roles as `init(text:)` reads them: `default`, or the ARNs a line each.
    public var text: String {
        switch self {
        case .default: "default"
        case .chain(let roles): roles.joined(separator: "\n")
        }
    }

    /// `IAM_ROLE default`, or `IAM_ROLE 'arn:aws:iam::123456789012:role/Loader'` with the chained ARNs joined by commas.
    public var clause: String {
        switch self {
        case .default: "IAM_ROLE default"
        case .chain(let roles): "IAM_ROLE " + RedshiftLiterals.string(roles.joined(separator: ","))
        }
    }

    /// Why the role can't be written; nil when it can.
    public var problem: String? {
        guard case .chain(let roles) = self else { return nil }
        if roles.isEmpty { return "Choose the IAM role Amazon Redshift works as, or its default role." }
        if roles.count > Self.maxChained {
            return "Amazon Redshift chains at most \(Self.maxChained) IAM roles, and there are \(roles.count)."
        }
        if let secret = roles.lazy.compactMap({ RedshiftS3Secrets.problem(in: $0) }).first { return secret }
        if let wrong = roles.first(where: { !Self.isRoleARN($0) }) {
            return "“\(wrong)” isn’t an IAM role’s ARN, which reads arn:aws:iam::123456789012:role/name."
        }
        return nil
    }

    /// Whether text is an IAM role's ARN: `arn:aws:iam::<12 digits>:role/<path and name>`, in any AWS partition.
    static func isRoleARN(_ text: String) -> Bool {
        let parts = text.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0] == "arn", parts[1] == "aws" || parts[1].hasPrefix("aws-"), parts[2] == "iam", parts[3].isEmpty,
              parts[4].count == 12, parts[4].allSatisfy({ $0.isASCII && $0.isNumber }), parts[5].hasPrefix("role/") else { return false }
        let name = parts[5].dropFirst("role/".count)
        return !name.isEmpty && !name.hasSuffix("/") && name.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "+=.@_-/".unicodeScalars.contains(scalar))
        }
    }
}

/// What keeps AWS secrets out of COPY and UNLOAD: text that looks like an access key, or names a secret key or a session
/// token, is refused wherever it's typed, so it's never sent.
public enum RedshiftS3Secrets {
    /// The sentence that says how COPY and UNLOAD are authorized, for their sheets.
    public static let roleOnly = "PuggleDB writes COPY and UNLOAD with an IAM role only, never with access keys or session tokens, "
        + "so none ends up in a statement, its review, the query history or a log."

    /// Why text can't go into a statement: it looks like an AWS access key ID, or names a secret key, a session token or
    /// key-based credentials. Nil when it doesn't.
    public static func problem(in text: String) -> String? {
        let lowered = text.lowercased()
        let names = ["secret_access_key", "access_key_id", "session_token", "aws_secret", "aws_access_key", "master_symmetric_key"]
        guard containsAccessKeyID(text) || names.contains(where: { lowered.contains($0) }) else { return nil }
        return "That looks like an AWS key or token. " + roleOnly + " Give the cluster an IAM role that can reach the bucket, and choose that role here."
    }

    /// Whether text holds what reads as an access key ID: AKIA or ASIA and 16 more capital letters and digits, on its own.
    static func containsAccessKeyID(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        func isKeyScalar(_ scalar: Unicode.Scalar) -> Bool { ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar) }
        var index = 0
        while index + 20 <= scalars.count {
            let prefix = String(String.UnicodeScalarView(scalars[index..<index + 4]))
            if prefix == "AKIA" || prefix == "ASIA", scalars[index..<index + 20].allSatisfy(isKeyScalar),
               index == 0 || !isKeyScalar(scalars[index - 1]), index + 20 == scalars.count || !isKeyScalar(scalars[index + 20]) {
                return true
            }
            index += 1
        }
        return false
    }

    /// Whether text is an Amazon S3 location: `s3://bucket` with a key or a prefix after it, or none.
    static func isS3Path(_ text: String) -> Bool {
        guard text.lowercased().hasPrefix("s3://") else { return false }
        let bucket = text.dropFirst(5).prefix { $0 != "/" }
        return bucket.count >= 3 && !text.contains(where: \.isNewline)
    }

    /// Whether text is an AWS Region's name, such as us-east-1 or us-gov-west-1.
    static func isRegion(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return parts.count >= 3 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber) } }
            && parts.last?.allSatisfy(\.isNumber) == true
    }
}


/// Names typed into the COPY and UNLOAD sheets (a table, a list of columns), read as Redshift reads them in SQL: bare or
/// in double quotes, folded to lower case unless the session keeps quoted names' case.
public enum RedshiftS3Names {
    /// A table typed as `name`, `schema.name` or `database.schema.name` (each part bare or in double quotes), as Redshift
    /// resolves it in `database`, a name without a schema being in `schema`. Nil when the text isn't such a name, or names
    /// another database: COPY loads only into the database it runs in, and UNLOAD reads from it.
    public static func table(_ typed: String, database: String, schema: String, caseSensitive: Bool = false) -> RelationalObjectRef? {
        guard let parts = split(typed.trimmingCharacters(in: .whitespacesAndNewlines), at: "."), (1...3).contains(parts.count) else { return nil }
        let written = parts.map { $0.trimmingCharacters(in: .whitespaces) }
        guard written.allSatisfy(isName) else { return nil }
        let names = written.map { RedshiftSQLNames.resolved($0, caseSensitive: caseSensitive) }
        switch names.count {
        case 1:
            return RelationalObjectRef(database: database, schema: schema, name: names[0])
        case 2:
            return RelationalObjectRef(database: database, schema: names[0], name: names[1])
        default:
            guard RedshiftSQLNames.same(names[0], database) else { return nil }
            return RelationalObjectRef(database: database, schema: names[1], name: names[2])
        }
    }

    /// Column names typed separated by commas, as Redshift resolves them: [] when none are typed, nil when one isn't a
    /// name.
    public static func columns(_ typed: String, caseSensitive: Bool = false) -> [String]? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let parts = split(trimmed, at: ",") else { return nil }
        let written = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard written.allSatisfy(isName) else { return nil }
        return written.map { RedshiftSQLNames.resolved($0, caseSensitive: caseSensitive) }
    }

    /// Text split at a separator outside double quotes; nil when a quote is left open.
    private static func split(_ text: String, at separator: Character) -> [String]? {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for character in text {
            if character == "\"" { quoted.toggle() }
            if character == separator, !quoted {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        return quoted ? nil : parts + [current]
    }

    /// Whether text is one name: in double quotes, not empty, with each double quote in it doubled; or bare, a letter or
    /// `_` then letters, digits, `_` and `$`.
    static func isName(_ text: String) -> Bool {
        if text.hasPrefix("\"") {
            guard text.count >= 3, text.hasSuffix("\"") else { return false }
            var inner = text.dropFirst().dropLast()[...]
            while let quote = inner.firstIndex(of: "\"") {
                let next = inner.index(after: quote)
                guard next < inner.endIndex, inner[next] == "\"" else { return false }
                inner = inner[inner.index(after: next)...]
            }
            return true
        }
        guard let first = text.first, first == "_" || first.isLetter else { return false }
        return text.allSatisfy { $0 == "_" || $0 == "$" || $0.isLetter || $0.isNumber }
    }
}
