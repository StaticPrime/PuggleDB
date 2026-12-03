import Foundation

/// Reads SQL Server connection strings in each form they come in, into one list of settings by canonical keyword,
/// which then fills a profile:
///
/// - `key=value` settings, quoted with `"` or `'` (the quote doubled inside), where a later setting wins;
/// - the brace-quoted kind that names a `Driver=` (`PWD={p;w}`, `}}` for a brace inside), where the first setting wins;
/// - `jdbc:sqlserver://host\instance:port;property=value…`, with `{…}` quoting;
/// - `sqlserver://host:port;key=value…`, the same with a URL’s start;
/// - `sqlserver://user:password@host:port/instance?key=value…`, whose path is the instance;
/// - `mssql://user:password@host:port/[instance/]database?key=value…`, whose path ends with the database.
enum SQLServerConnectionStringParser {
    /// A setting as one of the forms wrote it.
    struct Setting: Equatable {
        /// The keyword as written ("User ID", "UID", "user").
        var keyword: String
        var value: String
    }

    static func parse(_ text: String) throws(ConnectionStringError) -> (profile: SQLServerProfile, password: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptySQLServer }
        let settings: [Setting]
        if let rest = trimmed.droppingPrefix(caseInsensitive: "jdbc:sqlserver://") {
            settings = try jdbcSettings(rest)
        } else if let rest = trimmed.droppingPrefix(caseInsensitive: "sqlserver://") {
            // `;` before any `/` or `?` means JDBC-style properties after the authority.
            let semicolon = rest.unicodeScalars.firstIndex(of: ";")
            let pathOrQuery = rest.unicodeScalars.firstIndex { $0 == "/" || $0 == "?" }
            if let semicolon, pathOrQuery.map({ semicolon < $0 }) ?? true {
                settings = try jdbcSettings(rest)
            } else {
                settings = try urlSettings(rest, pathIsDatabase: false)
            }
        } else if let rest = trimmed.droppingPrefix(caseInsensitive: "mssql://") {
            settings = try urlSettings(rest, pathIsDatabase: true)
        } else if ScalarText.contains("=", in: trimmed) {
            settings = isODBC(trimmed) ? try odbcSettings(trimmed) : try adoSettings(trimmed)
        } else {
            throw .notSQLServer
        }
        return try SQLServerSettingsInterpreter.profile(from: settings)
    }

    /// Whether `text` starts like one of the URL forms, or is `key=value` settings that name a server or a driver.
    static func looksLikeConnectionString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["jdbc:sqlserver://", "sqlserver://", "mssql://"].contains(where: { trimmed.droppingPrefix(caseInsensitive: $0) != nil }) { return true }
        guard ScalarText.contains("=", in: trimmed) else { return false }
        let settings = (isODBC(trimmed) ? try? odbcSettings(trimmed) : try? adoSettings(trimmed)) ?? []
        return settings.contains { setting in
            let canonical = SQLServerSettingsInterpreter.canonical(setting.keyword)
            return canonical == "server" || canonical == "driver"
        }
    }

    /// ODBC strings name a driver or DSN, or brace their values.
    private static func isODBC(_ text: String) -> Bool {
        let lowered = text.lowercased().utf8
        return lowered.starts(with: "driver=".utf8) || lowered.contains(";driver=".utf8) || lowered.starts(with: "dsn=".utf8)
            || lowered.contains(";dsn=".utf8) || lowered.contains("={".utf8)
    }

    // MARK: key=value

    /// `key=value;…` with `"` or `'` quoting, the quote doubled inside; spaces around keys and unquoted values don’t
    /// count.
    static func adoSettings(_ text: String) throws(ConnectionStringError) -> [Setting] {
        var settings: [Setting] = []
        var rest = text.unicodeScalars[...]
        while !rest.isEmpty {
            rest = rest.drop { $0 == ";" || $0.properties.isWhitespace }
            guard !rest.isEmpty else { break }
            guard let equals = rest.firstIndex(of: "=") else {
                if String(rest).trimmingCharacters(in: .whitespaces).isEmpty { break }
                throw .incompleteOption(String(rest.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces))
            }
            let keyword = String(rest[..<equals]).trimmingCharacters(in: .whitespaces)
            rest = rest[rest.index(after: equals)...].drop { $0 == " " || $0 == "\t" }
            var value = ""
            if let quote = rest.first, quote == "\"" || quote == "'" {
                var index = rest.index(after: rest.startIndex)
                var closed = false
                while index < rest.endIndex {
                    let scalar = rest[index]
                    if scalar == quote {
                        let next = rest.index(after: index)
                        if next < rest.endIndex, rest[next] == quote {
                            value.unicodeScalars.append(quote)
                            index = rest.index(after: next)
                            continue
                        }
                        closed = true
                        rest = rest[next...]
                        break
                    }
                    value.unicodeScalars.append(scalar)
                    index = rest.index(after: index)
                }
                guard closed else { throw .unterminatedSQLServerQuote(keyword) }
                rest = rest.drop { $0 == " " || $0 == "\t" }
                guard rest.isEmpty || rest.first == ";" else { throw .unterminatedSQLServerQuote(keyword) }
            } else {
                let end = rest.firstIndex(of: ";") ?? rest.endIndex
                value = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
                rest = rest[end...]
            }
            guard !keyword.isEmpty else { continue }
            settings.append(Setting(keyword: keyword, value: value))
        }
        return settings
    }

    // MARK: Braces

    /// ODBC’s `key=value;…` with `{…}` quoting (`}}` for a brace inside). The first setting of a keyword wins, so later
    /// ones are dropped here.
    static func odbcSettings(_ text: String) throws(ConnectionStringError) -> [Setting] {
        var settings: [Setting] = []
        var seen: Set<String> = []
        for setting in try bracedSettings(text.unicodeScalars[...]) {
            let canonical = SQLServerSettingsInterpreter.canonical(setting.keyword)
            guard !seen.contains(canonical) else { continue }
            seen.insert(canonical)
            settings.append(setting)
        }
        return settings
    }

    /// `key=value` pairs separated by `;`, values in `{…}` taken whole.
    private static func bracedSettings(_ text: Substring.UnicodeScalarView) throws(ConnectionStringError) -> [Setting] {
        var settings: [Setting] = []
        var rest = text
        while !rest.isEmpty {
            rest = rest.drop { $0 == ";" || $0.properties.isWhitespace }
            guard !rest.isEmpty else { break }
            guard let equals = rest.firstIndex(of: "=") else {
                throw .incompleteOption(String(rest.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces))
            }
            let keyword = String(rest[..<equals]).trimmingCharacters(in: .whitespaces)
            rest = rest[rest.index(after: equals)...].drop { $0 == " " || $0 == "\t" }
            var value = ""
            if rest.first == "{" {
                var index = rest.index(after: rest.startIndex)
                var closed = false
                while index < rest.endIndex {
                    let scalar = rest[index]
                    if scalar == "}" {
                        let next = rest.index(after: index)
                        if next < rest.endIndex, rest[next] == "}" {
                            value.unicodeScalars.append("}")
                            index = rest.index(after: next)
                            continue
                        }
                        closed = true
                        rest = rest[next...]
                        break
                    }
                    value.unicodeScalars.append(scalar)
                    index = rest.index(after: index)
                }
                guard closed else { throw .unterminatedSQLServerQuote(keyword) }
                rest = rest.drop { $0 == " " || $0 == "\t" }
            } else {
                let end = rest.firstIndex(of: ";") ?? rest.endIndex
                value = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
                rest = rest[end...]
            }
            if !keyword.isEmpty { settings.append(Setting(keyword: keyword, value: value)) }
        }
        return settings
    }

    // MARK: JDBC

    /// `host[\instance][:port][;property=value…]`: the server part, then braced properties where a later one wins.
    private static func jdbcSettings(_ text: Substring) throws(ConnectionStringError) -> [Setting] {
        let rest = text.unicodeScalars
        let end = rest.firstIndex(of: ";") ?? rest.endIndex
        let server = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
        var settings: [Setting] = []
        if !server.isEmpty {
            var host = server.unicodeScalars[...]
            var port: Substring.UnicodeScalarView?
            // A port after the last colon, unless the colon belongs to an IPv6 address in brackets.
            if let colon = host.lastIndex(of: ":"), !host[colon...].contains("]"), host.filter({ $0 == ":" }).count == 1 || host.first == "[" {
                port = host[host.index(after: colon)...]
                host = host[..<colon]
            }
            if host.first == "[", host.last == "]" { host = host.dropFirst().dropLast() }
            if let backslash = host.firstIndex(of: "\\") {
                settings.append(Setting(keyword: "instanceName", value: String(host[host.index(after: backslash)...])))
                host = host[..<backslash]
            }
            settings.append(Setting(keyword: "serverName", value: String(host)))
            if let port { settings.append(Setting(keyword: "portNumber", value: String(port))) }
        }
        if end < rest.endIndex {
            settings += try bracedSettings(rest[rest.index(after: end)...])
        }
        return settings
    }

    // MARK: URLs

    /// `[user[:password]@]host[:port][/path][?query]`, percent-decoded. The path is the instance (`sqlserver://`), or
    /// `[instance/]database` (`mssql://`).
    private static func urlSettings(_ text: Substring, pathIsDatabase: Bool) throws(ConnectionStringError) -> [Setting] {
        let rest = text.unicodeScalars
        let authorityEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        var tail = rest[authorityEnd...]
        guard !tail.contains("@") else { throw .unescapedUserInfo }
        var settings: [Setting] = []
        var hostPart = authority
        if let at = authority.lastIndex(of: "@") {
            let userInfo = authority[..<at]
            hostPart = authority[authority.index(after: at)...]
            let colon = userInfo.firstIndex(of: ":")
            let user = try decoded(userInfo[..<(colon ?? userInfo.endIndex)], part: "user name")
            if !user.isEmpty { settings.append(Setting(keyword: "user", value: user)) }
            if let colon {
                settings.append(Setting(keyword: "password", value: try decoded(userInfo[userInfo.index(after: colon)...], part: "password")))
            }
        }
        var host = hostPart
        var port: Substring.UnicodeScalarView?
        if host.first == "[", let close = host.firstIndex(of: "]") {
            let after = host[host.index(after: close)...]
            if after.first == ":" { port = after.dropFirst() }
            host = host[host.index(after: host.startIndex)..<close]
        } else if let colon = host.lastIndex(of: ":") {
            port = host[host.index(after: colon)...]
            host = host[..<colon]
        }
        if !host.isEmpty { settings.append(Setting(keyword: "serverName", value: try decoded(host, part: "host"))) }
        if let port { settings.append(Setting(keyword: "portNumber", value: String(port))) }
        var query = "".unicodeScalars[...]
        if let question = tail.firstIndex(of: "?") {
            query = tail[tail.index(after: question)...]
            tail = tail[..<question]
        }
        let segments = tail.split(separator: "/").map { $0 }
        if pathIsDatabase {
            if segments.count >= 2 {
                settings.append(Setting(keyword: "instanceName", value: try decoded(segments[0], part: "instance")))
                settings.append(Setting(keyword: "database", value: try decoded(segments[1], part: "database")))
            } else if let database = segments.first {
                settings.append(Setting(keyword: "database", value: try decoded(database, part: "database")))
            }
        } else if let instance = segments.first {
            settings.append(Setting(keyword: "instanceName", value: try decoded(instance, part: "instance")))
        }
        for pair in query.split(separator: "&") where !pair.isEmpty {
            guard let equals = pair.firstIndex(of: "=") else { throw .incompleteOption(String(pair)) }
            let keyword = try decoded(pair[..<equals], part: "option", formEncoded: true)
            let value = try decoded(pair[pair.index(after: equals)...], part: keyword, formEncoded: true)
            settings.append(Setting(keyword: keyword, value: value))
        }
        return settings
    }

    /// A URL part percent-decoded (with `+` as a space in a query, as form encoding writes it).
    private static func decoded(_ text: Substring.UnicodeScalarView, part: String, formEncoded: Bool = false) throws(ConnectionStringError) -> String {
        let text = formEncoded ? ScalarText.replacing("+", with: " ", in: String(text)) : String(text)
        guard let value = PercentEncoding.decode(Substring(text)) else { throw .invalidPercentEncoding(part: part) }
        return value
    }
}

