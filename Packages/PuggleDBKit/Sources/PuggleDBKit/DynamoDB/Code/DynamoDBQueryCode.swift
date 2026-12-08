import Foundation

// MARK: Query Code

/// An Amazon DynamoDB request as a program in another language, on the AWS SDK for that language, with the
/// connection's region and endpoint and none of its secrets: AWS keys are found where the AWS SDK looks for them, and
/// DynamoDB local's placeholder key, which isn't a secret, is written in. A PartiQL statement runs with
/// ExecuteStatement; a table tab's Query or Scan runs as that call. Each program reads every page and prints each item
/// as the AWS SDK gives it.
public enum DynamoDBQueryCode {
    /// The languages, each on its AWS SDK.
    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, java, csharp, go, ruby, php, rust

        /// The language itself, so the languages fill a picker.
        public var id: Self { self }

        /// The language's name as menus show it: "JavaScript (Node.js)".
        public var displayName: String {
            switch self {
            case .python: "Python"
            case .javascript: "JavaScript (Node.js)"
            case .java: "Java"
            case .csharp: "C#"
            case .go: "Go"
            case .ruby: "Ruby"
            case .php: "PHP"
            case .rust: "Rust"
            }
        }

        /// The extension a file of this code takes, without the dot.
        public var fileExtension: String {
            switch self {
            case .python: "py"
            case .javascript: "js"
            case .java: "java"
            case .csharp: "cs"
            case .go: "go"
            case .ruby: "rb"
            case .php: "php"
            case .rust: "rs"
            }
        }
    }

    /// What a program sends.
    public enum Request: Hashable, Sendable {
        /// A PartiQL script, whose first statement the program runs with ExecuteStatement: its `?` parameters in order
        /// (nil for one with no value, sent as NULL), read with strongly consistent reads or not.
        case partiQL(script: String, parameters: [DynamoDBValue?], consistentRead: Bool)
        /// A table tab's Query or Scan.
        case request(DynamoDBSavedRequest)
    }

    /// The environment variables a program's notes name.
    public enum Variable {
        public static let accessKeyID = "AWS_ACCESS_KEY_ID"
        public static let secretAccessKey = "AWS_SECRET_ACCESS_KEY"
        public static let sessionToken = "AWS_SESSION_TOKEN"
        public static let roleARN = "AWS_ROLE_ARN"
        public static let webIdentityTokenFile = "AWS_WEB_IDENTITY_TOKEN_FILE"
    }

    /// A complete program that sends `request` to the profile's DynamoDB (its region, DynamoDB local or its custom
    /// endpoint, with FIPS and dual-stack endpoints as the profile asks) with AWS keys found where the AWS SDK looks
    /// for them (the profile's named AWS profile, or DynamoDB local's placeholder key), reads every page, and prints
    /// each item. What the program can't do the connection's way is said in a comment at the top, with what it does
    /// instead: signing in with single sign-on, taking on a role, reading through DAX, and an SSH tunnel or a proxy
    /// PuggleDB goes through.
    public static func generate(_ request: Request, profile: DynamoDBProfile, language: Language) -> String {
        DynamoDBQueryCodePrograms.program(DynamoDBQueryCodeInput(request: request, profile: profile), language: language)
    }
}

// MARK: What a program states

/// What every program states: where it connects, how it finds its keys, and the call it makes.
struct DynamoDBQueryCodeInput {
    /// Where the AWS keys come from.
    enum Keys: Hashable {
        /// Wherever the AWS SDK looks: the environment, the AWS config and credentials files, and so on.
        case found
        /// A named profile in the AWS config and credentials files.
        case profile(String)
        /// DynamoDB local's placeholder key, written in.
        case placeholder(accessKeyID: String, secretAccessKey: String)
    }

    /// The call the program makes, and its members as DynamoDB names them.
    enum Call: Hashable {
        case executeStatement(ExecuteStatement)
        case read(Read)
    }

