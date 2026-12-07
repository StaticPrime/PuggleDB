import Foundation
import RedshiftStandIn

// Runs a local Redshift stand-in until it's stopped: its fronts, its fake AWS endpoint and its test identity providers.
// Prints one JSON line describing it (`RedshiftStandInSummary`), writes its events to standard error as JSON lines, and
// answers SIGTERM and SIGINT (stop), SIGUSR1 (end every session, as a reboot does) and SIGUSR2 (expire every temporary
// credential, role session and identity-provider token).

/// What `redshift-standin --help` prints.
let usage = """
    Usage: redshift-standin --backend <url> [options]

    Plays Amazon Redshift clusters and Serverless workgroups over a local PostgreSQL server, for tests. Sets the server
    up, opens a front on 127.0.0.1 for each endpoint, starts a fake AWS endpoint and test identity providers, prints one
    JSON line describing them (each endpoint's port, the host map, the AWS and identity-provider addresses, the CA, the
    test keys and users), writes its events to standard error as JSON lines, and runs until it's sent SIGTERM or
    SIGINT. SIGUSR1 ends every session, as a reboot does; SIGUSR2 expires every temporary credential, role session and
    identity-provider token.

      --backend <url>               the PostgreSQL server and its superuser, as a postgresql:// URL
      --identity <file.p12>         the fronts' TLS identity, whose certificate names every endpoint (without one, TLS
                                    is refused and so is every connection, unless --tls-optional)
      --identity-password <text>    the identity's password (puggledb)
      --cluster <name>[=paused]     a provisioned cluster to play, paused or not (more than once for several; replaces
                                    puggledb-test and puggledb-paused)
      --workgroup <name>            a Serverless workgroup to play, in the namespace <name>-ns (more than once; replaces
                                    puggledb-wg)
      --tls-optional                takes connections without TLS too, as clusters made before 2025 do
      --parameter-status <profile>  the ParameterStatus messages after a sign-in: standard or minimal (standard)
      --max-protocol <level>        the highest client_protocol_version agreed to, 0 to 3 (3)
      --temporary-password-auth <request>
                                    how a temporary password is asked for: md5 or cleartext (md5)
      --paused-connect <mode>       what a paused cluster's endpoint does with a connection: refuse, silent or
                                    unmapped (refuse)
      --state-delay <seconds>       how long each change of a cluster's or workgroup's state takes (2)
      --idle-session <seconds>      how long a session may sit idle (Redshift's own: 4 hours, 1 hour on Serverless)
      --idle-transaction <seconds>  how long a session may sit idle in a transaction (21600)
      --max-connections <n>         the most sessions an endpoint takes at once (2000)
      --build <version>             the release version() reports (1.0.12103)
      --environment-file <file>     writes the variables a test needs for the fake AWS endpoint and identity providers
                                    to <file>, one NAME=value line each, before the JSON line
      --help                        shows this
    """

/// Why the flags can't be used, in a sentence.
struct FlagError: Error {
    var message: String
}

/// What the flags ask for.
struct Options {
    var configuration: RedshiftStandInConfiguration
    /// Where to write the fake AWS endpoint's variables.
    var environmentFile: String?
}

