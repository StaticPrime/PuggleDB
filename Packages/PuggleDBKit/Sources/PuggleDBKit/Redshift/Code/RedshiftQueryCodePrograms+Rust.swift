import Foundation

/// Rust: tokio-postgres, with the AWS SDK for Rust for IAM's temporary credentials and AWS Secrets Manager. The program
/// runs the statement with the simple query protocol, whose values all come back as text, so its parameters are
/// written into the statement as literals.
extension RedshiftQueryCodePrograms {
    static func rust(_ input: Input, notes: inout QueryCodeNotes) -> [String] {
        let library = Language.rust.libraryName
        func string(_ text: String) -> String { PGQueryCodePrograms.rustString(text) }
        let credentials = credentials(input, language: .rust, notes: &notes)
        let (pieces, slots) = RedshiftQueryCodeSQL.split(input.sql)
        var awsCrates: [String] = []
        var uses: Set<String> = ["std::error::Error", "tokio_postgres::config::SslMode", "tokio_postgres::SimpleQueryMessage", "tokio_postgres::Config"]
        var setup: [String] = []
        var user: String?
        var password: String

        if let call = awsCall(input, credentials) {
            let crate = switch call.service {
            case .redshift: "aws-sdk-redshift"
            case .redshiftServerless: "aws-sdk-redshiftserverless"
            case .secretsManager: "aws-sdk-secretsmanager"
            }
            awsCrates += ["aws-config", crate]
            uses.insert("aws_config::BehaviorVersion")
            if !call.region.isEmpty { uses.insert("aws_config::Region") }
            if case .oidc = input.signIn {
                // The AWS SDK looks in your AWS files before it reads an ID token, so the program asks for the token's keys.
                uses.insert("aws_config::provider_config::ProviderConfig")
                uses.insert("aws_config::web_identity_token::WebIdentityTokenCredentialsProvider")
                let providerConfig = call.region.isEmpty ? "ProviderConfig::with_default_region().await"
                    : "ProviderConfig::without_region().with_region(Some(Region::new(" + string(call.region) + ")))"
                setup += [
                    "    let web_identity = WebIdentityTokenCredentialsProvider::builder()",
                    "        .configure(&" + providerConfig + ")",
                    "        .build();",
                ]
            }
            var configCalls: [String] = []
            if !call.region.isEmpty { configCalls.append(".region(Region::new(" + string(call.region) + "))") }
            if case .oidc = input.signIn { configCalls.append(".credentials_provider(web_identity)") }
            if let profile = input.awsProfile { configCalls.append(".profile_name(" + string(profile) + ")") }
            setup += rustChain("let aws_config = ", root: "aws_config::defaults(BehaviorVersion::latest())", calls: configCalls + [".load()", ".await"])
            let reply = call.reply == nil ? "reply" : "credentials"
            setup.append("    let \(reply) = " + crate.replacingOccurrences(of: "-", with: "_") + "::Client::new(&aws_config)")
            setup.append("        .\(snakeCase(call.operation))()")
            for argument in call.arguments {
                switch argument.value {
                case .string(let text): setup.append("        .\(snakeCase(argument.name))(" + string(text) + ")")
                case .bool(let flag): setup.append("        .\(snakeCase(argument.name))(\(flag))")
                // The builder adds one group at a time.
                case .strings(let texts): setup += texts.map { "        .\(snakeCase(argument.name))(" + string($0) + ")" }
                }
            }
            setup += ["        .send()", "        .await?;"]
            if let names = call.reply {
                user = "credentials.\(snakeCase(names.user))().unwrap_or_default()"
                password = "credentials.\(snakeCase(names.password))().unwrap_or_default()"
            } else {
                awsCrates.append("serde_json")
                setup += ["    let secret: serde_json::Value =", "        serde_json::from_str(reply.secret_string().unwrap_or_default())?;"]
                user = "secret[\"username\"].as_str().unwrap_or_default()"
                password = "secret[\"password\"].as_str().unwrap_or_default()"
            }
        } else {
            if input.user.isEmpty {
                setup.append("    let user = std::env::var(" + string(Variable.user) + ").unwrap_or_default();")
                user = "&user"
            } else {
                user = string(input.user)
            }
            password = "std::env::var(" + string(Variable.password) + ").unwrap_or_default()"
        }

        // How the connector checks the server, by TLS mode: nil connects without TLS.
        let sslMode: String
        var connector: [String]?
        switch input.sslMode {
        case .disable, .allow:
            if input.sslMode == .allow {
                notes.add("\(library) has no allow mode, so this program connects without TLS, as allow does when the server takes that.")
            }
            sslMode = "Disable"
            connector = nil
        case .prefer, .require:
            sslMode = input.sslMode == .prefer ? "Prefer" : "Require"
            connector = [".danger_accept_invalid_certs(true)"]
        case .verifyCA:
            sslMode = "Require"
            connector = [".danger_accept_invalid_hostnames(true)"]
        case .verifyFull:
            sslMode = "Require"
            connector = []
        }
        caFileNote(input, usesBundle: false, notes: &notes)
        let certificate = connector != nil && input.sslMode != .prefer && input.sslMode != .require ? input.caFile : nil
        let tlsCrates = connector == nil ? [] : ["native-tls", "postgres-native-tls"]
        if connector != nil {
            uses.insert("native_tls::TlsConnector")
            uses.insert("postgres_native_tls::MakeTlsConnector")
            if certificate != nil { uses.insert("native_tls::Certificate") }
        } else {
            uses.insert("tokio_postgres::NoTls")
        }

        let crates = ["tokio (with the \"macros\" and \"rt-multi-thread\" features)", "tokio-postgres"] + tlsCrates + awsCrates
        var lines = ["// Cargo.toml: " + crates.joined(separator: ", ") + "."]
        lines += rustUses(uses)
        lines.append("")
        if slots.isEmpty {
            lines.append("const QUERY: &str = " + rustRaw(input.sql) + ";")
        } else {
            lines.append("// The statement in pieces, with a parameter between each two: the simple query protocol, which returns every")
            lines.append("// value as text, takes no parameters, so they're written into the statement as literals.")
            lines += rustArray("const QUERY: [&str; \(pieces.count)] = ", pieces.map(rustRaw))
            lines.append("/// The parameter, by number, that goes between each two pieces.")
            lines += rustArray("const SLOTS: [usize; \(slots.count)] = ", slots.map(String.init))
            lines += rustArray("const PARAMETERS: [Option<&str>; \(input.values.count)] = ",
                               input.values.map { $0.map { "Some(" + string($0) + ")" } ?? "None" })
            lines += [
                "",
                "/// A value as a Redshift string literal, its quotes and backslashes doubled; NULL for none.",
                "fn literal(value: Option<&str>) -> String {",
                "    match value {",
                "        Some(text) => format!(\"'{}'\", text.replace('\\\\', \"\\\\\\\\\").replace('\\'', \"''\")),",
                "        None => String::from(\"NULL\"),",
                "    }",
                "}",
            ]
        }
        lines += ["", "#[tokio::main]", "async fn main() -> Result<(), Box<dyn Error>> {"]
        lines += setup
        lines += [
            "    let mut config = Config::new();",
            "    config",
            "        .host(" + string(input.host) + ")",
            "        .port(\(input.port))",
            "        .dbname(" + string(input.database) + ")",
        ]
        if let user { lines.append("        .user(" + user + ")") }
        lines.append("        .password(" + password + ")")
        if let name = input.applicationName { lines.append("        .application_name(" + string(name) + ")") }
        lines.append("        .ssl_mode(SslMode::\(sslMode));")
        if let connector {
            if let certificate { lines.append("    let certificate = Certificate::from_pem(&std::fs::read(" + string(certificate) + ")?)?;") }
            lines += rustChain("let connector = ", root: "TlsConnector::builder()",
                               calls: (certificate == nil ? [] : [".add_root_certificate(certificate)"]) + connector + [".build()?"])
            lines.append("    let (client, connection) = config.connect(MakeTlsConnector::new(connector)).await?;")
        } else {
            lines.append("    let (client, connection) = config.connect(NoTls).await?;")
        }
        lines += [
            "    tokio::spawn(async move {",
            "        if let Err(error) = connection.await {",
            "            eprintln!(\"connection error: {error}\");",
            "        }",
            "    });",
            "",
        ]
        if !input.sessionStatements.isEmpty {
            lines += rustChain("", root: "client", calls: [".batch_execute(" + string(input.sessionStatements.joined(separator: "; ")) + ")", ".await?"])
        }
        if slots.isEmpty {
            lines.append("    for message in client.simple_query(QUERY).await? {")
        } else {
            lines += [
                "    let mut query = String::from(QUERY[0]);",
                "    for (index, number) in SLOTS.iter().enumerate() {",
                "        query += &literal(PARAMETERS[number - 1]);",
                "        query += QUERY[index + 1];",
                "    }",
                "    for message in client.simple_query(&query).await? {",
            ]
        }
        lines += [
            "        match message {",
            "            SimpleQueryMessage::Row(row) => {",
            "                let fields: Vec<String> = row",
            "                    .columns()",
            "                    .iter()",
            "                    .enumerate()",
            "                    .map(|(i, column)| {",
            "                        format!(\"{}: {}\", column.name(), row.get(i).unwrap_or(\"NULL\"))",
            "                    })",
            "                    .collect();",
            "                println!(\"{}\", fields.join(\", \"));",
            "            }",
            "            SimpleQueryMessage::CommandComplete(count) => println!(\"{count} rows\"),",
            "            _ => {}",
            "        }",
            "    }",
            "    Ok(())",
            "}",
        ]
        return lines
    }