/// Turns the settings of any form into a profile and its password.
enum SQLServerSettingsInterpreter {
    /// Each keyword and synonym (lower case, single spaces), by the canonical name the interpreter reads.
    static let keywords: [String: String] = [
        "data source": "server", "server": "server", "address": "server", "addr": "server", "network address": "server", "servername": "server",
        "initial catalog": "database", "database": "database", "databasename": "database",
        "user id": "user", "uid": "user", "user": "user", "username": "user", "userid": "user",
        "password": "password", "pwd": "password",
        "encrypt": "encrypt",
        "trust server certificate": "trust", "trustservercertificate": "trust",
        "host name in certificate": "hostnameincertificate", "hostnameincertificate": "hostnameincertificate",
        "server certificate": "servercertificate", "servercertificate": "servercertificate",
        "application name": "application", "app": "application", "applicationname": "application", "app name": "application",
        "application intent": "intent", "applicationintent": "intent",
        "multi subnet failover": "multisubnet", "multisubnetfailover": "multisubnet",
        "failover partner": "partner", "failoverpartner": "partner", "failover_partner": "partner",
        "connect timeout": "connecttimeout", "connection timeout": "connecttimeout", "connecttimeout": "connecttimeout", "timeout": "connecttimeout",
        "logintimeout": "connecttimeout", "dial timeout": "connecttimeout",
        "command timeout": "commandtimeout", "commandtimeout": "commandtimeout",
        "packet size": "packetsize", "packetsize": "packetsize",
        "authentication": "authentication",
        "integrated security": "integrated", "trusted_connection": "integrated", "integratedsecurity": "integrated",
        "authenticationscheme": "scheme", "domain": "domain", "domainname": "domain",
        "port": "port", "portnumber": "port",
        "instancename": "instance", "instance": "instance",
        "tenant id": "tenant", "tenantid": "tenant",
        "driver": "driver", "dsn": "driver", "filedsn": "driver", "provider": "driver",
        "attachdbfilename": "attach", "extended properties": "attach", "initial file name": "attach",
        "user instance": "userinstance",
    ]

