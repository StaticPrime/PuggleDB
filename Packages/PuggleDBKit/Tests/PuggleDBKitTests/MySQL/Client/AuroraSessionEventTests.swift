import Foundation
import Testing
import os
@testable import PuggleDBKit

/// What an Aurora session tells a window beyond each statement (`MySQLSession.setEventHandler`): later connections
/// waiting for a paused instance, and a failover's signs; Test Connection's wait for a wake-up; the read-only advice; a
/// reboot that fails over first. Against the scripted server and the AWS stub, no Docker.
@Suite("Aurora session events", .timeLimit(.minutes(1)))
struct AuroraSessionEventTests {
    /// The events a handler heard, in order.
    final class EventRecorder: Sendable {
        private let events = OSAllocatedUnfairLock<[MySQLSessionEvent]>(initialState: [])

        var handler: @Sendable (MySQLSessionEvent) -> Void {
            { [events] event in events.withLock { $0.append(event) } }
        }

        var all: [MySQLSessionEvent] { events.withLock { $0 } }

        var longestWait: Duration? {
            all.compactMap { event -> Duration? in
                if case .opening(_, .waitingForServer(let elapsed)) = event { elapsed } else { nil }
            }.max()
        }

        var failoverSigns: [Bool] {
            all.compactMap { event -> Bool? in
                if case .failoverSign(let readOnly) = event { readOnly } else { nil }
            }
        }
    }

