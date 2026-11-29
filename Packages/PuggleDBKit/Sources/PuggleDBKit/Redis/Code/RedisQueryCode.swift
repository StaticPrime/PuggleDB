import Foundation

// MARK: Query Code

/// Redis commands as a program in another language, connecting with the connection’s settings (the password read
/// from the `REDIS_PASSWORD` environment variable, never written in), sending each command as written and printing
/// each reply, or its error.
public enum RedisQueryCode {
    /// The environment variable the programs read the password from.
    public static let passwordVariable = "REDIS_PASSWORD"

    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, java, csharp, go, ruby, php, rust

        public var id: Self { self }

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

        /// The library the program uses.
        public var libraryName: String {
            switch self {
            case .python: "redis-py"
            case .javascript: "node-redis"
            case .java: "Jedis"
            case .csharp: "StackExchange.Redis"
            case .go: "go-redis"
            case .ruby: "redis-rb"
            case .php: "Predis"
            case .rust: "redis-rs"
            }
        }
    }

    /// A program that runs a script’s commands in order, each as many times as its repeat count says. Commands that
    /// couldn’t be read are left out. `database` is the logical database to start in (the profile’s when nil), and
    /// `node` the server to connect to (the profile’s first host when nil; for a Sentinel connection, pass the primary).
    public static func generate(_ script: RedisScript, profile: RedisProfile, database: Int? = nil, node: RedisNode? = nil,
                                language: Language) -> String {
        let steps = script.commands.filter { $0.problem == nil }.map { RedisQueryCodeStep(arguments: $0.arguments, repeatCount: $0.repeatCount, text: $0.text) }
        return RedisQueryCodePrograms.program(RedisQueryCodeInput(steps: steps, profile: profile, database: database, node: node), language: language)
    }

    /// A program that runs commands in order.
    public static func generate(commands: [RedisCommand], profile: RedisProfile, database: Int? = nil, node: RedisNode? = nil,
                                language: Language) -> String {
        let steps = commands.filter { !$0.arguments.isEmpty }.map { RedisQueryCodeStep(arguments: $0.arguments, repeatCount: 1, text: $0.description) }
        return RedisQueryCodePrograms.program(RedisQueryCodeInput(steps: steps, profile: profile, database: database, node: node), language: language)
    }
}

/// One command of a program, and how many times to send it.
struct RedisQueryCodeStep {
    var arguments: [Data]
    var repeatCount: Int
    /// The command as written, for the comment above it.
    var text: String

    var name: String { arguments.first.map { String(decoding: $0, as: UTF8.self).uppercased() } ?? "" }

    /// The comment text: the command as written, with a repeat count when it has one, on one line (invisible
    /// characters and line breaks, which could end a comment early, become spaces).
    var comment: String {
        var line = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            line.append(QueryCodeText.needsEscape(scalar) && scalar != "\t" ? " " : scalar)
        }
        return repeatCount > 1 ? "\(repeatCount) \(String(line))" : String(line)
    }
}

/// Where every program connects.
struct RedisQueryCodeInput {
    var steps: [RedisQueryCodeStep]
    var host: String
    var port: Int
    var username: String
    var database: Int
    var usesTLS: Bool
    var allowsInvalidCertificates: Bool
    var tlsServerName: String?
    var deployment: RedisDeployment
    /// Whether the server was given (rather than the profile’s first host).
    var connectsToNode: Bool

    init(steps: [RedisQueryCodeStep], profile: RedisProfile, database: Int?, node: RedisNode? = nil) {
        self.steps = steps
        host = node?.host ?? profile.hosts.first?.host ?? "localhost"
        port = node?.port ?? profile.hosts.first?.port ?? RedisHost.defaultPort
        connectsToNode = node != nil
        username = profile.username
        self.database = database ?? profile.database
        usesTLS = profile.usesTLS
        allowsInvalidCertificates = profile.tls.allowsInvalidCertificates
        tlsServerName = profile.tlsServerName.flatMap { $0.isEmpty ? nil : $0 }
        deployment = profile.deployment
    }

    /// A note for connections a single-server client doesn’t reach the same way.
    var deploymentNote: String? {
        switch deployment {
        case .cluster: "This connects to one node of the cluster; the library’s cluster client follows keys to their nodes."
        case .sentinel: connectsToNode ? "This connects to the primary directly; the library’s Sentinel client follows it when it fails over."
            : "These are the first sentinel’s host and port; use the primary’s, or the library’s Sentinel client, which finds it."
        case .automatic, .standalone: nil
        }
    }
}
