import Foundation
import os
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

// Shared by the Aurora stand-in’s suites.

/// Values gathered from callbacks, in order.
final class StandInRecorder<Value: Sendable>: Sendable {
    private let storage = OSAllocatedUnfairLock<[Value]>(initialState: [])

    init() {}

    func append(_ value: Value) {
        storage.withLock { $0.append(value) }
    }

    var values: [Value] { storage.withLock { $0 } }
}

/// The time a stand-in goes by when a test moves it itself (`StandInHarness.with(clock:)`): it starts at the Mac's clock
/// and stands still until `advance(by:)`.
final class StandInTestClock: Sendable {
    private let moment = OSAllocatedUnfairLock(initialState: Date())

    init() {}

    /// The time now, for the stand-in.
    var now: @Sendable () -> Date {
        { [moment] in moment.withLock { $0 } }
    }

    /// Moves the time on by `seconds`.
    func advance(by seconds: TimeInterval) {
        moment.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

/// A stand-in started in the test’s process in front of a scripted MySQL server (or a live one), with clients that
/// check its TLS against its CA and the endpoint’s name.
struct StandInHarness: Sendable {
    let standIn: AuroraStandIn
    let endpoints: AuroraStandInEndpoints
    let configuration: AuroraStandInConfiguration
    /// The scripted server behind it, when there is one.
    let backend: StandInScriptedBackend?

    /// Runs `body` with a stand-in for `clusters` in front of a scripted server, and stops both afterwards. With `clock`,
    /// the stand-in's failovers, reboots and pauses go by the test's own time.
    static func with(clusters: [AuroraStandInConfiguration.Cluster] = [.puggleDBTest],
                     backend settings: (inout StandInScriptedBackend.Settings) -> Void = { _ in },
                     _ configure: (inout AuroraStandInConfiguration) -> Void = { _ in }, clock: StandInTestClock? = nil,
                     _ body: (StandInHarness) async throws -> Void) async throws {
        let backend = try await StandInScriptedBackend.start(settings)
        defer { backend.stop() }
        var configuration = AuroraStandInConfiguration(backend: backend.backend, identity: .init(pkcs12Path: try AuroraStandInTestIdentity.file()),
                                                       clusters: clusters, wakeUpDelaySeconds: 0.5, failoverRefusalSeconds: 1)
        configure(&configuration)
        try await run(configuration: configuration, backend: backend, clock: clock, body)
    }

    /// Runs `body` with a stand-in for `configuration`, and stops it afterwards.
    static func run(configuration: AuroraStandInConfiguration, backend: StandInScriptedBackend? = nil, clock: StandInTestClock? = nil,
                    _ body: (StandInHarness) async throws -> Void) async throws {
        let standIn = clock.map { AuroraStandIn(configuration: configuration, now: $0.now) } ?? AuroraStandIn(configuration: configuration)
        let endpoints = try await standIn.start()
        let harness = StandInHarness(standIn: standIn, endpoints: endpoints, configuration: configuration, backend: backend)
        do {
            try await body(harness)
        } catch {
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }

    /// A connection to one of the stand-in’s endpoints, its greeting read; with `tls`, TLS checked against the stand-in’s
    /// CA for the endpoint’s name (sent as SNI too).
    func client(_ endpoint: String, tls: Bool = true) async throws -> StandInMySQLClient {
        let port = try #require(endpoints.hostMap[endpoint], "The stand-in has no port for \(endpoint).")
        let verification = StandInFraming.Verification.anchors(StandInCertificates(pem: endpoints.caPEM).certificates, serverName: endpoint)
        return try await StandInMySQLClient.open(host: "127.0.0.1", port: port, tls: tls ? verification : nil)
    }

    /// A client signed in to an endpoint (as the master user unless told otherwise).
    func signedIn(_ endpoint: String, user: String = "admin", password: String? = nil, database: String? = nil, tls: Bool = true,
                  plugin: String? = nil) async throws -> StandInMySQLClient {
        let client = try await self.client(endpoint, tls: tls)
        do {
            var request = StandInMySQLClient.SignIn(user: user, password: password ?? configuration.backend.adminPassword, database: database, plugin: plugin)
            request.capabilities.insert(.deprecateEOF)
            try await client.signInOrThrow(request)
            return client
        } catch {
            client.close()
            throw error
        }
    }

    /// An IAM token for an endpoint, made with the stand-in’s test keys (or `credentials`) for `port`.
    func token(for endpoint: String, user: String = "jane_iam", port: Int = 3306, credentials: AWSCredentials? = nil, date: Date = Date()) -> String {
        RDSAuthToken.make(host: endpoint, port: port, user: user, region: configuration.region, credentials: credentials ?? configuration.credentials, date: date)
    }

    /// Waits up to `seconds` for an event, and says whether it came.
    func waitFor(seconds: Double = 5, _ predicate: (AuroraStandInEvent) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if standIn.recordedEvents.contains(where: predicate) { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return standIn.recordedEvents.contains(where: predicate)
    }
}

/// An XML document read into elements, for checking the fake AWS endpoint’s replies by element name.
final class StandInXMLElement: @unchecked Sendable {
    let name: String
    var text = ""
    var children: [StandInXMLElement] = []

    init(name: String) {
        self.name = name
    }

    /// Reads a document; nil when it isn’t XML.
    static func parse(_ text: String) -> StandInXMLElement? {
        let reader = Reader()
        let parser = XMLParser(data: Data(text.utf8))
        parser.delegate = reader
        guard parser.parse() else { return nil }
        return reader.root
    }

    /// The first element below with each name in turn: `first("DBClusters", "DBCluster", "Status")`.
    func first(_ path: String...) -> StandInXMLElement? {
        var current: StandInXMLElement? = self
        for name in path {
            current = current?.descendants.first { $0.name == name }
        }
        return current
    }

    /// The text of the first element below with each name in turn.
    func text(_ path: String...) -> String? {
        var current: StandInXMLElement? = self
        for name in path {
            current = current?.descendants.first { $0.name == name }
        }
        return current?.text
    }

    /// The direct children with a name.
    func all(_ name: String) -> [StandInXMLElement] {
        children.filter { $0.name == name }
    }

    /// Every element below, depth first.
    var descendants: [StandInXMLElement] {
        children.flatMap { [$0] + $0.descendants }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var root: StandInXMLElement?
        var stack: [StandInXMLElement] = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            let element = StandInXMLElement(name: elementName)
            stack.last?.children.append(element)
            if root == nil { root = element }
            stack.append(element)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            stack.removeLast()
        }
    }
}