/// The options the flags describe; nil when they ask for help.
func options(from arguments: [String]) throws(FlagError) -> Options? {
    var backend: RedshiftStandInConfiguration.Backend?
    var environmentFile: String?
    var identityPath: String?
    var identityPassword = "puggledb"
    var clusters: [RedshiftStandInConfiguration.Cluster] = []
    var workgroups: [RedshiftStandInConfiguration.Workgroup] = []
    var settings: [(inout RedshiftStandInConfiguration) -> Void] = []
    var remaining = arguments[...]
    func value(for flag: String) throws(FlagError) -> String {
        guard let value = remaining.popFirst() else { throw FlagError(message: "\(flag) needs a value.") }
        return value
    }
    func seconds(for flag: String) throws(FlagError) -> Double {
        guard let seconds = Double(try value(for: flag)), seconds >= 0 else { throw FlagError(message: "\(flag) takes a number of seconds.") }
        return seconds
    }
    func choice<Choice: RawRepresentable & CaseIterable>(for flag: String, _: Choice.Type) throws(FlagError) -> Choice where Choice.RawValue == String {
        let text = try value(for: flag)
        guard let choice = Choice(rawValue: text) else {
            throw FlagError(message: "\(flag) takes " + Choice.allCases.map(\.rawValue).joined(separator: ", ") + ", not “\(text)”.")
        }
        return choice
    }
    while let flag = remaining.popFirst() {
        switch flag {
        case "--help", "-h":
            return nil
        case "--backend":
            let text = try value(for: flag)
            guard let parsed = RedshiftStandInConfiguration.Backend(url: text) else {
                throw FlagError(message: "--backend takes a postgresql:// URL, like postgresql://postgres:secret@127.0.0.1:5432/postgres.")
            }
            backend = parsed
        case "--identity":
            identityPath = try value(for: flag)
        case "--identity-password":
            identityPassword = try value(for: flag)
        case "--cluster":
            let text = try value(for: flag)
            let isPaused = text.hasSuffix("=paused")
            let name = isPaused ? String(text.dropLast("=paused".count)) : text
            guard RedshiftStandInConfiguration.isIdentifier(name) else { throw FlagError(message: "“\(name)” isn’t a cluster identifier (lower-case letters, digits and hyphens).") }
            clusters.append(RedshiftStandInConfiguration.Cluster(identifier: name, isPaused: isPaused))
        case "--workgroup":
            let name = try value(for: flag)
            guard RedshiftStandInConfiguration.isIdentifier(name) else { throw FlagError(message: "“\(name)” isn’t a workgroup name (lower-case letters, digits and hyphens).") }
            workgroups.append(RedshiftStandInConfiguration.Workgroup(name: name, namespace: name + "-ns"))
        case "--tls-optional":
            settings.append { $0.requiresTLS = false }
        case "--parameter-status":
            let profile = try choice(for: flag, RedshiftStandInConfiguration.ParameterStatusProfile.self)
            settings.append { $0.parameterStatus = profile }
        case "--max-protocol":
            guard let level = Int(try value(for: flag)), (0...3).contains(level) else { throw FlagError(message: "--max-protocol takes 0, 1, 2 or 3.") }
            settings.append { $0.maxProtocolLevel = level }
        case "--temporary-password-auth":
            let request = try choice(for: flag, RedshiftStandInConfiguration.TemporaryPasswordRequest.self)
            settings.append { $0.temporaryPasswordRequest = request }
        case "--paused-connect":
            let mode = try choice(for: flag, RedshiftStandInConfiguration.PausedConnect.self)
            settings.append { $0.pausedConnect = mode }
        case "--state-delay":
            let delay = try seconds(for: flag)
            settings.append { $0.stateDelaySeconds = delay }
        case "--idle-session":
            let limit = try seconds(for: flag)
            settings.append { $0.idleSessionSeconds = limit }
        case "--idle-transaction":
            let limit = try seconds(for: flag)
            settings.append { $0.idleTransactionSeconds = limit }
        case "--max-connections":
            guard let count = Int(try value(for: flag)), count >= 1 else { throw FlagError(message: "--max-connections takes a number of sessions.") }
            settings.append { $0.maxConnections = count }
        case "--build":
            let build = try value(for: flag)
            settings.append { $0.build = build }
        case "--environment-file":
            environmentFile = try value(for: flag)
        default:
            throw FlagError(message: "“\(flag)” isn’t a flag the stand-in knows.")
        }
    }
    guard let backend else { throw FlagError(message: "The stand-in needs --backend, the PostgreSQL server it plays Redshift over.") }
    var configuration = RedshiftStandInConfiguration(backend: backend,
                                                     identity: identityPath.map { RedshiftStandInConfiguration.Identity(pkcs12Path: $0, password: identityPassword) })
    if !clusters.isEmpty { configuration.clusters = clusters }
    if !workgroups.isEmpty { configuration.workgroups = workgroups }
    for setting in settings {
        setting(&configuration)
    }
    return Options(configuration: configuration, environmentFile: environmentFile)
}

extension RedshiftStandInConfiguration {
    /// Whether `name` can be a cluster identifier or workgroup name: lower-case letters, digits and hyphens, starting
    /// with a letter.
    static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, ("a"..."z").contains(first) else { return false }
        return name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }
}

/// The signals the stand-in answers, as they arrive; it keeps their dispatch sources alive.
///
/// `@unchecked Sendable`: the sources are set up once, in `init`, and only kept afterwards.
final class SignalWatcher: @unchecked Sendable {
    let signals: AsyncStream<Int32>
    private var sources: [any DispatchSourceSignal] = []

    init(_ numbers: [Int32]) {
        let (signals, continuation) = AsyncStream<Int32>.makeStream()
        self.signals = signals
        for number in numbers {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { continuation.yield(number) }
            source.resume()
            sources.append(source)
        }
    }
}

let parsed: Options
do {
    guard let options = try options(from: Array(CommandLine.arguments.dropFirst())) else {
        print(usage)
        exit(0)
    }
    parsed = options
} catch {
    FileHandle.standardError.write(Data(("redshift-standin: " + error.message + "\n\n" + usage + "\n").utf8))
    exit(2)
}

let watcher = SignalWatcher([SIGTERM, SIGINT, SIGUSR1, SIGUSR2])
let standIn: RedshiftStandIn
do {
    standIn = try await RedshiftStandIn.start(configuration: parsed.configuration)
} catch {
    FileHandle.standardError.write(Data("redshift-standin: \(error.localizedDescription)\n".utf8))
    exit(1)
}
let aws: RedshiftStandInAWS
do {
    aws = try await RedshiftStandInAWS(configuration: parsed.configuration, host: standIn.state, identityProviders: standIn.identityProviders)
    if let file = parsed.environmentFile {
        let lines = aws.endpoints.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)\n" }.joined()
        try Data(lines.utf8).write(to: URL(fileURLWithPath: file))
    }
} catch {
    await standIn.stop()
    FileHandle.standardError.write(Data("redshift-standin: the fake AWS endpoint couldn’t start: \(error.localizedDescription)\n".utf8))
    exit(1)
}
print(await standIn.summary(aws: aws.endpoints).jsonLine)
fflush(stdout)
Task {
    for await event in standIn.events {
        FileHandle.standardError.write(Data((event.jsonLine + "\n").utf8))
    }
}
for await number in watcher.signals {
    switch number {
    case SIGUSR1:
        await standIn.endAllSessions()
    case SIGUSR2:
        await standIn.state.expireCredentials()
        aws.expireEverything()
        standIn.identityProviders.expireEverything()
    default:
        aws.stop()
        await standIn.stop()
        exit(0)
    }
}
