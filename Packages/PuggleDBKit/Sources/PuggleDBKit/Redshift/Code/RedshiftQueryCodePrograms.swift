import Foundation

/// The programs, one per language. Each connects with the profile's settings, signs in the profile's way where its
/// driver can (secrets from environment variables, AWS keys where the AWS SDK looks for them), starts the session as
/// the profile does, runs the statement with its parameters sent as text, and prints the rows it returns or how many it
/// changed. What the driver can't do the connection's way is said in a comment at the top, with what the program does
/// instead.
enum RedshiftQueryCodePrograms {
    typealias Input = RedshiftQueryCodeInput
    typealias Variable = RedshiftQueryCode.Variable
    typealias Language = RedshiftQueryCode.Language

    /// How a program on a PostgreSQL driver gets the user name and password it signs in with, the only sign-in those
    /// drivers have.
    enum Credentials: Hashable {
        /// The connection's user (nil: from `REDSHIFT_USER`) and the password from `REDSHIFT_PASSWORD`.
        case password(user: String?)
        /// The `username` and `password` in an AWS Secrets Manager secret, read in `region` (empty: the AWS SDK's).
        case secret(id: String, region: String)
        /// IAM's temporary credentials.
        case iam(Input.IAMCall)

        /// The AWS calls need the AWS SDK.
        var usesAWS: Bool {
            if case .password = self { false } else { true }
        }
    }

    /// The program in `language`, with its notes in a comment at the top.
    static func program(_ input: Input, language: Language) -> String {
        var notes = QueryCodeNotes()
        let library = language.libraryName
        let place = "the \(input.serverNoun)"
        // Redshift's own drivers find a cluster's endpoint themselves where they can, and say so if they can't.
        if input.hasNoHost, !language.isRedshiftDriver { endpointNote(input, notes: &notes) }
        if input.usesSSH {
            notes.add("PuggleDB reaches \(place) through an SSH tunnel" + (input.proxy == nil ? "" : " and a proxy")
                + "; this program connects to it directly, so run it where \(place) can be reached.")
        } else if let proxy = input.proxy {
            notes.add("PuggleDB reaches \(place) through the \(proxy.kind == .socks5 ? "SOCKS5" : "HTTP") proxy at "
                + "\(address(proxy.host.trimmingCharacters(in: .whitespaces), port: proxy.port)); this program connects to it directly, so run it where "
                + "\(place) can be reached.")
        }
        if input.statementCount > 1 {
            notes.add("The SQL holds \(input.statementCount) statements, and \(library) runs one at a time: this program runs the first. Make a "
                + "program from each of the others.")
        }
        if !input.missing.isEmpty {
            let names = TransferText.list(input.missing)
            notes.add(input.missing.count == 1 ? "The parameter \(names) has no value here, so the program sends NULL for it."
                : "The parameters \(names) have no values here, so the program sends NULL for them.")
        }
        if input.sslMode != input.connectionSSLMode {
            notes.add("\(input.signIn.sentenceName) goes only over TLS, so this program uses the TLS mode require in place of the connection's "
                + "\(input.connectionSSLMode.rawValue).")
        }
        let lines: [String] = switch language {
        case .python: python(input, notes: &notes)
        case .javascript: javascript(input, notes: &notes)
        case .java: java(input, notes: &notes)
        case .csharp: csharp(input, notes: &notes)
        case .go: go(input, notes: &notes)
        case .ruby: ruby(input, notes: &notes)
        case .php: php(input, notes: &notes)
        case .rust: rust(input, notes: &notes)
        }
        let prefix = language == .python || language == .ruby ? "# " : "// "
        // A note may hold a name from the connection: every line of it is a comment, and nothing in it ends the comment
        // early (PHP's `?>`) or turns into a line break (Java's `\u000a`).
        var header = notes.commentLines().flatMap { $0.split(whereSeparator: \.isNewline) }.map { line -> String in
            var line = String(line)
            if language == .php { line = line.replacingOccurrences(of: "?>", with: "? >") }
            if language == .java, line.contains("\\u") { line = line.replacingOccurrences(of: "\\", with: "\\\\") }
            return prefix + line
        }
        if !header.isEmpty { header.append("") }
        // PHP's comments go after its opening tag.
        if language == .php { return (["<?php", ""] + header + lines).joined(separator: "\n") + "\n" }
        return (header + lines).joined(separator: "\n") + "\n"
    }

    /// A host with its port for a sentence, an IPv6 address in brackets.
    static func address(_ host: String, port: Int) -> String {
        (host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host) + ":\(port)"
    }

    // MARK: Signing in

