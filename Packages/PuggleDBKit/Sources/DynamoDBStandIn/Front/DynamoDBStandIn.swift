import AuroraStandIn
import Foundation
import Network
import RedshiftStandIn
import Security

/// A local DynamoDB stand-in: a front on a free port of 127.0.0.1 that plays Amazon DynamoDB's edge over DynamoDB local
/// (`DynamoDBStandInFront`), for the made-up accounts its configuration names. `dynamodb-standin` runs one for
/// a live run (the README's Tests); tests may start one in their own process over the run's DynamoDB local.
public final class DynamoDBStandIn: Sendable {
    public let configuration: DynamoDBStandInConfiguration
    /// Where everything listens, and the test keys: what `dynamodb-standin` prints.
    public let summary: DynamoDBStandInSummary
    /// What the stand-in saw.
    public let events: DynamoDBStandInEvents
    let front: DynamoDBStandInFront
    private let server: StandInHTTPServer
    /// The TLS listener and the HTTPS proxy in front of it, when they run.
    private let tlsServer: StandInHTTPServer?
    private let proxy: DynamoDBStandInProxy?
    private let sideFronts: [any DynamoDBStandInSideFront]

    private init(configuration: DynamoDBStandInConfiguration, summary: DynamoDBStandInSummary, events: DynamoDBStandInEvents,
                 front: DynamoDBStandInFront, server: StandInHTTPServer, tlsServer: StandInHTTPServer?, proxy: DynamoDBStandInProxy?,
                 sideFronts: [any DynamoDBStandInSideFront]) {
        self.configuration = configuration
        self.summary = summary
        self.events = events
        self.front = front
        self.server = server
        self.tlsServer = tlsServer
        self.proxy = proxy
        self.sideFronts = sideFronts
    }

    /// The front's plain listener: "http://127.0.0.1:P".
    public var awsURL: String { summary.awsURL }

