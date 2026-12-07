import Foundation
import Testing
@testable import PuggleDBKit

/// The person at the Mac during a scripted sign-in: types passcodes in turn, waits as told, and has a browser that does
/// what the test says with each address it's sent to (`browse`). Records what PuggleDB asked, showed and kept.
final class SnowflakeFakePerson: SnowflakeSignInInteraction {
    private let passcodes: LockedValue<[String]>
    let browse: @Sendable (URL) async throws -> Void
    let problems = LockedValue<[String?]>([])
    let waits = LockedValue<[SnowflakeSignInWait?]>([])
    let opened = LockedValue<[URL]>([])
    /// Every `keep` call, "kind=token" or "kind=nil".
    let keeps = LockedValue<[String]>([])

    init(passcodes: [String] = [], browse: @escaping @Sendable (URL) async throws -> Void = { _ in }) {
        self.passcodes = LockedValue(passcodes)
        self.browse = browse
    }

    func passcode(for context: SnowflakeSignInContext, problem: String?) async throws -> String {
        problems.withLock { $0.append(problem) }
        return passcodes.withLock { $0.isEmpty ? "" : $0.removeFirst() }
    }

    func signInWaiting(_ wait: SnowflakeSignInWait?, for context: SnowflakeSignInContext) async {
        waits.withLock { $0.append(wait) }
    }

    func openInBrowser(_ url: URL, for context: SnowflakeSignInContext) async throws {
        opened.withLock { $0.append(url) }
        let browse = browse
        // The browser goes on by itself while the sign-in waits for it.
        Task { try? await browse(url) }
    }

    func keep(_ token: String?, as kind: SecretKind, for context: SnowflakeSignInContext) async {
        keeps.withLock { $0.append("\(kind.rawValue)=\(token ?? "nil")") }
    }
}

/// A browser's requests to PuggleDB's listener on 127.0.0.1, as a browser sends them.
enum SnowflakeFakeBrowser {
    struct Answer: Sendable {
        var status: Int
        var headers: [String: String]
        var body: String
    }

    /// Sends a request and returns the answer. `headers` go as given (Origin, Content-Type…).
    static func send(_ method: String, _ url: URL, headers: [String: String] = [:], body: String? = nil) async throws -> Answer {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body.map { Data($0.utf8) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        var answerHeaders: [String: String] = [:]
        for (name, value) in http.allHeaderFields { answerHeaders[String(describing: name).lowercased()] = String(describing: value) }
        return Answer(status: http.statusCode, headers: answerHeaders, body: String(decoding: data, as: UTF8.self))
    }

    /// A query item of an address.
    static func item(_ name: String, of url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }
}
