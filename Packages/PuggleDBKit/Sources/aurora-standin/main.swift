import AuroraStandIn
import Foundation
import PuggleDBKit

// Runs the Aurora stand-in from flags or a JSON configuration file, prints one JSON line with its endpoints
// (`AuroraStandInEndpoints`), writes what it sees to standard error as JSON lines, and runs until SIGTERM or SIGINT.
// SIGUSR1 pauses every cluster with serverless pauses.

/// What `aurora-standin --help` prints.
let usage = """
    Usage: aurora-standin [--config <file.json>] [options]

    Plays Amazon Aurora MySQL clusters over local MySQL servers, with a fake AWS endpoint, for tests. Prints one JSON line
    with its endpoints, test keys and clusters ({"hostMap": {…}, "awsEndpoint": "…", "caPEM": "…", "accessKeyID": "…",
    "secretAccessKey": "…", "clusterIdentifiers": […]}), writes its events to standard error as JSON lines, and runs until
    it’s sent SIGTERM or SIGINT. SIGUSR1 pauses every cluster with serverless pauses; FailoverDBCluster and
    RebootDBInstance on the fake AWS endpoint fail over and reboot.

      --config <file.json>          a whole configuration (AuroraStandInConfiguration as JSON); later flags change it
      --backend <host:port>         the MySQL server behind the clusters (127.0.0.1:13380)
      --admin-user <name>           its account with Aurora’s master-user privileges (admin)
      --admin-password <text>       that account’s password
      --iam-user <name>             the account IAM sign-ins are passed on as (puggledb_iam)
      --iam-password <text>         that account’s password
      --identity <file.p12>         the TLS identity, whose certificate names every endpoint
      --identity-password <text>    the identity’s password (puggledb)
      --cluster <name>              a built-in cluster to play: puggledb-test or puggledb-test-84 (more than once for both)
      --cluster-backend <name=host:port>
                                    another MySQL server for one cluster, with the same accounts
                                    (puggledb-test-84=127.0.0.1:13384)
      --wake-up-delay <seconds>     how long a paused serverless instance takes to wake (2)
      --seconds-until-auto-pause <n>
                                    how long a serverless cluster waits without connections before it pauses (300)
      --failover-refusal <seconds>  how long a failover or a reboot refuses connections (2)
      --stale-writer <seconds>      how long the writer endpoint still reaches the old writer after that (2)
      --rds-page-size <n>           the most records in a page of the fake RDS API (100)
      --help                        shows this
    """

/// Why the flags can’t be used, in a sentence.
struct FlagError: Error {
    var message: String
}

