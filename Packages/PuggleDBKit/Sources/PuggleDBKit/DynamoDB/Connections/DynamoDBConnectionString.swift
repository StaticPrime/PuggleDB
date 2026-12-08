import Foundation

/// Amazon DynamoDB's connection strings and the text people paste to set one up:
///
/// - PuggleDB's `dynamodb://` links, which Copy URI writes: `dynamodb://us-east-1?profile=analytics` (an AWS Region),
///   `dynamodb://localhost:8000` (DynamoDB local), `dynamodb://vpce-0abc.dynamodb.us-east-1.vpce.amazonaws.com` (a
///   custom endpoint, over HTTPS);
/// - an endpoint's address: `https://dynamodb.us-east-1.amazonaws.com`, its FIPS form (`dynamodb-fips.…`), its
///   dual-stack form (`….api.aws`), an account-based one (`123456789012.ddb.us-east-1.amazonaws.com`), China's
///   (`….amazonaws.com.cn`), a VPC endpoint's, or DynamoDB local's (`http://localhost:8000`);
/// - a DAX cluster's endpoint, as AWS writes it: `daxs://my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com`
///   (TLS) or `dax://…` (unencrypted);
/// - a table's ARN: `arn:aws:dynamodb:us-east-1:123456789012:table/Orders`, for its region, account and table;
/// - exported AWS keys: `export AWS_ACCESS_KEY_ID=…` lines (with the secret access key, session token and region), or a
///   credential process's JSON (`{"Version": 1, "AccessKeyId": …}`).
///
/// Links never hold secrets: one that names a secret access key, a session token or a password is refused. Pasted
/// keys are the only text whose secrets are read, for the keychain.
public enum DynamoDBConnectionString {
    public static let scheme = "dynamodb://"
    public static let daxScheme = "dax://"
    public static let daxTLSScheme = "daxs://"

    /// What a string gives a new connection: its settings, the secrets of pasted keys, a table to open, and when pasted
    /// temporary keys expire.
    public struct Parsed: Sendable {
        public var profile: DynamoDBProfile
        /// The secret access key and session token of pasted keys; empty for every other form.
        public var secrets: ConnectionSecrets
        /// The table a table's ARN names.
        public var table: String?
        /// When pasted temporary keys expire, when the text says.
        public var expiration: Date?

        public init(profile: DynamoDBProfile, secrets: ConnectionSecrets = ConnectionSecrets(), table: String? = nil, expiration: Date? = nil) {
            self.profile = profile
            self.secrets = secrets
            self.table = table
            self.expiration = expiration
        }
    }

    // MARK: Reading