    /// An ExecuteStatement call.
    struct ExecuteStatement: Hashable {
        var statement: String
        /// The parameters' values in order; empty for none.
        var parameters: [DynamoDBValue]
        var consistentRead: Bool
    }

    /// A Query or a Scan call.
    struct Read: Hashable {
        var operation: DynamoDBSavedRequest.Operation
        var tableName: String
        var indexName: String?
        var keyConditionExpression: String?
        var filterExpression: String?
        var projectionExpression: String?
        /// `ExpressionAttributeNames`, sorted by placeholder.
        var names: [(placeholder: String, name: String)]
        /// `ExpressionAttributeValues`, in the order written.
        var values: [(placeholder: String, value: DynamoDBValue)]
        var consistentRead: Bool
        /// False for a Query read in descending order; nil for DynamoDB's default.
        var scanIndexForward: Bool?
        var limit: Int?
        /// A parallel Scan's `TotalSegments`; nil for a Query or a Scan read as one.
        var totalSegments: Int?

        static func == (lhs: Read, rhs: Read) -> Bool {
            lhs.operation == rhs.operation && lhs.tableName == rhs.tableName && lhs.indexName == rhs.indexName
                && lhs.keyConditionExpression == rhs.keyConditionExpression && lhs.filterExpression == rhs.filterExpression
                && lhs.projectionExpression == rhs.projectionExpression && lhs.names.map(\.placeholder) == rhs.names.map(\.placeholder)
                && lhs.names.map(\.name) == rhs.names.map(\.name) && lhs.values.map(\.placeholder) == rhs.values.map(\.placeholder)
                && lhs.values.map(\.value) == rhs.values.map(\.value) && lhs.consistentRead == rhs.consistentRead
                && lhs.scanIndexForward == rhs.scanIndexForward && lhs.limit == rhs.limit && lhs.totalSegments == rhs.totalSegments
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(operation)
            hasher.combine(tableName)
            hasher.combine(indexName)
        }

        /// DynamoDB's name of the call: "Query", "Scan".
        var operationName: String { operation.displayName }
    }

    /// The region requests are signed for; empty for the one the AWS SDK finds.
    var region: String
    /// DynamoDB local's or the custom endpoint's URL; nil for the region's own endpoint.
    var endpoint: String?
    var usesFIPS: Bool
    var usesDualStack: Bool
    var keys: Keys
    var call: Call
    /// What the program states in its opening comment, gathered as the input is read.
    var notes = QueryCodeNotes()

    init(request: DynamoDBQueryCode.Request, profile: DynamoDBProfile) {
        let region = profile.effectiveRegion
        self.region = region
        endpoint = profile.effectiveEndpointURL.map(\.absoluteString)
        usesFIPS = profile.deployment == .aws && profile.usesFIPS
        usesDualStack = profile.deployment == .aws && profile.usesDualStack
        keys = .found
        call = .executeStatement(ExecuteStatement(statement: "", parameters: [], consistentRead: false))
        readKeys(profile)
        readPlace(profile)
        switch request {
        case .partiQL(let script, let parameters, let consistentRead):
            readPartiQL(script: script, parameters: parameters, consistentRead: consistentRead, profile: profile)
        case .request(let saved):
            readRequest(saved, profile: profile)
        }
    }

    // MARK: Reading the profile

