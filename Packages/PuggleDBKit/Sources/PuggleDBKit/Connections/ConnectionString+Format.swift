extension ConnectionString {
    /// Writes the string the editor shows. It never contains the password, not even masked.
    /// Options PuggleDB acts on come first in a fixed order, then the extra options in their
    /// original order. Parsing the result gives back the same components.
    public static func format(_ components: ConnectionStringComponents) -> String {
        var text = components.endpoint.isSRV ? srvScheme : scheme
        if components.auth.requiresCredentials, !components.auth.username.isEmpty {
            text += PercentEncoding.encode(components.auth.username) + "@"
        }
        switch components.endpoint {
        case .hosts(let hosts):
            text += hosts.map(hostText).joined(separator: ",")
        case .srv(let hostname):
            text += encodedHost(hostname)
        }
        text += "/"
        if let database = components.defaultDatabase {
            text += PercentEncoding.encode(database)
        }
        let options = optionPairs(components)
        if !options.isEmpty {
            text += "?" + options.map { key, value in
                PercentEncoding.encode(key) + "=" + PercentEncoding.encode(value, allowing: PercentEncoding.optionValueAllowed)
            }.joined(separator: "&")
        }
        return text
    }

    /// The profile's string, as the connection-string field shows it.
    public static func format(_ profile: ConnectionProfile) -> String {
        format(profile.connectionStringComponents)
    }

    private static func optionPairs(_ components: ConnectionStringComponents) -> [(String, String)] {
        var pairs: [(String, String)] = []
        if let source = components.auth.source, !source.isEmpty {
            pairs.append(("authSource", source))
        }
        if components.auth.requiresCredentials, let mechanism = components.auth.mechanism.connectionStringValue {
            pairs.append(("authMechanism", mechanism))
            let properties = components.auth.connectionStringProperties
            if !properties.isEmpty {
                pairs.append(("authMechanismProperties", properties.map { "\($0.name):\($0.value)" }.joined(separator: ",")))
            }
        }
        if let enabled = components.isTLSEnabled {
            pairs.append(("tls", enabled ? "true" : "false"))
        }
        if components.allowsInvalidCertificates {
            pairs.append(("tlsAllowInvalidCertificates", "true"))
        }
        if components.allowsInvalidHostnames {
            pairs.append(("tlsAllowInvalidHostnames", "true"))
        }
        if let appName = components.appName, !appName.isEmpty {
            pairs.append(("appName", appName))
        }
        if let timeout = components.connectTimeoutMS {
            pairs.append(("connectTimeoutMS", String(timeout)))
        }
        if let timeout = components.socketTimeoutMS {
            pairs.append(("socketTimeoutMS", String(timeout)))
        }
        if let timeout = components.serverSelectionTimeoutMS {
            pairs.append(("serverSelectionTimeoutMS", String(timeout)))
        }
        if let maxConnections = components.maxConnections {
            pairs.append(("maxPoolSize", String(maxConnections)))
        }
        if components.readPreference != .primary {
            pairs.append(("readPreference", components.readPreference.connectionStringValue))
        }
        if let replicaSetName = components.replicaSetName, !replicaSetName.isEmpty {
            pairs.append(("replicaSet", replicaSetName))
        }
        if let directConnection = components.directConnection {
            pairs.append(("directConnection", directConnection ? "true" : "false"))
        }
        if let proxy = components.proxy, proxy.kind == .socks5, !proxy.host.isEmpty {
            pairs.append(("proxyHost", proxy.host))
            if proxy.port != 1080 { pairs.append(("proxyPort", String(proxy.port))) }
            if !proxy.username.isEmpty { pairs.append(("proxyUsername", proxy.username)) }
        }
        // An option with a setting of its own is written from the setting, never twice.
        for option in components.extraOptions where !ownedOptionKeys.contains(option.normalizedKey) {
            pairs.append((option.key, option.value))
        }
        return pairs
    }

    private static func hostText(_ address: HostAddress) -> String {
        let host = address.host.contains(":") ? "[\(address.host)]" : encodedHost(address.host)
        return address.port.map { "\(host):\($0)" } ?? host
    }

    /// Hosts stay readable (`bücher.example.com`); only characters that would change how the
    /// string splits are escaped.
    private static func encodedHost(_ host: String) -> String {
        var output = ""
        for scalar in host.unicodeScalars {
            if scalar.isASCII, "%/?#@,[]:\\ ".unicodeScalars.contains(scalar) || scalar.value < 0x20 || scalar.value == 0x7F {
                output += PercentEncoding.encode(String(scalar))
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }
}