/// The configuration the flags describe; nil when they ask for help.
func configuration(from arguments: [String]) throws(FlagError) -> AuroraStandInConfiguration? {
    var configuration = AuroraStandInConfiguration(backend: .init(port: 13380, adminPassword: "", iamPassword: ""), identity: .init(pkcs12Path: ""))
    var clusters: [AuroraStandInConfiguration.Cluster] = []
    var clusterBackends: [(cluster: String, host: String, port: Int)] = []
    var autoPause: Int?
    var remaining = arguments[...]
    func value(for flag: String) throws(FlagError) -> String {
        guard let value = remaining.popFirst() else { throw FlagError(message: "\(flag) needs a value.") }
        return value
    }
    func hostAndPort(_ address: String, flag: String) throws(FlagError) -> (String, Int) {
        guard let colon = address.lastIndex(of: ":"), let port = Int(address[address.index(after: colon)...]), (1...65535).contains(port) else {
            throw FlagError(message: "\(flag) takes a host and port, like 127.0.0.1:13380.")
        }
        return (String(address[..<colon]), port)
    }
    func seconds(for flag: String) throws(FlagError) -> Double {
        guard let seconds = Double(try value(for: flag)), seconds >= 0 else { throw FlagError(message: "\(flag) takes a number of seconds.") }
        return seconds
    }
    while let flag = remaining.popFirst() {
        switch flag {
        case "--help", "-h":
            return nil
        case "--config":
            let path = try value(for: flag)
            do {
                configuration = try JSONDecoder().decode(AuroraStandInConfiguration.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            } catch {
                throw FlagError(message: "\(path) isn’t a configuration the stand-in can read: \(error.localizedDescription)")
            }
        case "--backend":
            let (host, port) = try hostAndPort(try value(for: flag), flag: flag)
            configuration.backend.host = host
            configuration.backend.port = port
        case "--admin-user": configuration.backend.adminUser = try value(for: flag)
        case "--admin-password": configuration.backend.adminPassword = try value(for: flag)
        case "--iam-user": configuration.backend.iamUser = try value(for: flag)
        case "--iam-password": configuration.backend.iamPassword = try value(for: flag)
        case "--identity": configuration.identity.pkcs12Path = try value(for: flag)
        case "--identity-password": configuration.identity.password = try value(for: flag)
        case "--cluster":
            switch try value(for: flag) {
            case "puggledb-test": clusters.append(.puggleDBTest)
            case "puggledb-test-84": clusters.append(.puggleDBTest84)
            case let name: throw FlagError(message: "“\(name)” isn’t a built-in cluster: use puggledb-test or puggledb-test-84.")
            }
        case "--cluster-backend":
            let text = try value(for: flag)
            guard let equals = text.firstIndex(of: "=") else {
                throw FlagError(message: "--cluster-backend takes a cluster and an address, like puggledb-test-84=127.0.0.1:13384.")
            }
            let (host, port) = try hostAndPort(String(text[text.index(after: equals)...]), flag: flag)
            clusterBackends.append((String(text[..<equals]), host, port))
        case "--wake-up-delay":
            configuration.wakeUpDelaySeconds = try seconds(for: flag)
        case "--seconds-until-auto-pause":
            guard let seconds = Int(try value(for: flag)), seconds >= 1 else {
                throw FlagError(message: "--seconds-until-auto-pause takes a whole number of seconds.")
            }
            autoPause = seconds
        case "--failover-refusal":
            configuration.failoverRefusalSeconds = try seconds(for: flag)
        case "--stale-writer":
            configuration.staleWriterSeconds = try seconds(for: flag)
        case "--rds-page-size":
            guard let size = Int(try value(for: flag)), size >= 1 else { throw FlagError(message: "--rds-page-size takes a number of records.") }
            configuration.rdsPageSize = size
        default:
            throw FlagError(message: "“\(flag)” isn’t a flag the stand-in knows.")
        }
    }
    if !clusters.isEmpty { configuration.clusters = clusters }
    for override in clusterBackends {
        guard let index = configuration.clusters.firstIndex(where: { $0.identifier == override.cluster }) else {
            throw FlagError(message: "--cluster-backend names \(override.cluster), which the stand-in doesn’t play.")
        }
        var backend = configuration.backend
        backend.host = override.host
        backend.port = override.port
        configuration.clusters[index].backend = backend
    }
    if let autoPause {
        for index in configuration.clusters.indices where configuration.clusters[index].pausesWhenIdle {
            configuration.clusters[index].serverless?.secondsUntilAutoPause = autoPause
        }
    }
    guard !configuration.identity.pkcs12Path.isEmpty else { throw FlagError(message: "The stand-in needs --identity (or an identity in --config).") }
    return configuration
}

/// One event as a JSON line.
func line(for event: AuroraStandInEvent) -> String {
    var fields: [String: Any]
    switch event {
    case .connected(let endpoint, let instance): fields = ["event": "connected", "endpoint": endpoint, "instance": instance]
    case .signedIn(let endpoint, let user, let usedIAM): fields = ["event": "signedIn", "endpoint": endpoint, "user": user, "usedIAM": usedIAM]
    case .signInRefused(let endpoint, let user, let reason): fields = ["event": "signInRefused", "endpoint": endpoint, "user": user, "reason": reason]
    case .awsRequest(let service, let action, let status): fields = ["event": "awsRequest", "service": service, "action": action, "status": status]
    case .failedOver(let cluster, let newWriter): fields = ["event": "failedOver", "cluster": cluster, "newWriter": newWriter]
    case .paused(let cluster): fields = ["event": "paused", "cluster": cluster]
    case .resumed(let cluster): fields = ["event": "resumed", "cluster": cluster]
    case .refused(let endpoint, let reason): fields = ["event": "refused", "endpoint": endpoint, "reason": reason]
    }
    let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    return String(decoding: data, as: UTF8.self)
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

let parsed: AuroraStandInConfiguration
do {
    guard let configuration = try configuration(from: Array(CommandLine.arguments.dropFirst())) else {
        print(usage)
        exit(0)
    }
    parsed = configuration
} catch {
    FileHandle.standardError.write(Data(("aurora-standin: " + error.message + "\n\n" + usage + "\n").utf8))
    exit(2)
}

let standIn = AuroraStandIn(configuration: parsed)
let watcher = SignalWatcher([SIGTERM, SIGINT, SIGUSR1])
do {
    let endpoints = try await standIn.start()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try encoder.encode(endpoints), as: UTF8.self))
    fflush(stdout)
} catch {
    FileHandle.standardError.write(Data("aurora-standin: \(error.localizedDescription)\n".utf8))
    exit(1)
}
Task {
    for await event in standIn.events {
        FileHandle.standardError.write(Data((line(for: event) + "\n").utf8))
    }
}
for await number in watcher.signals {
    guard number == SIGUSR1 else { break }
    for cluster in parsed.clusters where cluster.pausesWhenIdle {
        await standIn.pause(cluster: cluster.identifier)
    }
}
await standIn.stop()
exit(0)