    private mutating func readKeys(_ profile: DynamoDBProfile) {
        switch profile.aws.keys {
        case .accessKey(let accessKeyID):
            let id = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
            notes.add("The connection signs in with the access key " + (id.isEmpty ? "it names" : id) + ": set "
                + "\(DynamoDBQueryCode.Variable.accessKeyID) to it and \(DynamoDBQueryCode.Variable.secretAccessKey) to its secret access key "
                + "(and \(DynamoDBQueryCode.Variable.sessionToken) to its session token, for temporary keys) before running it, or let the "
                + "AWS SDK find keys where it looks for them.")
        case .environment:
            notes.add("The AWS SDK reads \(DynamoDBQueryCode.Variable.accessKeyID) and \(DynamoDBQueryCode.Variable.secretAccessKey) from the "
                + "environment, as the connection does.")
        case .profile(let name):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { keys = .profile(name) }
        case .identityCenter(let settings):
            var place = ""
            let account = settings.accountID.trimmingCharacters(in: .whitespacesAndNewlines)
            let role = settings.roleName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !account.isEmpty && !role.isEmpty {
                place = " for the role \(role) in the account \(account)"
            } else if !account.isEmpty {
                place = " for the account \(account)"
            }
            notes.add("The connection signs in with IAM Identity Center in the browser. This program uses the AWS keys the AWS SDK finds: "
                + "an IAM Identity Center profile in your AWS config file\(place), once you're signed in, gives them.")
        case .saml(let settings):
            let role = settings.preferredRole.trimmingCharacters(in: .whitespacesAndNewlines)
            notes.add("The connection signs in through SAML in the browser, which the AWS SDK can't do. This program uses the AWS keys the "
                + "AWS SDK finds: use keys for " + (role.isEmpty ? "the IAM role you sign in to with SAML." : "the IAM role \(role)."))
        case .webIdentity(let settings):
            let role = settings.roleARN.trimmingCharacters(in: .whitespacesAndNewlines)
            notes.add("The connection signs in with OpenID Connect in the browser. The AWS SDK takes on a role with an ID token by itself: "
                + "set \(DynamoDBQueryCode.Variable.roleARN) to " + (role.isEmpty ? "the role's ARN" : role) + " and "
                + "\(DynamoDBQueryCode.Variable.webIdentityTokenFile) to the path of a file that holds the ID token before running it.")
        case .localPlaceholder(let accessKeyID):
            let id = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
            keys = .placeholder(accessKeyID: id.isEmpty ? AWSKeySource.defaultLocalAccessKeyID : id,
                                secretAccessKey: AWSStaticCredentialsProvider.localSecretAccessKey)
        }
        if let role = profile.aws.assumeRole {
            let arn = role.roleARN.trimmingCharacters(in: .whitespacesAndNewlines)
            var sentence = "The connection takes on the IAM role " + (arn.isEmpty ? "it names" : arn)
            let externalID = role.externalID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !externalID.isEmpty { sentence += " with the external ID \(externalID)" }
            if !role.mfaSerial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { sentence += " and an MFA code" }
            notes.add(sentence + ". This program signs with the keys it finds as they are, so give it that role's keys: a profile in your AWS "
                + "config file whose role_arn is the role, for instance.")
        }
    }

    private mutating func readPlace(_ profile: DynamoDBProfile) {
        switch profile.deployment {
        case .aws:
            if region.isEmpty { notes.add("The connection names no region, so the program uses the one the AWS SDK finds.") }
        case .local:
            break
        case .customEndpoint:
            if endpoint == nil {
                notes.add("The connection's custom endpoint isn't a URL, so the program uses the region's own endpoint.")
            }
            if region.isEmpty { notes.add("The program signs its requests for the region the AWS SDK finds.") }
        case .dax:
            if region.isEmpty { notes.add("The program uses the region the AWS SDK finds.") }
        }
        let place = profile.deployment == .local ? "DynamoDB local" : "DynamoDB"
        if profile.usesSSH {
            notes.add("PuggleDB reaches \(place) through an SSH tunnel" + (profile.proxy == nil ? "" : " and a proxy")
                + "; this program connects to it directly, so run it where \(place) can be reached.")
        } else if let proxy = profile.proxy {
            notes.add("PuggleDB reaches \(place) through the \(proxy.kind == .socks5 ? "SOCKS5" : "HTTP") proxy at "
                + "\(Self.address(proxy.host.trimmingCharacters(in: .whitespaces), port: proxy.port)); this program connects to it directly, "
                + "so run it where \(place) can be reached.")
        }
    }

