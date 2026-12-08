import DynamoDBStandIn
import Foundation

// Runs a local DynamoDB stand-in until it's stopped: a front on 127.0.0.1 that plays Amazon DynamoDB's edge over
// DynamoDB local. Prints one JSON line describing it (`DynamoDBStandInSummary`), writes its events to standard error as
// JSON lines, and answers SIGTERM and SIGINT (stop), SIGUSR1 (settle every timed change now) and SIGUSR2 (expire every
// temporary key, token and assertion given out so far).

/// What `dynamodb-standin --help` prints.
let usage = """
    Usage: dynamodb-standin --local <url> [options]

    Plays Amazon DynamoDB over DynamoDB local, for tests. Waits until DynamoDB local answers, opens a front on
    127.0.0.1 that checks each request's signature the way AWS does and passes it on to DynamoDB local for the
    account and region it was signed for, prints one JSON line describing it (its address, the test accounts and
    keys), writes its events to standard error as JSON lines, and runs until it's sent SIGTERM or SIGINT.
    SIGUSR1 moves every timed change on to now; SIGUSR2 expires every temporary key, token and assertion given out.

      --local <url>                 DynamoDB local, like http://127.0.0.1:8000
      --identity <file.p12>         the TLS identity, whose certificate names every fake endpoint
      --identity-password <text>    the identity's password (puggledb)
      --environment-file <file>     writes the PUGGLEDB_LIVE_DYNAMODB_… variables a test needs to <file>, one
                                    NAME=value line each, before the JSON line
      --region <region>             the region clients are told to use (us-east-1)
      --account <id>                the account's 12-digit ID (123456789012)
      --access-key-id <id>          its test keys (AKIAPUGGLEDBDDTEST01 and its secret)
      --secret-access-key <text>
      --extra-account <id>          a second account (210987654321); --no-extra-account for none
      --extra-access-key-id <id>    its test keys (AKIAPUGGLEDBDDXACC01 and its secret)
      --extra-secret-access-key <text>
      --replica-regions <list>      the regions replicas may be made in, comma-separated (us-west-2,eu-west-1)
      --endpoint-host <name>        one more host name DynamoDB requests may be signed for, such as a VPC endpoint's
                                    (more than once for several)
      --signature-window <seconds>  how far a request's date may be from the clock (900)
      --strict-host                 refuses requests signed for 127.0.0.1 or localhost, so only AWS's names sign
      --dax                         runs the DAX front too: DAX clusters on 127.0.0.1 and DAX's management API
      --no-tls                      runs no TLS listener (nor the proxy), even with --identity
      --no-proxy                    runs no HTTPS proxy in front of the TLS listener
      --proxy-user <user:password>  the proxy asks for these (407 without them)
      --faults <file.json>          fault rules to start with: throttles, errors, dropped or reset connections,
                                    delays, stalls, damaged checksums, expired keys, transaction conflicts
      --seed <n>                    seeds the generator fault rules with a probability draw from
      --enforce-capacity            throttles reads and writes past a table's or index's capacity, with 300
                                    seconds of burst, and past an on-demand table's maxima
      --backup-seconds <n>          how long a backup takes to become available (1)
      --restore-seconds <n>         how long a restore takes before its table is active (2)
      --export-seconds <n>          how long an export to Amazon S3 takes (2)
      --import-seconds <n>          how long an import from Amazon S3 takes (2)
      --pitr-lag <n>                how far behind now the latest restorable time stays (300)
      --replica-seconds <n>         how long a new replica takes to become active (3)
      --incremental-export-minimum <n>
                                    the shortest window an incremental export may cover (900)
      --create-seconds <n>          how long a new table is CREATING, reads and writes refused (1)
      --update-seconds <n>          how long a changed table is UPDATING (1)
      --delete-seconds <n>          how long a deleted table is DELETING (1)
      --index-seconds <n>           how long a new global secondary index is CREATING, or a deleted one DELETING (3)
      --item-count-refresh <n>      how often item counts and sizes are taken afresh, 0 for every description (21600)
      --help                        shows this
    """

/// Why the flags can't be used, in a sentence.
struct FlagError: Error {
    var message: String
}

/// What the flags ask for.
struct Options {
    var configuration: DynamoDBStandInConfiguration
    /// Where to write the variables.
    var environmentFile: String?
}

