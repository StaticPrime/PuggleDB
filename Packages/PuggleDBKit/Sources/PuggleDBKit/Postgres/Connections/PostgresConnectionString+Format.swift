import Foundation

/// Writes a profile as a `postgresql://` URI: user (and the password only when one is given), hosts, database, then
/// the settings PuggleDB has fields for in a fixed order, then the connection string's other parameters by name.
/// Parsing the result gives back the same settings.
enum PGConnectionStringFormatter {
    static func format(_ profile: PostgresProfile, password: String?) -> String {
        var text = "postgresql://"
        if !profile.username.isEmpty || password != nil {
            text += PercentEncoding.encode(profile.username)
            if let password { text += ":" + PercentEncoding.encode(password) }
            text += "@"
        }
        text += profile.hosts.map { host in
            let name = host.host.contains(":") ? "[\(host.host)]" : PercentEncoding.encode(host.host)
            return host.port == PostgresHost.defaultPort ? name : name + ":\(host.port)"
        }.joined(separator: ",")
        if !profile.database.isEmpty {
            text += "/" + PercentEncoding.encode(profile.database)
        }
        let parameters = self.parameters(profile)
        if !parameters.isEmpty {
            text += "?" + parameters.map { key, value in
                PercentEncoding.encode(key) + "=" + PercentEncoding.encode(value, allowing: PercentEncoding.optionValueAllowed)
            }.joined(separator: "&")
        }
        return text
    }

    private static func parameters(_ profile: PostgresProfile) -> [(String, String)] {
        var parameters: [(String, String)] = []
        if profile.sslMode != .prefer { parameters.append(("sslmode", profile.sslMode.rawValue)) }
        if let name = profile.applicationName, !name.isEmpty { parameters.append(("application_name", name)) }
        if let seconds = profile.connectTimeoutSeconds { parameters.append(("connect_timeout", String(seconds))) }
        if profile.targetSession != .any { parameters.append(("target_session_attrs", profile.targetSession.rawValue)) }
        if let service = profile.kerberosServiceName, !service.isEmpty { parameters.append(("krbsrvname", service)) }
        let options = PGStartupOptions.startupValue(
            searchPath: profile.searchPath, statementTimeoutSeconds: profile.statementTimeoutSeconds,
            extra: profile.extraParameters["options"], readOnly: false
        )
        if !options.isEmpty { parameters.append(("options", options)) }
        for key in profile.extraParameters.keys.sorted() where key != "options" {
            parameters.append((key, profile.extraParameters[key] ?? ""))
        }
        return parameters
    }
}