    /// A host with its port for a sentence, an IPv6 address in brackets.
    static func address(_ host: String, port: Int) -> String {
        (host.contains(":") && !host.hasPrefix("[") ? "[" + host + "]" : host) + ":\(port)"
    }

    // MARK: Reading the request

    private mutating func readPartiQL(script: String, parameters: [DynamoDBValue?], consistentRead: Bool, profile: DynamoDBProfile) {
        let syntax = DynamoDBPartiQLSyntax()
        let statements = syntax.statements(in: script).map { DynamoDBPartiQLSyntax.sentText($0.text) }.filter { !$0.isEmpty }
        let statement = statements.first ?? script.trimmingCharacters(in: .whitespacesAndNewlines)
        if statements.count > 1 {
            notes.add("The PartiQL holds \(statements.count) statements, and ExecuteStatement runs one at a time: this program runs the "
                + "first. Make a program from each of the others.")
        }
        let count = DynamoDBPartiQLStatement(statement).parameterCount
        var values: [DynamoDBValue] = []
        var missing: [String] = []
        for index in 0..<count {
            if index < parameters.count, let value = parameters[index] {
                values.append(value)
            } else {
                values.append(.null)
                missing.append("?\(index + 1)")
            }
        }
        if !missing.isEmpty {
            let names = TransferText.list(missing)
            notes.add(missing.count == 1 ? "The parameter \(names) has no value here, so the program sends NULL for it."
                : "The parameters \(names) have no values here, so the program sends NULL for them.")
        }
        if profile.deployment == .dax {
            notes.add("PuggleDB sends PartiQL to DynamoDB in the region, never through DAX, and so does this program.")
        }
        call = .executeStatement(ExecuteStatement(statement: statement, parameters: values, consistentRead: consistentRead))
    }

    private mutating func readRequest(_ saved: DynamoDBSavedRequest, profile: DynamoDBProfile) {
        func text(_ expression: String) -> String? {
            let trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : expression
        }
        var values: [(placeholder: String, value: DynamoDBValue)] = []
        do {
            values = try DynamoDBJSON.item(from: saved.values.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : saved.values)
                .attributes.map { ($0.name, $0.value) }
        } catch {
            notes.add("The values aren't DynamoDB JSON (\(error.message)), so the program sends none: write them in before running it.")
        }
        let index = saved.indexName.flatMap { $0.isEmpty ? nil : $0 }
        let read = Read(operation: saved.operation, tableName: saved.tableName, indexName: index,
                        keyConditionExpression: saved.operation == .query ? text(saved.keyConditionExpression) : nil,
                        filterExpression: text(saved.filterExpression), projectionExpression: text(saved.projectionExpression),
                        names: saved.names.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }, values: values,
                        consistentRead: saved.consistentRead, scanIndexForward: saved.operation == .query && !saved.scanIndexForward ? false : nil,
                        limit: saved.limit, totalSegments: saved.operation == .scan ? saved.totalSegments.flatMap { $0 > 1 ? $0 : nil } : nil)
        if saved.operation == .scan {
            notes.add("A Scan reads the whole \(index == nil ? "table" : "index"), a page at a time, and this program reads every page.")
        }
        if let segments = read.totalSegments {
            notes.add("PuggleDB reads the Scan's \(segments) segments at once; this program reads them one after another, each to its end. "
                + "Run the segments in threads or tasks of your own to read them at once.")
        }
        if let limit = saved.limit {
            notes.add("Limit is how many items DynamoDB reads for each page (\(limit)); the program reads on until there are no more pages.")
        }
        if profile.deployment == .dax, let dax = profile.dax {
            notes.add("PuggleDB reads through the DAX cluster \(dax.effectiveClusterName); this program reads from DynamoDB in the region "
                + "directly. DAX has its own client for some languages, which caches what it reads.")
        }
        call = .read(read)
    }
}