    /// Client-library settings that mean nothing to PuggleDB: pooling, retries, MARS and the like.
    static let ignored: Set<String> = [
        "persist security info", "persistsecurityinfo", "pooling", "min pool size", "max pool size", "connection lifetime", "load balance timeout",
        "connection idle timeout", "enlist", "connection reset", "transaction binding", "type system version", "connect retry count",
        "connectretrycount", "connect retry interval", "connectretryinterval", "multiple active result sets", "multipleactiveresultsets",
        "mars_connection", "pool blocking period", "poolblockingperiod", "context connection", "asynchronous processing",
        "transparent network ip resolution", "transparentnetworkipresolution", "network library", "net", "network", "ip address preference",
        "ipaddresspreference", "keepalive", "keepaliveinterval", "autotranslate", "regional", "quotedid", "ansinpw", "usefmtonly",
    ]

    /// The canonical name of `keyword` (any case and spacing); the keyword itself, lower-cased, when it isn’t one
    /// PuggleDB reads.
    static func canonical(_ keyword: String) -> String {
        let normalized = keyword.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        return keywords[normalized] ?? normalized
    }

    static func profile(from settings: [SQLServerConnectionStringParser.Setting]) throws(ConnectionStringError) -> (profile: SQLServerProfile, password: String?) {
        // Later settings win; ODBC's first-wins was applied while reading.
        var values: [String: (keyword: String, value: String)] = [:]
        var extras: [String: String] = [:]
        for setting in settings {
            let canonical = canonical(setting.keyword)
            if keywords.values.contains(canonical) {
                values[canonical] = (setting.keyword, setting.value)
            } else if !ignored.contains(canonical) {
                extras[setting.keyword.trimmingCharacters(in: .whitespaces)] = setting.value
            }
        }
        func value(_ name: String) -> String? { values[name]?.value }
        func keyword(_ name: String) -> String { values[name]?.keyword ?? name }

        if let attach = values["attach"] {
            throw .unsupportedSQLServerSetting(keyword: attach.keyword, reason: "attaching a database file needs SQL Server Express on the same computer.")
        }
        if let userInstance = value("userinstance"), try bool(userInstance, keyword: keyword("userinstance")) {
            throw .unsupportedSQLServerSetting(keyword: keyword("userinstance"), reason: "user instances run only on Windows.")
        }
        var profile = SQLServerProfile()
        if let server = value("server") {
            let parsed = try serverValue(server, keyword: keyword("server"))
            profile.host = parsed.host
            profile.port = parsed.port
            profile.instanceName = parsed.instance
        }
        if let instance = value("instance"), !instance.isEmpty { profile.instanceName = instance }
        if let port = value("port"), !port.isEmpty {
            guard let number = Int(port), (1...65_535).contains(number) else { throw .invalidPort(profile.host) }
            profile.port = number
        }
        profile.database = value("database") ?? ""
        let user = value("user") ?? ""
        let password = value("password")
        if let encrypt = value("encrypt") {
            switch encrypt.lowercased() {
            case "strict": profile.encryption = .strict
            case "mandatory", "true", "yes": profile.encryption = .mandatory
            case "optional", "false", "no", "disable": profile.encryption = .optional
            default: throw .invalidSQLServerValue(keyword: keyword("encrypt"), value: encrypt, expected: "Strict, Mandatory or Optional")
            }
        }
        if let trust = value("trust") { profile.trustServerCertificate = try bool(trust, keyword: keyword("trust")) }
        if let name = value("hostnameincertificate"), !name.isEmpty { profile.hostNameInCertificate = name }
        if let certificate = value("servercertificate"), !certificate.isEmpty {
            // A file path the app can't open by itself: kept for the editor to ask for the file.
            extras[keyword("servercertificate")] = certificate
        }
        if let application = value("application"), !application.isEmpty { profile.applicationName = application }
        if let intent = value("intent") {
            switch intent.lowercased() {
            case "readonly": profile.applicationIntent = .readOnly
            case "readwrite": profile.applicationIntent = .readWrite
            default: throw .invalidSQLServerValue(keyword: keyword("intent"), value: intent, expected: "ReadOnly or ReadWrite")
            }
        }
        if let multiSubnet = value("multisubnet") { profile.multiSubnetFailover = try bool(multiSubnet, keyword: keyword("multisubnet")) }
        if let partner = value("partner"), !partner.isEmpty { profile.failoverPartner = partner }
        if let timeout = value("connecttimeout") { profile.connectTimeoutSeconds = try number(timeout, keyword: keyword("connecttimeout"), in: 0...65_535) }
        if let timeout = value("commandtimeout") { profile.commandTimeoutSeconds = try number(timeout, keyword: keyword("commandtimeout"), in: 0...2_147_483) }
        if let size = value("packetsize") { profile.packetSize = try number(size, keyword: keyword("packetsize"), in: 512...32_768).map { min($0, 32_767) } }
        profile.authentication = try authentication(values: values, user: user, extras: &extras)
        if case .entraServicePrincipal = profile.authentication {
            extras = extras.filter { canonical($0.key) != "tenant" }
        }
        profile.extraParameters = extras
        profile.kind = isAzureHost(profile.host) ? .azureSQL : .sqlServer
        return (profile, password.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// `Authentication=`, integrated security and JDBC’s scheme, as one of PuggleDB’s sign-ins.
    private static func authentication(values: [String: (keyword: String, value: String)], user: String,
                                       extras: inout [String: String]) throws(ConnectionStringError) -> SQLServerAuthentication {
        let authKeyword = values["authentication"]?.keyword ?? "Authentication"
        if let method = values["authentication"]?.value {
            let normalized = method.lowercased().replacingOccurrences(of: " ", with: "")
            switch normalized {
            case "", "notspecified", "sqlpassword": break
            case "activedirectoryinteractive": return .entraInteractive(loginHint: user.isEmpty ? nil : user)
            case "activedirectorydevicecodeflow": return .entraDeviceCode
            case "activedirectoryserviceprincipal":
                return .entraServicePrincipal(clientID: user, tenantID: values["tenant"]?.value ?? "")
            case "activedirectoryaccesstoken": return .entraAccessToken
            case "activedirectorypassword":
                throw .unsupportedSQLServerSetting(keyword: authKeyword, reason: "PuggleDB doesn’t sign in with a Microsoft Entra ID password, which multifactor authentication refuses. Use Active Directory Interactive or Device Code Flow.")
            case "activedirectoryintegrated":
                throw .unsupportedSQLServerSetting(keyword: authKeyword, reason: "Microsoft Entra ID’s integrated sign-in works only on Windows. Use Active Directory Interactive or Device Code Flow.")
            case "activedirectorymsi", "activedirectorymanagedidentity", "activedirectorydefault", "activedirectoryworkloadidentity", "activedirectoryazcli":
                throw .unsupportedSQLServerSetting(keyword: authKeyword, reason: "that sign-in needs an Azure host’s identity, which a Mac doesn’t have. Use Active Directory Interactive, Device Code Flow or a service principal.")
            default:
                throw .invalidSQLServerValue(
                    keyword: authKeyword, value: method,
                    expected: "SqlPassword, ActiveDirectoryInteractive, ActiveDirectoryDeviceCodeFlow or ActiveDirectoryServicePrincipal"
                )
            }
        }
        if let integrated = values["integrated"]?.value {
            let keyword = values["integrated"]?.keyword ?? "Integrated Security"
            let isOn = integrated.lowercased() == "sspi" ? true : try bool(integrated, keyword: keyword)
            if isOn {
                let scheme = values["scheme"]?.value.lowercased() ?? ""
                let account = user.unicodeScalars
                if let backslash = account.firstIndex(of: "\\") {
                    return .windows(user: String(account[account.index(after: backslash)...]), domain: String(account[..<backslash]))
                }
                if scheme == "ntlm" {
                    return .windows(user: user, domain: values["domain"]?.value ?? "")
                }
                return .kerberos(principal: ScalarText.contains("@", in: user) ? user : nil)
            }
        }
        if let domain = values["domain"]?.value, !domain.isEmpty {
            extras[values["domain"]?.keyword ?? "domain"] = domain
        }
        return .sqlLogin(user: user)
    }

    /// `host`, `host,port`, `host\instance`, `tcp:host,port`, `(local)`; a port wins over an instance when connecting,
    /// but both are kept.
    static func serverValue(_ text: String, keyword: String) throws(ConnectionStringError) -> (host: String, port: Int?, instance: String?) {
        var server = text.trimmingCharacters(in: .whitespaces)
        let lowered = server.lowercased()
        if lowered.hasPrefix("tcp:") {
            server = String(server.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        } else if lowered.hasPrefix("np:") || lowered.hasPrefix("lpc:") {
            throw .unsupportedSQLServerSetting(keyword: keyword, reason: "named pipes and shared memory work only on Windows. Connect with TCP: the host and port.")
        } else if lowered.hasPrefix("admin:") {
            throw .unsupportedSQLServerSetting(keyword: keyword, reason: "PuggleDB doesn’t open the dedicated administrator connection.")
        }
        if server.lowercased().hasPrefix("(localdb)") {
            throw .unsupportedSQLServerSetting(keyword: keyword, reason: "LocalDB runs only on Windows.")
        }
        var port: Int?
        var scalars = server.unicodeScalars
        if let comma = scalars.lastIndex(of: ",") {
            let portText = String(scalars[scalars.index(after: comma)...]).trimmingCharacters(in: .whitespaces)
            server = String(scalars[..<comma]).trimmingCharacters(in: .whitespaces)
            guard let number = Int(portText), (1...65_535).contains(number) else { throw .invalidPort(server) }
            port = number
        }
        var instance: String?
        scalars = server.unicodeScalars
        if let backslash = scalars.firstIndex(of: "\\") {
            let name = String(scalars[scalars.index(after: backslash)...]).trimmingCharacters(in: .whitespaces)
            instance = name.isEmpty ? nil : name
            server = String(scalars[..<backslash]).trimmingCharacters(in: .whitespaces)
        }
        if server.hasPrefix("["), server.hasSuffix("]") { server = String(server.dropFirst().dropLast()) }
        if server == "." || server.lowercased() == "(local)" || server.lowercased() == "(local)." { server = "localhost" }
        guard !server.isEmpty else { throw .emptyHost }
        return (server, port, instance)
    }

    /// Whether `host` is one of Azure SQL Database’s logical servers.
    static func isAzureHost(_ host: String) -> Bool {
        let lowered = host.lowercased()
        return [".database.windows.net", ".database.usgovcloudapi.net", ".database.chinacloudapi.cn", ".sql.azuresynapse.net"].contains { lowered.hasSuffix($0) }
    }

    private static func bool(_ text: String, keyword: String) throws(ConnectionStringError) -> Bool {
        switch text.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "yes": return true
        case "false", "no": return false
        default: throw .invalidSQLServerValue(keyword: keyword, value: text, expected: "True or False")
        }
    }

    private static func number(_ text: String, keyword: String, in range: ClosedRange<Int>) throws(ConnectionStringError) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespaces)), range.contains(value) else {
            throw .invalidSQLServerValue(keyword: keyword, value: text, expected: "a whole number from \(range.lowerBound) to \(range.upperBound)")
        }
        return value
    }
}