    /// Starts a stand-in for `configuration`: waits until DynamoDB local answers (at most `localTimeout`), then opens the
    /// front's listener, with an identity its TLS listener and the HTTPS proxy in front of that, and, with `dax`, the DAX
    /// front. Throws a sentence when DynamoDB local doesn't answer, the identity can't be read or a listener can't open.
    public static func start(configuration: DynamoDBStandInConfiguration, localTimeout: Duration = .seconds(30)) async throws -> DynamoDBStandIn {
        guard let localURL = URL(string: configuration.localURL), localURL.scheme == "http", localURL.host != nil else {
            throw DynamoDBStandInStartError(message: "“\(configuration.localURL)” isn't DynamoDB local's address, like http://127.0.0.1:8000.")
        }
        let events = DynamoDBStandInEvents()
        let link = DynamoDBStandInLocalLink(baseURL: localURL, events: events)
        do {
            try await link.waitUntilReady(timeout: localTimeout)
        } catch {
            link.close()
            throw DynamoDBStandInStartError(message: "DynamoDB local at \(configuration.localURL) didn't answer: \(error.reason).")
        }
        let objectStore = RedshiftStandInS3Store(admitsEveryRole: true)
        let identity: DynamoDBStandInIdentity
        do {
            identity = try await DynamoDBStandInIdentity.start(configuration: configuration, objectStore: objectStore)
        } catch {
            link.close()
            throw DynamoDBStandInStartError(message: "The sign-in services couldn't start: \(error.localizedDescription)")
        }
        let front = DynamoDBStandInFront(configuration: configuration, link: link, events: events, objectStore: objectStore, identity: identity)
        if let file = configuration.faultsFile {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: file))
                front.faults.replace(try DynamoDBStandInFaultRule.rules(from: data))
            } catch let error as DynamoDBStandInFaultRule.ReadError {
                identity.stop()
                link.close()
                throw DynamoDBStandInStartError(message: "The fault rules in \(file) can't be used. \(error.description)")
            } catch {
                identity.stop()
                link.close()
                throw DynamoDBStandInStartError(message: "The fault rules in \(file) can't be read: \(error.localizedDescription)")
            }
        }
        let server: StandInHTTPServer
        do {
            server = try await StandInHTTPServer.start(label: "dynamodb-standin") { request in
                await front.answer(request)
            }
        } catch {
            identity.stop()
            link.close()
            throw DynamoDBStandInStartError(message: "The stand-in's listener couldn't open: \(error.localizedDescription)")
        }
        var summary = DynamoDBStandInSummary(configuration: configuration, awsURL: "http://127.0.0.1:\(server.port)", localURL: configuration.localURL)
        summary.controlURL = summary.awsURL + String(DynamoDBStandInFront.controlPrefix.dropLast())
        summary.controlToken = front.controlToken
        identity.describe(into: &summary)
        var tlsServer: StandInHTTPServer?
        var proxy: DynamoDBStandInProxy?
        func stopAll() {
            proxy?.stop()
            tlsServer?.stop()
            server.stop()
            identity.stop()
            link.close()
        }
        if let settings = configuration.identity, configuration.runsTLS {
            do {
                let tls = try StandInIdentity.load(pkcs12Path: settings.pkcs12Path, password: settings.password)
                let started = try await StandInHTTPServer.start(label: "dynamodb-standin.tls", tls: serverTLS(tls.identity)) { request in
                    await front.answer(request)
                }
                tlsServer = started
                summary.tlsAddress = "127.0.0.1:\(started.port)"
                if !tls.caPEM.isEmpty { summary.caPEM = tls.caPEM }
                if configuration.runsProxy {
                    let running = try await DynamoDBStandInProxy.start(targetPort: started.port, credentials: configuration.proxyCredentials,
                                                                       endpointHosts: configuration.endpointHosts, events: events)
                    proxy = running
                    summary.proxyAddress = "127.0.0.1:\(running.port)"
                    summary.proxyCredentials = configuration.proxyCredentials
                }
            } catch {
                stopAll()
                throw DynamoDBStandInStartError(message: "The TLS listener couldn't start: \(error.localizedDescription)")
            }
        }
        var sideFronts: [any DynamoDBStandInSideFront] = []
        if configuration.dax {
            do {
                for start in daxFronts {
                    let dax = try await start(front)
                    sideFronts.append(dax)
                    if summary.daxEndpoint.isEmpty { summary.daxEndpoint = dax.endpoint }
                }
            } catch {
                for side in sideFronts { await side.stop() }
                stopAll()
                throw DynamoDBStandInStartError(message: "The DAX front couldn't start: \(error.localizedDescription)")
            }
        }
        return DynamoDBStandIn(configuration: configuration, summary: summary, events: events, front: front, server: server, tlsServer: tlsServer,
                               proxy: proxy, sideFronts: sideFronts)
    }

    /// The TLS listener's TLS: 1.2 or later, showing `identity`, offering HTTP/1.1 only.
    private static func serverTLS(_ identity: SecIdentity) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
        if let secIdentity = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(security, secIdentity)
        }
        return options
    }

    /// Moves every timed change on to now, as SIGUSR1 and the control endpoint's settle ask.
    public func settle() async {
        await front.settle()
    }

    /// Ends every temporary key, IAM Identity Center token, OpenID Connect token and SAML assertion given out so far, as
    /// SIGUSR2 and the control endpoint's expire ask: requests signed with them are refused as expired from then on.
    public func expireEverything() {
        front.identity.expireEverything()
    }

    /// Stops every listener and ends the event stream.
    public func stop() async {
        for side in sideFronts { await side.stop() }
        proxy?.stop()
        tlsServer?.stop()
        server.stop()
        front.identity.stop()
        front.link.close()
        events.finish()
    }
}

/// Why a stand-in couldn't start, in a sentence.
public struct DynamoDBStandInStartError: Error, LocalizedError, Sendable {
    public var message: String

    public var errorDescription: String? { message }
}

// MARK: The DAX seam

/// A front beside the HTTP one that runs as long as the stand-in does: the DAX area's DAX front.
package protocol DynamoDBStandInSideFront: Sendable {
    /// Where it listens, as the summary's `daxEndpoint` and `PUGGLEDB_LIVE_DYNAMODB_DAX` give it: "dax://127.0.0.1:P".
    var endpoint: String { get }
    /// Stops listening and closes its connections.
    func stop() async
}

extension DynamoDBStandIn {
    /// The DAX front's start-up, which the DAX area fills in from `Sources/DynamoDBStandIn/DAX/` with one line. Each gets
    /// the front (DynamoDB local through `front.local(…)` and `front.link`, the events, the configuration) and starts
    /// listening when the stand-in runs with `--dax`. Empty until then, so `daxEndpoint` stays empty. The DAX
    /// management API (`AmazonDAXV3`, signing name `dax`) goes in `DynamoDBStandInRouter.services["dax"]`.
    package static let daxFronts: [@Sendable (DynamoDBStandInFront) async throws -> any DynamoDBStandInSideFront] = [DynamoDBStandInDAX.start]
}