/// The options the flags describe; nil when they ask for help.
func options(from arguments: [String]) throws(FlagError) -> Options? {
    var localURL: String?
    var environmentFile: String?
    var identityPath: String?
    var identityPassword = "puggledb"
    var settings: [(inout DynamoDBStandInConfiguration) -> Void] = []
    var remaining = arguments[...]
    func value(for flag: String) throws(FlagError) -> String {
        guard let value = remaining.popFirst() else { throw FlagError(message: "\(flag) needs a value.") }
        return value
    }
    func accountID(for flag: String) throws(FlagError) -> String {
        let id = try value(for: flag)
        guard id.count == 12, id.allSatisfy(\.isASCII), id.allSatisfy(\.isNumber) else { throw FlagError(message: "\(flag) takes a 12-digit account ID.") }
        return id
    }
    func seconds(for flag: String) throws(FlagError) -> Double {
        guard let seconds = Double(try value(for: flag)), seconds >= 0, seconds.isFinite else {
            throw FlagError(message: "\(flag) takes a number of seconds.")
        }
        return seconds
    }
    func keyID(for flag: String) throws(FlagError) -> String {
        let id = try value(for: flag)
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw FlagError(message: "\(flag) takes an access key ID of letters and digits.")
        }
        return id
    }
    var extra = DynamoDBStandInConfiguration.Account.extra
    var hasExtra = true
    while let flag = remaining.popFirst() {
        switch flag {
        case "--help", "-h":
            return nil
        case "--local":
            localURL = try value(for: flag)
        case "--identity":
            identityPath = try value(for: flag)
        case "--identity-password":
            identityPassword = try value(for: flag)
        case "--environment-file":
            environmentFile = try value(for: flag)
        case "--region":
            let region = try value(for: flag)
            settings.append { $0.region = region }
        case "--account":
            let id = try accountID(for: flag)
            settings.append { $0.account.id = id }
        case "--access-key-id":
            let id = try keyID(for: flag)
            settings.append { $0.account.accessKeyID = id }
        case "--secret-access-key":
            let secret = try value(for: flag)
            settings.append { $0.account.secretAccessKey = secret }
        case "--extra-account":
            extra.id = try accountID(for: flag)
        case "--extra-access-key-id":
            extra.accessKeyID = try keyID(for: flag)
        case "--extra-secret-access-key":
            extra.secretAccessKey = try value(for: flag)
        case "--no-extra-account":
            hasExtra = false
        case "--replica-regions":
            let regions = try value(for: flag).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            settings.append { $0.replicaRegions = regions }
        case "--endpoint-host":
            let host = try value(for: flag)
            settings.append { $0.endpointHosts.append(host) }
        case "--signature-window":
            guard let seconds = Double(try value(for: flag)), seconds > 0 else { throw FlagError(message: "--signature-window takes a number of seconds.") }
            settings.append { $0.signatureWindowSeconds = seconds }
        case "--strict-host":
            settings.append { $0.acceptsLoopbackHost = false }
        case "--dax":
            settings.append { $0.dax = true }
        case "--no-tls":
            settings.append { $0.runsTLS = false }
        case "--no-proxy":
            settings.append { $0.runsProxy = false }
        case "--proxy-user":
            let credentials = try value(for: flag)
            guard credentials.contains(":") else { throw FlagError(message: "--proxy-user takes user:password.") }
            settings.append { $0.proxyCredentials = credentials }
        case "--faults":
            let file = try value(for: flag)
            settings.append { $0.faultsFile = file }
        case "--seed":
            guard let seed = UInt64(try value(for: flag)) else { throw FlagError(message: "--seed takes a whole number, 0 or more.") }
            settings.append { $0.seed = seed }
        case "--enforce-capacity":
            settings.append { $0.enforcesCapacity = true }
        case "--backup-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.backupSeconds = seconds }
        case "--restore-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.restoreSeconds = seconds }
        case "--export-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.exportSeconds = seconds }
        case "--import-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.importSeconds = seconds }
        case "--pitr-lag":
            let seconds = try seconds(for: flag)
            settings.append { $0.pitrLagSeconds = seconds }
        case "--replica-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.replicaSeconds = seconds }
        case "--incremental-export-minimum":
            let seconds = try seconds(for: flag)
            settings.append { $0.incrementalExportMinimumSeconds = seconds }
        case "--create-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.createSeconds = seconds }
        case "--update-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.updateSeconds = seconds }
        case "--delete-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.deleteSeconds = seconds }
        case "--index-seconds":
            let seconds = try seconds(for: flag)
            settings.append { $0.indexSeconds = seconds }
        case "--item-count-refresh":
            let seconds = try seconds(for: flag)
            settings.append { $0.itemCountRefreshSeconds = seconds }
        default:
            throw FlagError(message: "“\(flag)” isn’t a flag the stand-in knows.")
        }
    }
    guard let localURL else { throw FlagError(message: "The stand-in needs --local, the DynamoDB local it plays DynamoDB over.") }
    var configuration = DynamoDBStandInConfiguration(localURL: localURL,
                                                     identity: identityPath.map { DynamoDBStandInConfiguration.Identity(pkcs12Path: $0, password: identityPassword) })
    configuration.extraAccount = hasExtra ? extra : nil
    configuration.useStatusTimings()
    for setting in settings {
        setting(&configuration)
    }
    return Options(configuration: configuration, environmentFile: environmentFile)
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
    FileHandle.standardError.write(Data(("dynamodb-standin: " + error.message + "\n\n" + usage + "\n").utf8))
    exit(2)
}

let watcher = SignalWatcher([SIGTERM, SIGINT, SIGUSR1, SIGUSR2])
let standIn: DynamoDBStandIn
do {
    standIn = try await DynamoDBStandIn.start(configuration: parsed.configuration)
    if let file = parsed.environmentFile {
        try Data(standIn.summary.environmentFile.utf8).write(to: URL(fileURLWithPath: file))
    }
} catch {
    FileHandle.standardError.write(Data("dynamodb-standin: \(error.localizedDescription)\n".utf8))
    exit(1)
}
print(standIn.summary.jsonLine)
fflush(stdout)
Task {
    for await event in standIn.events.stream {
        FileHandle.standardError.write(Data((event.jsonLine + "\n").utf8))
    }
}
for await number in watcher.signals {
    switch number {
    case SIGUSR1:
        await standIn.settle()
    case SIGUSR2:
        standIn.expireEverything()
    default:
        await standIn.stop()
        exit(0)
    }
}
