import Foundation

/// Writes a profile as the `key=value` connection string most tools read, with the usual spellings:
/// `Server=tcp:db.example.com,1433;Database=shop;User ID=report;Encrypt=Mandatory`.
enum SQLServerConnectionStringFormatter {
    static func format(_ profile: SQLServerProfile, password: String?) -> String {
        var settings: [(String, String)] = []
        settings.append(("Server", server(profile)))
        if !profile.database.isEmpty { settings.append(("Database", profile.database)) }
        switch profile.authentication {
        case .sqlLogin(let user):
            if !user.isEmpty { settings.append(("User ID", user)) }
        case .windows(let user, let domain):
            settings.append(("Integrated Security", "True"))
            // `DOMAIN\user` says NTLM by itself; without a domain, integrated security alone reads back as Kerberos, so
            // the scheme is written too.
            if domain.isEmpty { settings.append(("AuthenticationScheme", "NTLM")) }
            let account = domain.isEmpty ? user : domain + "\\" + user
            if !account.isEmpty { settings.append(("User ID", account)) }
        case .kerberos(let principal):
            settings.append(("Integrated Security", "True"))
            if let principal, !principal.isEmpty { settings.append(("User ID", principal)) }
        case .entraInteractive(let loginHint):
            settings.append(("Authentication", "ActiveDirectoryInteractive"))
            if let loginHint, !loginHint.isEmpty { settings.append(("User ID", loginHint)) }
        case .entraDeviceCode:
            settings.append(("Authentication", "ActiveDirectoryDeviceCodeFlow"))
        case .entraServicePrincipal(let clientID, let tenantID):
            settings.append(("Authentication", "ActiveDirectoryServicePrincipal"))
            if !clientID.isEmpty { settings.append(("User ID", clientID)) }
            if !tenantID.isEmpty { settings.append(("Tenant ID", tenantID)) }
        case .entraAccessToken:
            break
        }
        if let password, !password.isEmpty { settings.append(("Password", password)) }
        switch profile.encryption {
        case .strict: settings.append(("Encrypt", "Strict"))
        case .mandatory: settings.append(("Encrypt", "Mandatory"))
        case .optional: settings.append(("Encrypt", "Optional"))
        }
        if profile.trustServerCertificate, profile.encryption != .strict { settings.append(("TrustServerCertificate", "True")) }
        if let name = profile.hostNameInCertificate, !name.isEmpty { settings.append(("HostNameInCertificate", name)) }
        if !profile.applicationName.isEmpty, profile.applicationName != "PuggleDB" { settings.append(("Application Name", profile.applicationName)) }
        if profile.applicationIntent == .readOnly { settings.append(("ApplicationIntent", "ReadOnly")) }
        if profile.multiSubnetFailover { settings.append(("MultiSubnetFailover", "True")) }
        if let partner = profile.failoverPartner, !partner.isEmpty { settings.append(("Failover Partner", partner)) }
        if let seconds = profile.connectTimeoutSeconds { settings.append(("Connect Timeout", String(seconds))) }
        if let seconds = profile.commandTimeoutSeconds { settings.append(("Command Timeout", String(seconds))) }
        if let size = profile.packetSize { settings.append(("Packet Size", String(size))) }
        for key in profile.extraParameters.keys.sorted() {
            settings.append((key, profile.extraParameters[key] ?? ""))
        }
        return settings.map { "\($0.0)=\(quoted($0.1))" }.joined(separator: ";")
    }

    /// `tcp:host,port` when the port is known, `host\instance` for a named instance, else the host.
    private static func server(_ profile: SQLServerProfile) -> String {
        let host = profile.host
        if let port = profile.port { return "tcp:" + host + "," + String(port) }
        if let instance = profile.instanceName, !instance.isEmpty { return host + "\\" + instance }
        return host
    }

    /// A value as written in a connection string: as it is, or in double quotes (single quotes when it holds a double
    /// quote but no single one) when it holds a `;`, starts or ends with a space, or starts with a quote; the quote
    /// is doubled inside. Scalar by scalar, as it’s read back: a mark joined to a `;` doesn’t keep it from ending the value.
    static func quoted(_ value: String) -> String {
        let scalars = value.unicodeScalars
        let needsQuotes = scalars.contains(";") || scalars.first == " " || scalars.last == " " || scalars.first == "\"" || scalars.first == "'"
        guard needsQuotes else { return value }
        if scalars.contains("\"") && !scalars.contains("'") { return "'" + value + "'" }
        return "\"" + ScalarText.doubling("\"", in: value) + "\""
    }
}