    @Test("A later connection held while a paused instance wakes tells the handler how long it has waited, then that it’s open: catches a console’s first run sitting on “Connecting…” for a wake-up")
    func laterConnectionWaking() async throws {
        // The session's own connection greets at once; the later one waits for the wake.
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.greetingDelay = MySQLClientTestSupport.wakingGreetingDelay
            settings.greetingDelayStartsAfter = 1
        }
        defer { server.stop() }
        var profile = server.profile()
        profile.kind = .auroraMySQL
        profile.connectTimeoutSeconds = MySQLClientTestSupport.wakingConnectTimeoutSeconds
        let session = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: server.secrets)
        let recorder = EventRecorder()
        session.setEventHandler(recorder.handler)
        let connection = try await session.openConnection(database: nil)
        #expect((recorder.longestWait ?? .zero) >= .seconds(3))
        let opened = recorder.all.compactMap { event -> Int? in if case .opened(let id) = event { id } else { nil } }
        #expect(opened.count == 1)
        if case .opening(let id, _)? = recorder.all.first { #expect(opened.first == id) } else { Issue.record("no opening event first") }
        await connection.close()
        await session.disconnect()
    }

    @Test("A MySQL connection whose server says it’s Aurora waits for a later connection’s greeting while a paused instance wakes, and tells the handler so: catches a console’s connection cut off by the connect timeout because the connection’s kind is MySQL")
    func laterConnectionWakingWhenTheServerIsAurora() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.greetingDelay = MySQLClientTestSupport.wakingGreetingDelay
            settings.greetingDelayStartsAfter = 1
        }
        defer { server.stop() }
        var profile = server.profile()
        profile.connectTimeoutSeconds = MySQLClientTestSupport.wakingConnectTimeoutSeconds
        let session = try await MySQLConnector(appVersion: "9.9.9").connect(profile, secrets: server.secrets)
        let recorder = EventRecorder()
        session.setEventHandler(recorder.handler)
        let connection = try await session.openConnection(database: nil)
        #expect((recorder.longestWait ?? .zero) >= .seconds(3))
        await connection.close()
        await session.disconnect()
    }

    @Test("Losing the connections tells the handler it’s a failover’s sign, once the session notices: catches a window that never learns of a failover")
    func lostConnectionSign() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.respond = { _ in .text(["v"], [["1"]]) }
        }
        defer { server.stop() }
        let session = try await server.session { $0.kind = .auroraMySQL }
        let recorder = EventRecorder()
        session.setEventHandler(recorder.handler)
        _ = try await session.query("SELECT 1", in: "")
        server.dropConnections()
        _ = try? await session.query("SELECT 1", in: "")
        #expect(await MySQLClientTestSupport.eventually { recorder.failoverSigns.contains(false) })
        #expect(!recorder.failoverSigns.contains(true))
        await session.disconnect()
    }

    @Test("A write refused as read-only on the writer’s endpoint is a read-only failover sign, and its error says what to do: catches a stale writer’s refusal left unexplained")
    func readOnlySignAndAdvice() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.respond = { request in
                request.sql.hasPrefix("UPDATE")
                    ? .error(1290, "The MySQL server is running with the --read-only option so it cannot execute this statement")
                    : .text(["v"], [["1"]])
            }
        }
        defer { server.stop() }
        let session = try await server.session { profile in
            profile.kind = .auroraMySQL
            profile.aws = MySQLAWSSettings(endpoint: .writer)
        }
        let recorder = EventRecorder()
        session.setEventHandler(recorder.handler)
        var refusal: RelationalMessage?
        do {
            _ = try await session.execute("UPDATE t SET a = 1", in: "")
        } catch let error as RelationalStatementError {
            refusal = error.serverMessage
        }
        #expect(refusal?.number == 1290 && refusal?.hint == MySQLServerError.readOnlyAdvice)
        #expect(await MySQLClientTestSupport.eventually { recorder.failoverSigns == [true] })
        await session.disconnect()
    }

    @Test("A secure-file-priv refusal (also 1290) gets no read-only advice: catches the advice on a refusal that isn’t about read-only")
    func secureFilePrivHasNoAdvice() {
        let packet = MySQLErrorPacket(code: 1290, sqlState: "HY000", message: "The MySQL server is running with the --secure-file-priv option so it cannot execute this statement")
        #expect(MySQLRunOperation.explained(packet, allowsLocalFiles: true, isAurora: true).hint == nil)
        #expect(MySQLRunOperation.explained(packet, allowsLocalFiles: true, isAurora: false).hint == nil)
        let readOnly = MySQLErrorPacket(code: 1792, sqlState: "25006", message: "Cannot execute statement in a READ ONLY transaction.")
        #expect(MySQLRunOperation.explained(readOnly, allowsLocalFiles: true, isAurora: true).hint == MySQLServerError.readOnlyAdvice)
        let plain = MySQLRunOperation.explained(readOnly, allowsLocalFiles: true, isAurora: false).hint
        #expect(plain?.contains("read_only or super_read_only") == true && plain?.contains("Aurora") == false)
    }

    @Test("Test Connection says it’s waking the database up while a paused instance holds the greeting: catches a test that looks stuck for half a minute")
    func testConnectionWaking() async throws {
        let server = try await ScriptedMySQLServer.start { settings in
            settings.auroraVersion = "3.10.2"
            settings.greetingDelay = MySQLClientTestSupport.wakingGreetingDelay
        }
        defer { server.stop() }
        var profile = server.profile()
        profile.kind = .auroraMySQL
        profile.connectTimeoutSeconds = MySQLClientTestSupport.wakingConnectTimeoutSeconds
        let steps = MySQLStepRecorder()
        _ = try await MySQLConnector(appVersion: "9.9.9").test(profile, secrets: server.secrets, progress: steps.progress)
        let waking = steps.all.filter { $0.kind == .connecting && $0.outcome == .running && $0.detail.hasPrefix("Waking the database up (") }
        #expect(!waking.isEmpty)
        #expect(steps.last(.connecting)?.outcome == .succeeded)
    }

    @Test("A reboot with a failover asks Amazon RDS to fail over first, and one without doesn’t: catches the writer rebooted without handing its role over")
    func rebootWithFailover() async throws {
        let calls = try await AuroraTestSupport.withStub({ _ in
            AuroraFixtures.rds("RebootDBInstance", AuroraFixtures.instance("puggledb-test-instance-1", cluster: "puggledb-test", status: "rebooting"))
        }) { stub in
            _ = try await AuroraTestSupport.directory.rebootInstance("puggledb-test-instance-1", forcingFailover: true, region: "us-east-1",
                                                                     credentials: AuroraTestSupport.credentials)
            _ = try await AuroraTestSupport.directory.rebootInstance("puggledb-test-instance-1", region: "us-east-1", credentials: AuroraTestSupport.credentials)
            return stub.calls
        }
        #expect(calls.count == 2)
        #expect(calls.first?.form["ForceFailover"] == "true" && calls.first?.form["DBInstanceIdentifier"] == "puggledb-test-instance-1")
        #expect(calls.last?.form["ForceFailover"] == nil)
    }
}