    /// A statement in `main` that ends in a chain of calls, laid out as rustfmt lays it out: on one line when the chain
    /// takes at most 60 characters and the line at most 100, else each call on a line of its own.
    private static func rustChain(_ prefix: String, root: String, calls: [String]) -> [String] {
        let chain = root + calls.joined()
        if chain.count <= 60, 4 + prefix.count + chain.count + 1 <= 100 { return ["    " + prefix + chain + ";"] }
        var lines = ["    " + prefix + root] + calls.map { "        " + $0 }
        lines[lines.count - 1] += ";"
        return lines
    }

    /// A constant array laid out as rustfmt lays it out: on one line when its items take at most 60 characters, the
    /// line at most 100 and no item more than one line, else an item to a line.
    private static func rustArray(_ prefix: String, _ items: [String]) -> [String] {
        let joined = items.joined(separator: ", ")
        if joined.count <= 60, prefix.count + joined.count + 3 <= 100, !items.contains(where: { $0.contains("\n") }) {
            return [prefix + "[" + joined + "];"]
        }
        return [prefix + "["] + items.map { "    " + $0 + "," } + ["];"]
    }

    /// `use` lines, the names from one module joined, in the order rustfmt sorts them.
    private static func rustUses(_ paths: Set<String>) -> [String] {
        var groups: [String: [String]] = [:]
        for path in paths {
            let parts = path.split(separator: "::")
            groups[parts.dropLast().joined(separator: "::"), default: []].append(String(parts.last!))
        }
        let lines = groups.map { module, names in
            "use " + module + "::" + (names.count == 1 ? names[0] : "{" + names.sorted().joined(separator: ", ") + "}") + ";"
        }
        return lines.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// A raw string, with enough `#`s that nothing in it ends it early; an escaped string for text with characters that
    /// need escapes.
    private static func rustRaw(_ text: String) -> String {
        guard !needsEscape(text) else { return PGQueryCodePrograms.rustString(text) }
        var hashes = "#"
        while PGQueryCodeSQL.holds(text, "\"" + hashes) { hashes += "#" }
        return "r" + hashes + "\"" + text + "\"" + hashes
    }
}
