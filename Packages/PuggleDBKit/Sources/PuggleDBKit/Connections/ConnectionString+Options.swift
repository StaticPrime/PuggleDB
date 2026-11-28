extension ConnectionString {
    /// Option keys (normalized) whose values are secrets or need unsupported features. The
    /// profile can't keep them (secrets live only in the keychain), so parsing fails.
    static let rejectedOptionKeys: Set<String> = [
        "tlscertificatekeyfilepassword", "sslpemkeypassword", "proxypassword",
    ]

    /// Option keys (normalized) whose values redaction hides: the rejected ones, and `authMechanismProperties`, which
    /// may carry an AWS session token.
    static let secretBearingOptionKeys = rejectedOptionKeys.union(["authmechanismproperties"])

    /// Option keys (normalized) that fill a setting of their own rather than `extraOptions`.
    static let ownedOptionKeys: Set<String> = [
        "authsource", "authmechanism", "authmechanismproperties", "tls", "ssl", "tlsallowinvalidcertificates", "tlsinsecure",
        "tlsallowinvalidhostnames", "appname", "connecttimeoutms", "sockettimeoutms", "serverselectiontimeoutms",
        "maxpoolsize", "readpreference", "replicaset", "directconnection",
        "proxyhost", "proxyport", "proxyusername",
    ]

    /// Applies options in order. Keys PuggleDB acts on fill the components; the rest are kept,
    /// in order, as extra options ("Not supported").
    struct OptionInterpreter {
        private(set) var components: ConnectionStringComponents
        private var mechanismText: String?
        /// `authMechanismProperties`, read once the mechanism is known.
        private var mechanismProperties: [String: String] = [:]
        private var tlsKey: String?
        private var invalidCertificatesKey: String?
        private var invalidHostnamesKey: String?
        private var proxyHost: String?
        private var proxyPort: (key: String, port: Int)?
        private var proxyUsername: (key: String, username: String)?

        init(components: ConnectionStringComponents) {
            self.components = components
        }

        mutating func apply(key: String, value: String) throws(ConnectionStringError) {
            let normalized = ConnectionOption.normalize(key)
            guard !ConnectionString.rejectedOptionKeys.contains(normalized) else { throw .unsupportedSecretOption(key) }
            switch normalized {
            case "authsource":
                guard !value.isEmpty else { throw .invalidOptionValue(key: key, value: value, expected: "a database name") }
                components.auth.source = value
            case "authmechanism":
                mechanismText = value
            case "authmechanismproperties":
                // A later authMechanismProperties replaces an earlier one, as for any option.
                mechanismProperties = try Self.mechanismProperties(value)
            case "tls", "ssl":
                let enabled = try Self.bool(key, value)
                // Every tls and ssl must agree (URI options spec).
                if let tlsKey, components.isTLSEnabled != enabled { throw .conflictingOptions(tlsKey, key) }
                tlsKey = key
                components.isTLSEnabled = enabled
            case "tlsallowinvalidcertificates", "tlsinsecure":
                // Using both is an error even when they agree (URI options spec).
                if let invalidCertificatesKey, ConnectionOption.normalize(invalidCertificatesKey) != normalized {
                    throw .conflictingOptions(invalidCertificatesKey, key)
                }
                // tlsInsecure also turns off the host name check, so it can't sit beside
                // tlsAllowInvalidHostnames either.
                if normalized == "tlsinsecure", let invalidHostnamesKey { throw .conflictingOptions(invalidHostnamesKey, key) }
                invalidCertificatesKey = key
                components.allowsInvalidCertificates = try Self.bool(key, value)
            case "tlsallowinvalidhostnames":
                if let invalidCertificatesKey, ConnectionOption.normalize(invalidCertificatesKey) == "tlsinsecure" {
                    throw .conflictingOptions(invalidCertificatesKey, key)
                }
                invalidHostnamesKey = key
                components.allowsInvalidHostnames = try Self.bool(key, value)
            case "appname":
                components.appName = value.isEmpty ? nil : value
            case "connecttimeoutms":
                components.connectTimeoutMS = try Self.integer(key, value, minimum: 0, expected: "a whole number of milliseconds, 0 or more")
            case "sockettimeoutms":
                components.socketTimeoutMS = try Self.integer(key, value, minimum: 0, expected: "a whole number of milliseconds, 0 or more")
            case "serverselectiontimeoutms":
                components.serverSelectionTimeoutMS = try Self.integer(key, value, minimum: 1, expected: "a whole number of milliseconds, 1 or more")
            case "maxpoolsize":
                components.maxConnections = try Self.integer(key, value, minimum: 1, expected: "a whole number, 1 or more")
            case "readpreference":
                guard let mode = ReadPreference(connectionStringValue: value) else {
                    throw .invalidOptionValue(
                        key: key, value: value, expected: "primary, primaryPreferred, secondary, secondaryPreferred or nearest"
                    )
                }
                components.readPreference = mode
            case "replicaset":
                guard !value.isEmpty else { throw .invalidOptionValue(key: key, value: value, expected: "a replica set name") }
                components.replicaSetName = value
            case "directconnection":
                components.directConnection = try Self.bool(key, value)
            case "proxyhost":
                proxyHost = try Self.proxyHost(key, value)
            case "proxyport":
                proxyPort = (key, try Self.integer(key, value, minimum: 1, maximum: 65_535, expected: "a port number from 1 to 65535"))
            case "proxyusername":
                guard !value.isEmpty else { throw .invalidOptionValue(key: key, value: value, expected: "the proxy’s user name") }
                proxyUsername = (key, value)
            default:
                components.extraOptions.append(ConnectionOption(key: key, value: value))
            }
        }

        /// Settles what depends on more than one option: the mechanism needs the username and
        /// password, and a direct connection needs a single host.
        mutating func finish(username: String?) throws(ConnectionStringError) -> ConnectionStringComponents {
            components.auth.username = username ?? ""
            components.auth.mechanism = try Self.mechanism(mechanismText, username: username, hasPassword: components.password != nil)
            components.auth.properties = try Self.checked(mechanismProperties, for: components.auth.mechanism, username: username)
            if components.directConnection == true {
                switch components.endpoint {
                case .srv: throw .directConnectionWithSRV
                case .hosts(let hosts): guard hosts.count == 1 else { throw .directConnectionWithMultipleHosts }
                }
            }
            try finishProxy()
            return components
        }

        /// A SOCKS5 proxy from `proxyHost`, with `proxyPort` (1080 by default) and `proxyUsername`; the port and
        /// user name mean nothing without the host (URI options spec).
        private mutating func finishProxy() throws(ConnectionStringError) {
            guard let proxyHost else {
                if let key = proxyPort?.key ?? proxyUsername?.key { throw .proxyOptionWithoutHost(key) }
                return
            }
            components.proxy = ProxySettings(kind: .socks5, host: proxyHost, port: proxyPort?.port ?? 1080, username: proxyUsername?.username ?? "")
        }

        /// A host name, or an IP address with or without brackets.
        private static func proxyHost(_ key: String, _ value: String) throws(ConnectionStringError) -> String {
            var host = value
            if host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 { host = String(host.dropFirst().dropLast()) }
            let invalid = host.isEmpty || host.contains { $0.isWhitespace || "@/?#[],\\\"%".contains($0) || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
            guard !invalid else { throw .invalidOptionValue(key: key, value: value, expected: "the proxy’s host name or IP address") }
            return host
        }

        private static func mechanism(_ text: String?, username: String?, hasPassword: Bool) throws(ConnectionStringError) -> Authentication.Mechanism {
            guard let text else { return username == nil ? .none : .automatic }
            let mechanism: Authentication.Mechanism
            switch text.uppercased().replacingOccurrences(of: "_", with: "-") {
            case "SCRAM-SHA-1": mechanism = .scramSHA1
            case "SCRAM-SHA-256": mechanism = .scramSHA256
            case "MONGODB-X509": mechanism = .x509
            case "PLAIN": mechanism = .plain
            case "GSSAPI": mechanism = .gssapi
            case "MONGODB-AWS": mechanism = .aws
            case "MONGODB-OIDC": mechanism = .oidc
            case "":
                throw .invalidOptionValue(
                    key: "authMechanism", value: text, expected: ConnectionStringError.supportedMechanisms.replacingOccurrences(of: " and ", with: " or ")
                )
            default: throw .unsupportedAuthMechanism(text)
            }
            if mechanism.requiresUsername, username == nil { throw .mechanismNeedsUsername(mechanism.rawValue) }
            if !mechanism.usesPassword, hasPassword { throw .mechanismTakesNoPassword(mechanism.rawValue) }
            return mechanism
        }

        /// Reads `authMechanismProperties`: `NAME:value` pairs separated by commas, where a value may hold colons
        /// (`TOKEN_RESOURCE:mongodb://cluster`). Names are matched in any case and kept in their canonical spelling. A
        /// session token anywhere in it is refused before anything else is read, so no error quotes a piece of one.
        private static func mechanismProperties(_ text: String) throws(ConnectionStringError) -> [String: String] {
            if text.uppercased().contains(Authentication.Property.awsSessionToken) {
                throw .secretMechanismProperty(Authentication.Property.awsSessionToken)
            }
            var properties: [String: String] = [:]
            for pair in text.split(separator: ",") {
                guard let colon = pair.firstIndex(of: ":"), colon != pair.startIndex else { throw .malformedMechanismProperties }
                let name = String(pair[..<colon])
                let value = String(pair[pair.index(after: colon)...])
                let canonical = Authentication.canonicalPropertyName(name) ?? name
                if canonical == Authentication.Property.allowedHosts { throw .mechanismPropertyNotAllowed(canonical) }
                properties[canonical] = value
            }
            return properties
        }

        /// The properties checked against the mechanism, as the authentication spec's rules have them: only the
        /// mechanism's own, each with a value it takes, and for OIDC's environments the combinations the spec allows.
        private static func checked(
            _ properties: [String: String],
            for mechanism: Authentication.Mechanism,
            username: String?
        ) throws(ConnectionStringError) -> [String: String] {
            guard !properties.isEmpty else { return [:] }
            let taken = Authentication.propertyNames(of: mechanism)
            var checked: [String: String] = [:]
            for name in properties.keys.sorted() {
                guard taken.contains(name), let value = properties[name] else {
                    throw .unsupportedMechanismProperty(name: name, mechanism: mechanism.connectionStringValue)
                }
                if let problem = Authentication.problem(name: name, value: value) {
                    switch problem {
                    case let .invalidValue(name, value, expected): throw .invalidMechanismProperty(name: name, value: value, expected: expected)
                    case .missingValue(let name): throw .invalidMechanismProperty(name: name, value: "", expected: "")
                    }
                }
                checked[name] = Self.canonicalValue(value, of: name)
            }
            if mechanism == .oidc {
                let environment = checked[Authentication.Property.environment]
                let needsResource = environment == "azure" || environment == "gcp"
                if checked[Authentication.Property.tokenResource] != nil, !needsResource { throw .tokenResourceNeedsEnvironment }
                if let environment, needsResource, checked[Authentication.Property.tokenResource] == nil {
                    throw .environmentNeedsTokenResource(environment)
                }
                if let environment, environment == "test", username != nil { throw .environmentTakesNoUsername(environment) }
            }
            return checked
        }

        /// Values from a fixed list in the spelling PuggleDB keeps; anything else as written.
        private static func canonicalValue(_ value: String, of name: String) -> String {
            switch name {
            case Authentication.Property.canonicalizeHostName:
                HostNameCanonicalization(propertyValue: value)?.rawValue ?? value
            case Authentication.Property.environment:
                value.lowercased()
            default:
                value
            }
        }

        private static func bool(_ key: String, _ value: String) throws(ConnectionStringError) -> Bool {
            switch value.lowercased() {
            case "true": return true
            case "false": return false
            default: throw .invalidOptionValue(key: key, value: value, expected: "true or false")
            }
        }

        private static func integer(_ key: String, _ value: String, minimum: Int, maximum: Int = Int(Int32.max), expected: String) throws(ConnectionStringError) -> Int {
            guard let number = Int(decimalDigits: value[...]), number >= minimum, number <= maximum else {
                throw .invalidOptionValue(key: key, value: value, expected: expected)
            }
            return number
        }
    }
}