    /// How a program on a PostgreSQL driver signs in, with the notes on what it does in place of a sign-in its driver
    /// can't do.
    static func credentials(_ input: Input, language: Language, notes: inout QueryCodeNotes) -> Credentials {
        let library = language.libraryName
        let credentials: Credentials
        switch input.signIn {
        case .password:
            credentials = .password(user: input.user.isEmpty ? nil : input.user)
        case .secretsManager(let secretID):
            credentials = .secret(id: secretID, region: input.secretRegion(secretID))
        case .iam(let request):
            credentials = .iam(input.iamCall(request))
        case .saml(let settings):
            notes.add("\(library) can't sign in through SAML in the browser, so this program gets the temporary password from IAM with the AWS keys "
                + "the AWS SDK finds: use keys for the IAM role you sign in to with SAML.")
            credentials = .iam(input.iamCall(input.federatedRequest(settings)))
        case .oidc(let settings):
            // JavaScript's, C#'s and Rust's programs ask for the token's keys themselves.
            webIdentityNote(settings, library: library, keysFirst: ![.javascript, .csharp, .rust].contains(language), notes: &notes)
            credentials = .iam(input.iamCall(input.federatedRequest(settings)))
        case .identityCenter:
            notes.add("\(library) can't send IAM Identity Center's token to Redshift, so this program signs in with a password instead.")
            credentials = .password(user: input.user.isEmpty ? nil : input.user)
        case .identityProviderToken:
            notes.add("\(library) can't send an identity provider's token to Redshift, so this program signs in with a password instead.")
            credentials = .password(user: input.user.isEmpty ? nil : input.user)
        }
        switch credentials {
        case .password(let user):
            notes.add(user == nil ? "Set \(Variable.user) to the user name and \(Variable.password) to the password before running it."
                : "Set \(Variable.password) to the password before running it.")
            passwordExchangeNote(library: library, notes: &notes)
        case .secret(_, let region):
            if case .oidc = input.signIn {} else { awsKeysNote(input, notes: &notes) }
            if region.isEmpty { regionNote(notes: &notes) }
            passwordExchangeNote(library: library, notes: &notes)
        case .iam(let call):
            if case .oidc = input.signIn {} else { awsKeysNote(input, notes: &notes) }
            iamCallNotes(input, call: call, notes: &notes)
        }
        return credentials
    }

    /// The PostgreSQL drivers answer MD5, Redshift's usual way of asking for a password, but not its SHA-256 exchange.
    static func passwordExchangeNote(library: String, notes: inout QueryCodeNotes) {
        notes.add("\(library) answers Redshift's MD5 password exchange, its default, but not the SHA-256 one Redshift uses for a user whose "
            + "password was set with sha256|.")
    }

    /// Where the AWS keys come from, when the program finds them as the connection does.
    static func awsKeysNote(_ input: Input, notes: inout QueryCodeNotes) {
        switch input.awsKeys {
        case .sdkDefault:
            notes.add("The AWS SDK finds the AWS keys where it always looks: environment variables, your AWS config and credentials files, or the "
                + "role the program runs as.")
        case .environment:
            notes.add("Set AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and, for temporary keys, AWS_SESSION_TOKEN before running it, as the "
                + "connection reads them.")
        case .accessKey:
            notes.add("Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY to the connection's AWS access key (and AWS_SESSION_TOKEN for temporary "
                + "keys) before running it.")
        case .profile:
            break
        }
    }

    /// The note for a program that connects to `endpointPlaceholder` because the connection names no host and its driver
    /// can't look the endpoint up: where PuggleDB finds it, and to put it there.
    static func endpointNote(_ input: Input, notes: inout QueryCodeNotes) {
        let serverless = input.deployment == .serverless
        let name = serverless ? input.workgroupName : input.clusterIdentifier
        let whose = name.isEmpty ? "the \(input.serverNoun)'s endpoint" : "the endpoint of the \(input.serverNoun) \(name)"
        notes.add("The connection names no host, so PuggleDB finds \(whose) in AWS (" + (serverless ? "GetWorkgroup" : "DescribeClusters")
            + "): put that endpoint in place of \(input.host) below.")
    }

    static func regionNote(notes: inout QueryCodeNotes) {
        notes.add("The connection names no AWS Region, so the AWS SDK takes it from AWS_REGION or your AWS config.")
    }

    /// The notes for an IAM call PuggleDB can't make as the connection stands: a workgroup or cluster it doesn't name.
    static func iamCallNotes(_ input: Input, call: Input.IAMCall, notes: inout QueryCodeNotes) {
        if input.region.isEmpty { regionNote(notes: &notes) }
        if input.deployment == .serverless, input.workgroupName.isEmpty, case .clusterCredentials = call.action {
            notes.add("The connection doesn't name its Serverless workgroup, which IAM needs here: add its name after redshift-serverless-.")
        }
    }

    /// OpenID Connect through IAM: no driver signs in to the identity provider in the browser, but the AWS SDK trades an
    /// ID token in a file for the role's keys. `keysFirst`: the AWS SDK uses AWS keys in the environment before the
    /// token.
    static func webIdentityNote(_ settings: RedshiftSSOSettings, library: String, keysFirst: Bool, notes: inout QueryCodeNotes) {
        let role = settings.roleARN.trimmingCharacters(in: .whitespaces)
        notes.add("\(library) can't sign in to your identity provider in the browser, so this program takes an ID token you got another way: put "
            + "it in a file, and set AWS_WEB_IDENTITY_TOKEN_FILE to that file, AWS_ROLE_ARN to " + (role.isEmpty ? "the IAM role's ARN" : role)
            + " and AWS_ROLE_SESSION_NAME to a name for the session before running it" + (keysFirst ? ", with AWS_ACCESS_KEY_ID unset" : "")
            + ". The AWS SDK trades the token for the role's keys, which get the temporary password from IAM.")
    }

    /// The notes on a CA certificate file a program that checks the server's certificate names: the connection's own,
    /// or, for a driver that trusts no CAs of its own (Ruby's pg and PHP's pdo_pgsql), Amazon Redshift's bundle.
    static func caFileNote(_ input: Input, usesBundle: Bool, notes: inout QueryCodeNotes) {
        guard input.sslMode == .verifyCA || input.sslMode == .verifyFull else { return }
        if let caFile = input.caFile {
            notes.add("Run it in a folder that holds the connection's CA certificate, \(caFile).")
        } else if usesBundle {
            notes.add("Run it in a folder that holds Amazon Redshift's CA certificate bundle, \(RedshiftQueryCode.caBundleFile), which AWS "
                + "publishes at \(RedshiftQueryCode.caBundleURL).")
        }
    }

    // MARK: Text

    /// Whether `text` holds a character a language's multi-line string would show as something else.
    static func needsEscape(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }
    }
}
