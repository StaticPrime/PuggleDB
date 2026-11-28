import Foundation
import Testing
@testable import PuggleDBKit

/// Answers every host key question the same way, and records the questions.
final class RecordingHostKeyVerifier: SSHHostKeyVerifier {
    struct Question: Sendable {
        var key: SSHHostKey
        var host: String
        var port: Int
    }

    private let answer: Bool
    private let asked = LockedValue<[Question]>([])

    init(answer: Bool = true) {
        self.answer = answer
    }

    func verify(_ key: SSHHostKey, host: String, port: Int) async -> Bool {
        asked.withLock { $0.append(Question(key: key, host: host, port: port)) }
        return answer
    }

    var questions: [Question] { asked.value }
}

extension Live {
    /// A request for `uri` (MongoDB as the SSH server sees it) through the live SSH server, signing in with the
    /// password unless `keyFile` is given.
    static func sshRequest(
        _ uri: String,
        user: String? = nil,
        keyFile: Data? = nil,
        passphrase: String? = nil,
        configure: (inout ConnectionProfile) -> Void = { _ in }
    ) throws -> ConnectionRequest {
        let components = try ConnectionString.parse(uri)
        var secrets = ConnectionSecrets(password: components.password)
        secrets.sshPassword = sshPassword
        secrets.sshPrivateKey = keyFile
        secrets.sshPrivateKeyPassphrase = passphrase
        return try request(uri, secrets: secrets) { profile in
            profile.transport = .ssh
            profile.ssh = SSHSettings(host: sshHost ?? "", port: sshPort, username: user ?? sshUser ?? "", authMethod: keyFile == nil ? .password : .privateKey)
            profile.connectTimeoutMS = 10_000
            configure(&profile)
        }
    }

    static func sshConnector(verifier: any SSHHostKeyVerifier = RecordingHostKeyVerifier(), algorithms: SSHAlgorithmPreferences = SSHAlgorithmPreferences()) -> MongoClientConnector {
        var connector = MongoClientConnector(appVersion: "0.0.0-tests", sshHostKeys: verifier)
        connector.sshAlgorithms = algorithms
        return connector
    }
}
