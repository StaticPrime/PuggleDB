import AuroraStandIn
import Foundation
import PuggleDBKit

// Runs the Aurora stand-in from flags or a JSON configuration file, prints one JSON line with its endpoints
// (`AuroraStandInEndpoints`), and runs until SIGTERM.

/// What `aurora-standin --help` prints.
let usage = """
    Usage: aurora-standin [--config <file.json>] [options]

    Plays Amazon Aurora MySQL clusters over local MySQL servers, with a fake AWS endpoint, for tests. Prints one JSON line
    with its endpoints, test keys and clusters ({"hostMap": {…}, "awsEndpoint": "…", "caPEM": "…", "accessKeyID": "…",
    "secretAccessKey": "…", "clusterIdentifiers": […]}) and runs until it’s sent SIGTERM.

      --config <file.json>        a whole configuration (AuroraStandInConfiguration as JSON); later flags change it
      --backend <host:port>       the MySQL server behind the clusters (127.0.0.1:13380)
      --admin-user <name>         its account with Aurora’s master-user privileges (admin)
      --admin-password <text>     that account’s password
      --iam-user <name>           the account IAM sign-ins are passed on as (puggledb_iam)
      --iam-password <text>       that account’s password
      --identity <file.p12>       the TLS identity, whose certificate names every endpoint
      --identity-password <text>  the identity’s password (puggledb)
      --cluster <name>            a built-in cluster to play: puggledb-test or puggledb-test-84 (more than once for both)
      --wake-up-delay <seconds>   how long a paused serverless instance takes to wake (2)
      --help                      shows this
    """

/// Why the flags can’t be used, in a sentence.
struct FlagError: Error {
    var message: String
}

/// The configuration the flags describe.
func configuration(from arguments: [String]) throws(FlagError) -> AuroraStandInConfiguration? {
    var configuration = AuroraStandInConfiguration(backend: .init(port: 13380, adminPassword: "", iamPassword: ""), identity: .init(pkcs12Path: ""))
    var clusters: [AuroraStandInConfiguration.Cluster] = []
    var remaining = arguments[...]
    func value(for flag: String) throws(FlagError) -> String {
        guard let value = remaining.popFirst() else { throw FlagError(message: "\(flag) needs a value.") }
        return value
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
            let address = try value(for: flag)
            guard let colon = address.lastIndex(of: ":"), let port = Int(address[address.index(after: colon)...]) else {
                throw FlagError(message: "--backend takes a host and port, like 127.0.0.1:13380.")
            }
            configuration.backend.host = String(address[..<colon])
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
        case "--wake-up-delay":
            guard let seconds = Double(try value(for: flag)), seconds >= 0 else { throw FlagError(message: "--wake-up-delay takes a number of seconds.") }
            configuration.wakeUpDelaySeconds = seconds
        default:
            throw FlagError(message: "“\(flag)” isn’t a flag the stand-in knows.")
        }
    }
    if !clusters.isEmpty { configuration.clusters = clusters }
    return configuration
}

do {
    guard try configuration(from: Array(CommandLine.arguments.dropFirst())) != nil else {
        print(usage)
        exit(0)
    }
    FileHandle.standardError.write(Data("aurora-standin: the stand-in isn’t built yet.\n".utf8))
    exit(1)
} catch {
    FileHandle.standardError.write(Data(("aurora-standin: " + error.message + "\n\n" + usage + "\n").utf8))
    exit(2)
}
