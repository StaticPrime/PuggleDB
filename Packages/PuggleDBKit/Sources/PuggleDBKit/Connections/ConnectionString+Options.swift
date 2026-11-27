extension ConnectionString {
    /// Option keys (normalized) whose values are secrets or need unsupported features. The
    /// profile can't keep them (secrets live only in the keychain), so parsing fails.
    static let rejectedOptionKeys: Set<String> = [
        "tlscertificatekeyfilepassword", "sslpemkeypassword", "proxypassword", "authmechanismproperties",
    ]

    /// Option keys (normalized) that fill a setting of their own rather than `extraOptions`.
    static let ownedOptionKeys: Set<String> = [
        "authsource", "authmechanism", "tls", "ssl", "tlsallowinvalidcertificates", "tlsinsecure",
        "tlsallowinvalidhostnames", "appname", "connecttimeoutms", "sockettimeoutms", "serverselectiontimeoutms",
        "maxpoolsize", "readpreference", "replicaset", "directconnection",
    ]

    /// Applies options in order. Keys PuggleDB acts on fill the components; the rest are kept,
    /// in order, as extra options ("Not supported").
    struct OptionInterpreter {
        private(set) var components: ConnectionStringComponents
        private var mechanismText: String?
        private var tlsKey: String?
        private var invalidCertificatesKey: String?
        private var invalidHostnamesKey: String?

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
            default:
                components.extraOptions.append(ConnectionOption(key: key, value: value))
            }
        }

        /// Settles what depends on more than one option: the mechanism needs the username and
        /// password, and a direct connection needs a single host.
        mutating func finish(username: String?) throws(ConnectionStringError) -> ConnectionStringComponents {
            components.auth.username = username ?? ""
            components.auth.mechanism = try Self.mechanism(mechanismText, username: username, hasPassword: components.password != nil)
            if components.directConnection == true {
                switch components.endpoint {
                case .srv: throw .directConnectionWithSRV
                case .hosts(let hosts): guard hosts.count == 1 else { throw .directConnectionWithMultipleHosts }
                }
            }
            return components
        }

        private static func mechanism(_ text: String?, username: String?, hasPassword: Bool) throws(ConnectionStringError) -> Authentication.Mechanism {
            guard let text else { return username == nil ? .none : .automatic }
            let mechanism: Authentication.Mechanism
            switch text.uppercased().replacingOccurrences(of: "_", with: "-") {
            case "SCRAM-SHA-1": mechanism = .scramSHA1
            case "SCRAM-SHA-256": mechanism = .scramSHA256
            case "MONGODB-X509": mechanism = .x509
            case "PLAIN": mechanism = .plain
            case "": throw .invalidOptionValue(key: "authMechanism", value: text, expected: "SCRAM-SHA-1, SCRAM-SHA-256, MONGODB-X509 or PLAIN")
            default: throw .unsupportedAuthMechanism(text)
            }
            if mechanism.requiresUsername, username == nil { throw .mechanismNeedsUsername(mechanism.rawValue) }
            if !mechanism.usesPassword, hasPassword { throw .mechanismTakesNoPassword(mechanism.rawValue) }
            return mechanism
        }

        private static func bool(_ key: String, _ value: String) throws(ConnectionStringError) -> Bool {
            switch value.lowercased() {
            case "true": return true
            case "false": return false
            default: throw .invalidOptionValue(key: key, value: value, expected: "true or false")
            }
        }

        private static func integer(_ key: String, _ value: String, minimum: Int, expected: String) throws(ConnectionStringError) -> Int {
            guard let number = Int(decimalDigits: value[...]), number >= minimum, number <= Int(Int32.max) else {
                throw .invalidOptionValue(key: key, value: value, expected: expected)
            }
            return number
        }
    }
}