    /// Reads a string into a new connection's settings. Throws `DatabaseError.configuration` with a sentence for text
    /// that isn't DynamoDB's, an option that can't be read, and a link that holds a secret.
    public static func parse(_ text: String) throws -> Parsed {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw problem("Paste a dynamodb:// link, an endpoint’s address, a DAX cluster’s endpoint or a table’s ARN.") }
        if let keys = try pastedKeys(trimmed) { return keys }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("arn:") { return try tableARN(trimmed) }
        if lower.hasPrefix(daxScheme) || lower.hasPrefix(daxTLSScheme) { return try dax(trimmed, usesTLS: lower.hasPrefix(daxTLSScheme)) }
        if lower.hasPrefix(scheme) { return try link(trimmed) }
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") { return try address(trimmed) }
        // A bare host: an endpoint's, or a region's code.
        if DynamoDBEndpoints.isRegionCode(lower) { return try link(scheme + lower) }
        if !trimmed.contains(" "), trimmed.contains(".") || lower.hasPrefix("localhost") { return try address("https://" + trimmed) }
        throw problem("That isn’t an Amazon DynamoDB connection string. Paste a dynamodb:// link, an endpoint’s address, a DAX cluster’s endpoint "
            + "or a table’s ARN.")
    }

    /// Whether `text` looks like Amazon DynamoDB's rather than another kind's, for pasting: a `dynamodb://`, `dax://` or
    /// `daxs://` link, a DynamoDB or DAX endpoint's address, a DynamoDB table's ARN, or exported AWS keys.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if [scheme, daxScheme, daxTLSScheme].contains(where: lower.hasPrefix) { return true }
        if lower.hasPrefix("arn:"), lower.split(separator: ":").dropFirst(2).first == "dynamodb" { return true }
        if lower.hasPrefix("export aws_") || lower.hasPrefix("aws_access_key_id=") || (lower.hasPrefix("{") && lower.contains("\"accesskeyid\"")) {
            return true
        }
        guard let host = URL(string: lower.contains("://") ? lower : "https://" + lower)?.host else { return false }
        return isDynamoDBHost(host) || host.contains(".dax-clusters.")
    }

    /// Whether a host is one of DynamoDB's AWS endpoints (regional, FIPS, dual-stack, account-based or a VPC endpoint's).
    static func isDynamoDBHost(_ host: String) -> Bool {
        let host = host.lowercased()
        let awsDomains = ["amazonaws.com", "amazonaws.com.cn", "api.aws", "api.amazonwebservices.com.cn", "amazonaws.eu", "api.amazonwebservices.eu"]
        guard awsDomains.contains(where: { host.hasSuffix("." + $0) }) else { return false }
        let labels = host.split(separator: ".").map(String.init)
        return labels.contains { $0 == "dynamodb" || $0 == "dynamodb-fips" || $0 == "ddb" } || host.hasPrefix("dynamodb.") || host.hasPrefix("dynamodb-fips.")
    }

    /// A `dynamodb://` link: a region's code, an endpoint's host (HTTPS, or HTTP for this Mac's), then options.
    private static func link(_ text: String) throws -> Parsed {
        let rest = text.dropFirst(scheme.count)
        let (authority, query) = split(rest)
        if authority.contains("@") { throw problem("A dynamodb:// link names no user or password: AWS keys come from the connection’s AWS settings.") }
        var profile = DynamoDBProfile()
        let lowerAuthority = authority.lowercased()
        if DynamoDBEndpoints.isRegionCode(lowerAuthority) {
            profile.deployment = .aws
            profile.region = lowerAuthority
        } else if lowerAuthority.isEmpty {
            profile.deployment = .aws
        } else {
            let host = hostAndPort(lowerAuthority).host
            let scheme = DynamoDBEndpoints.isLoopback(host) ? "http" : "https"
            profile = try endpointProfile(URL(string: scheme + "://" + authority), text: text)
        }
        try apply(query, to: &profile)
        return Parsed(profile: profile)
    }

    /// An endpoint's address: AWS's own hosts set the region, FIPS, dual-stack and the account; this Mac's is DynamoDB
    /// local; any other host is a custom endpoint.
    private static func address(_ text: String) throws -> Parsed {
        let (base, query) = split(Substring(text))
        var profile = try endpointProfile(URL(string: String(base)), text: text)
        try apply(query, to: &profile)
        return Parsed(profile: profile)
    }

    /// The settings an endpoint's URL makes.
    private static func endpointProfile(_ url: URL?, text: String) throws -> DynamoDBProfile {
        guard let url, let host = url.host?.lowercased(), !host.isEmpty else {
            throw problem("\(text) isn’t an address PuggleDB can read.")
        }
        if url.user != nil || url.password != nil {
            throw problem("A DynamoDB address names no user or password: AWS keys come from the connection’s AWS settings.")
        }
        var profile = DynamoDBProfile()
        if DynamoDBEndpoints.isLoopback(host) {
            profile.deployment = .local
            profile.endpointURL = url.absoluteString.hasSuffix("/") ? String(url.absoluteString.dropLast()) : url.absoluteString
            if profile.endpointURL == DynamoDBProfile.defaultLocalEndpoint { profile.endpointURL = "" }
            profile.aws.keys = .localPlaceholder(accessKeyID: AWSKeySource.defaultLocalAccessKeyID)
            return profile
        }
        if url.scheme?.lowercased() == "http" {
            throw problem("PuggleDB sends DynamoDB requests over plain HTTP only to this Mac or to DynamoDB local. Use an https:// address.")
        }
        if let regional = regionalEndpoint(host), url.port == nil || url.port == 443, url.path.isEmpty || url.path == "/" {
            profile.deployment = .aws
            profile.region = regional.region
            profile.usesFIPS = regional.fips
            profile.usesDualStack = regional.dualStack
            if let account = regional.account { profile.accountID = account }
            return profile
        }
        profile.deployment = .customEndpoint
        profile.endpointURL = url.absoluteString.hasSuffix("/") ? String(url.absoluteString.dropLast()) : url.absoluteString
        return profile
    }

    /// What an AWS DynamoDB host says: "dynamodb.us-east-1.amazonaws.com", "dynamodb-fips.us-east-2.amazonaws.com",
    /// "dynamodb.eu-west-1.api.aws", "123456789012.ddb.us-east-1.amazonaws.com"; nil for any other host (a VPC
    /// endpoint's is a custom endpoint).
    static func regionalEndpoint(_ host: String) -> (region: String, fips: Bool, dualStack: Bool, account: String?)? {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count >= 4, DynamoDBEndpoints.isRegionCode(labels[2]) || DynamoDBEndpoints.isRegionCode(labels[1]) else { return nil }
        let domain: String
        let region: String
        var account: String?
        var fips = false
        if labels[0] == "dynamodb" || labels[0] == "dynamodb-fips", DynamoDBEndpoints.isRegionCode(labels[1]) {
            fips = labels[0] == "dynamodb-fips"
            region = labels[1]
            domain = labels.dropFirst(2).joined(separator: ".")
        } else if DynamoDBEndpoints.isAccountID(labels[0]), labels[1] == "ddb", DynamoDBEndpoints.isRegionCode(labels[2]) {
            account = labels[0]
            region = labels[2]
            domain = labels.dropFirst(3).joined(separator: ".")
        } else {
            return nil
        }
        let partition = DynamoDBPartition.of(region: region)
        if domain == partition.dnsSuffix { return (region, fips, false, account) }
        if domain == partition.dualStackDNSSuffix { return (region, fips, true, account) }
        return nil
    }

    /// A DAX cluster's endpoint: its region from the host, or the link's `region`.
    private static func dax(_ text: String, usesTLS: Bool) throws -> Parsed {
        let rest = text.dropFirst(usesTLS ? daxTLSScheme.count : daxScheme.count)
        let (authority, query) = split(rest)
        let (host, port) = hostAndPort(authority.lowercased())
        guard !host.isEmpty, !authority.contains("@") else { throw problem("\(text) isn’t a DAX cluster’s endpoint PuggleDB can read.") }
        var profile = DynamoDBProfile()
        profile.deployment = .dax
        let labels = host.split(separator: ".").map(String.init)
        let clusterName = labels.count > 2 && labels.contains("dax-clusters") ? labels[0] : ""
        profile.dax = DynamoDBDAXSettings(clusterEndpoint: port.map { host + ":" + $0 } ?? host, usesTLS: usesTLS, clusterName: clusterName)
        if let index = labels.firstIndex(of: "dax-clusters"), index + 1 < labels.count, DynamoDBEndpoints.isRegionCode(labels[index + 1]) {
            profile.region = labels[index + 1]
        }
        try apply(query, to: &profile)
        return Parsed(profile: profile)
    }

    /// A table's ARN: `arn:<partition>:dynamodb:<region>:<account>:table/<name>`, perhaps with `/index/…` or
    /// `/stream/…` after it.
    private static func tableARN(_ text: String) throws -> Parsed {
        guard let arn = AWSARN(text), arn.service == "dynamodb", DynamoDBEndpoints.isRegionCode(arn.region) else {
            throw problem("\(text) isn’t a DynamoDB table’s ARN, like arn:aws:dynamodb:us-east-1:123456789012:table/Orders.")
        }
        var profile = DynamoDBProfile()
        profile.region = arn.region
        if DynamoDBEndpoints.isAccountID(arn.account) { profile.accountID = arn.account }
        let parts = arn.resource.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let table = parts.count >= 2 && parts[0] == "table" && !parts[1].isEmpty ? parts[1] : nil
        return Parsed(profile: profile, table: table)
    }

    // MARK: Options

    /// Applies a link's options. Throws a sentence for one that can't be read, and for a secret.
    private static func apply(_ query: Substring?, to profile: inout DynamoDBProfile) throws {
        guard let query, !query.isEmpty else { return }
        var assumeRole = profile.aws.assumeRole ?? AWSAssumeRoleSettings()
        for pair in query.split(separator: "&") where !pair.isEmpty {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = decoded(parts[0]).lowercased().replacingOccurrences(of: "-", with: "_")
            let value = parts.count > 1 ? decoded(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            if holdsSecret(key) {
                throw problem("Links never hold AWS secrets, so PuggleDB didn’t read this one. Enter the secret access key in the connection’s AWS "
                    + "settings, where your keychain keeps it.")
            }
            switch key {
            case "region":
                guard DynamoDBEndpoints.isRegionCode(value.lowercased()) else { throw problem("\(value) isn’t an AWS Region’s code, like us-east-1.") }
                profile.region = value.lowercased()
            case "profile", "aws_profile":
                profile.aws.keys = .profile(name: value)
            case "aws_credentials", "credentials":
                switch value.lowercased() {
                case "environment", "env": profile.aws.keys = .environment
                case "local", "placeholder": profile.aws.keys = .localPlaceholder(accessKeyID: AWSKeySource.defaultLocalAccessKeyID)
                default: throw problem("aws_credentials=\(value) isn’t one PuggleDB knows: use environment.")
                }
            case "access_key_id", "aws_access_key_id":
                profile.aws.keys = profile.deployment == .local ? .localPlaceholder(accessKeyID: value) : .accessKey(accessKeyID: value)
            case "role_arn": assumeRole.roleARN = value
            case "external_id": assumeRole.externalID = value
            case "mfa_serial": assumeRole.mfaSerial = value
            case "role_session_name": assumeRole.roleSessionName = value
            case "duration_seconds":
                guard let seconds = Int(value), (900...43_200).contains(seconds) else {
                    throw problem("duration_seconds must be from 900 to 43200, not \(value).")
                }
                assumeRole.durationSeconds = seconds
            case "fips", "use_fips_endpoint": profile.usesFIPS = try bool(value, key: key)
            case "dualstack", "dual_stack", "use_dualstack_endpoint": profile.usesDualStack = try bool(value, key: key)
            case "account_id", "aws_account_id":
                guard DynamoDBEndpoints.isAccountID(value) else { throw problem("account_id must be an AWS account’s 12 digits, not \(value).") }
                profile.accountID = value
            case "account_id_endpoint_mode":
                guard let mode = DynamoDBAccountIDEndpointMode(rawValue: value.lowercased()) else {
                    throw problem("account_id_endpoint_mode is preferred, disabled or required, not \(value).")
                }
                profile.accountIDEndpointMode = mode
            case "streams_endpoint":
                profile.streamsEndpointURL = value
            case "cluster_name":
                if var dax = profile.dax {
                    dax.clusterName = value
                    profile.dax = dax
                }
            case "read_only", "readonly":
                profile.isReadOnly = try bool(value, key: key)
            default:
                profile.extraParameters[key] = value
            }
        }
        if DynamoDBSignInFlow.isUsed(assumeRole) { profile.aws.assumeRole = assumeRole }
    }

    /// Whether an option names a secret, which links never hold.
    static func holdsSecret(_ key: String) -> Bool {
        ["secret", "password", "token", "passphrase"].contains { key.contains($0) }
    }

    private static func bool(_ value: String, key: String) throws -> Bool {
        switch value.lowercased() {
        case "", "true", "1", "yes", "on": return true
        case "false", "0", "no", "off": return false
        default: throw problem("\(key)=\(value) isn’t true or false.")
        }
    }

    // MARK: Pasted keys

    /// Exported AWS keys (`export AWS_ACCESS_KEY_ID=…` lines, or a credential process's JSON), as an access key with its
    /// secrets; nil when the text is neither.
    static func pastedKeys(_ text: String) throws -> Parsed? {
        var values: [String: String] = [:]
        var expiration: Date?
        if text.hasPrefix("{") {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], object["AccessKeyId"] != nil else { return nil }
            values["AWS_ACCESS_KEY_ID"] = object["AccessKeyId"] as? String
            values["AWS_SECRET_ACCESS_KEY"] = object["SecretAccessKey"] as? String
            values["AWS_SESSION_TOKEN"] = object["SessionToken"] as? String
            values["AWS_ACCOUNT_ID"] = object["AccountId"] as? String
            expiration = (object["Expiration"] as? String).flatMap(date)
        } else {
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard let first = lines.first, first.uppercased().hasPrefix("EXPORT AWS_") || first.uppercased().hasPrefix("AWS_") || first.uppercased().hasPrefix("SET AWS_")
                || first.hasPrefix("$Env:AWS_") else { return nil }
            for line in lines {
                var assignment = line
                for prefix in ["export ", "set ", "$Env:"] where assignment.lowercased().hasPrefix(prefix.lowercased()) {
                    assignment = String(assignment.dropFirst(prefix.count))
                }
                guard let equals = assignment.firstIndex(of: "=") else { continue }
                let name = assignment[..<equals].trimmingCharacters(in: .whitespaces).uppercased()
                var value = assignment[assignment.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                if value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote { value = String(value.dropFirst().dropLast()) }
                values[name] = value
            }
            expiration = values["AWS_CREDENTIAL_EXPIRATION"].flatMap(date)
            guard values["AWS_ACCESS_KEY_ID"] != nil else { return nil }
        }
        guard let id = values["AWS_ACCESS_KEY_ID"].flatMap({ $0.isEmpty ? nil : $0 }) else { return nil }
        guard let secret = values["AWS_SECRET_ACCESS_KEY"].flatMap({ $0.isEmpty ? nil : $0 }) else {
            throw problem("The pasted keys have no secret access key (AWS_SECRET_ACCESS_KEY). Paste all of them.")
        }
        var profile = DynamoDBProfile()
        profile.aws.keys = .accessKey(accessKeyID: id)
        if let region = (values["AWS_REGION"] ?? values["AWS_DEFAULT_REGION"])?.lowercased(), DynamoDBEndpoints.isRegionCode(region) { profile.region = region }
        if let account = values["AWS_ACCOUNT_ID"], DynamoDBEndpoints.isAccountID(account) { profile.accountID = account }
        let token = values["AWS_SESSION_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        return Parsed(profile: profile, secrets: ConnectionSecrets(awsSessionToken: token, awsSecretAccessKey: secret), expiration: expiration)
    }

    /// An RFC 3339 date, with or without fractions of a second.
    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    // MARK: Writing

    /// The `dynamodb://` link (or `dax://`, `daxs://`) for a profile, without secrets: where requests go, then the
    /// settings that differ from a new connection's. Reading it back gives the same settings. TLS, SSH and the proxy
    /// aren't written.
    public static func format(_ profile: DynamoDBProfile) -> String {
        var base: String
        var options: [(String, String)] = []
        switch profile.deployment {
        case .aws:
            base = scheme + profile.region.trimmingCharacters(in: .whitespaces).lowercased()
        case .local:
            let url = profile.effectiveEndpointURL
            base = scheme + (url.map(authority) ?? "localhost:8000")
        case .customEndpoint:
            if let url = profile.effectiveEndpointURL {
                base = url.scheme?.lowercased() == "http" ? url.absoluteString : scheme + authority(url) + url.path
            } else {
                base = scheme
            }
            if !profile.region.isEmpty { options.append(("region", profile.region.lowercased())) }
            if !profile.streamsEndpointURL.isEmpty { options.append(("streams_endpoint", profile.streamsEndpointURL)) }
        case .dax:
            let dax = profile.dax ?? DynamoDBDAXSettings()
            base = (dax.usesTLS ? daxTLSScheme : daxScheme) + dax.clusterEndpoint.trimmingCharacters(in: .whitespaces)
            let named = dax.clusterEndpoint.lowercased().split(separator: ".").map(String.init)
            if let index = named.firstIndex(of: "dax-clusters"), index + 1 < named.count, named[index + 1] == profile.region.lowercased() {
                // The host says the region.
            } else if !profile.region.isEmpty {
                options.append(("region", profile.region.lowercased()))
            }
        }
        if profile.deployment == .aws || profile.deployment == .dax {
            if profile.usesFIPS { options.append(("fips", "true")) }
            if profile.usesDualStack { options.append(("dualstack", "true")) }
        }
        if !profile.effectiveAccountID.isEmpty { options.append(("account_id", profile.effectiveAccountID)) }
        if profile.accountIDEndpointMode != DynamoDBProfile().accountIDEndpointMode {
            options.append(("account_id_endpoint_mode", profile.accountIDEndpointMode.rawValue))
        }
        switch profile.aws.keys {
        case .accessKey(let id) where !id.isEmpty: options.append(("access_key_id", id))
        case .environment: options.append(("aws_credentials", "environment"))
        case .profile(let name): options.append(("profile", name))
        case .localPlaceholder(let id) where id != AWSKeySource.defaultLocalAccessKeyID: options.append(("access_key_id", id))
        default: break
        }
        if let role = profile.aws.assumeRole, DynamoDBSignInFlow.isUsed(role) {
            options.append(("role_arn", role.roleARN))
            if !role.externalID.isEmpty { options.append(("external_id", role.externalID)) }
            if !role.mfaSerial.isEmpty { options.append(("mfa_serial", role.mfaSerial)) }
            if !role.roleSessionName.isEmpty { options.append(("role_session_name", role.roleSessionName)) }
            if let duration = role.durationSeconds { options.append(("duration_seconds", String(duration))) }
        }
        if profile.isReadOnly { options.append(("read_only", "true")) }
        for (key, value) in profile.extraParameters.sorted(by: { $0.key < $1.key }) { options.append((key, value)) }
        guard !options.isEmpty else { return base }
        return base + "?" + options.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&")
    }

    // MARK: Support

    /// "host:port", or the host alone when the port is the scheme's own.
    private static func authority(_ url: URL) -> String {
        let host = url.host ?? ""
        guard let port = url.port else { return host }
        return host + ":" + String(port)
    }

    /// The part before `?` and the query after it.
    private static func split(_ text: Substring) -> (Substring, Substring?) {
        guard let mark = text.firstIndex(of: "?") else {
            return (text.hasSuffix("/") ? text.dropLast() : text, nil)
        }
        let base = text[..<mark]
        return (base.hasSuffix("/") ? base.dropLast() : base, text[text.index(after: mark)...])
    }

    private static func hostAndPort(_ text: String) -> (host: String, port: String?) {
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            let host = String(text[...close])
            let rest = text[text.index(after: close)...]
            return (host, rest.hasPrefix(":") ? String(rest.dropFirst()) : nil)
        }
        guard let colon = text.lastIndex(of: ":") else { return (text, nil) }
        return (String(text[..<colon]), String(text[text.index(after: colon)...]))
    }

    private static func decoded(_ text: Substring) -> String {
        String(text).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(text)
    }

    private static func problem(_ message: String) -> DatabaseError {
        DatabaseError.configuration(message: message)
    }
}
