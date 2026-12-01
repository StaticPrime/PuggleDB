import Foundation
import Testing
@testable import PuggleDBKit

/// The SQL Server Browser: its datagrams against MC-SQLR, and named instances found through a fake Browser, remembered,
/// and asked again when the remembered port goes stale.
@Suite("SQL Server Browser", .timeLimit(.minutes(1)))
struct TDSBrowserTests {
    @Test("CLNT_UCAST_INST is 0x04, the instance’s name and a NUL: catches a request the Browser ignores")
    func request() {
        #expect(TDSBrowser.request(instance: "SQLEXPRESS") == [0x04, 0x53, 0x51, 0x4C, 0x45, 0x58, 0x50, 0x52, 0x45, 0x53, 0x53, 0x00])
    }

    @Test("SVR_RESP is read as MC-SQLR 4.2 shows it, and several instances are told apart: catches a port read from the wrong field")
    func responses() throws {
        let text = "ServerName;ILSUNG1;InstanceName;YUKONSTD;IsClustered;No;Version;9.00.1399.06;tcp;57137;;"
        #expect(text.utf8.count == 0x58)
        let instances = try TDSBrowser.parse([0x05, 0x58, 0x00] + Array(text.utf8))
        #expect(instances == [TDSBrowser.Instance(serverName: "ILSUNG1", instanceName: "YUKONSTD", version: "9.00.1399.06", tcpPort: 57137)])
        let two = "ServerName;BOX;InstanceName;MSSQLSERVER;IsClustered;No;Version;16.0.1000.6;tcp;1433;;"
            + "ServerName;BOX;InstanceName;Pugs;IsClustered;No;Version;16.0.1000.6;np;\\\\BOX\\pipe\\MSSQL$PUGS\\sql\\query;;"
        let parsed = try TDSBrowser.parse([0x05, UInt8(two.utf8.count & 0xFF), UInt8(two.utf8.count >> 8)] + Array(two.utf8))
        #expect(parsed.map(\.instanceName) == ["MSSQLSERVER", "Pugs"] && parsed.map(\.tcpPort) == [1433, nil])
        #expect(throws: TDSProtocolError.self) { try TDSBrowser.parse([0x05, 0x10, 0x00] + Array("short".utf8)) }
        #expect(throws: TDSProtocolError.self) { try TDSBrowser.parse([0x04, 0x00, 0x00]) }
    }

    @Test("A named instance’s port comes from the Browser, whatever the name’s case, and an unknown instance gets a sentence: catches a lookup that waits forever or takes another instance’s port")
    func lookup() async throws {
        let browser = try await FakeSQLServerBrowser.start(instances: ["PUGS": 50123])
        defer { browser.stop() }
        let port = try await TDSBrowser.port(of: "pugs", host: "127.0.0.1", browserPort: browser.port, parallel: false, answerTimeout: Duration.milliseconds(500))
        #expect(port == 50123 && browser.questions == ["pugs"])
        do {
            _ = try await TDSBrowser.port(of: "CATS", host: "127.0.0.1", browserPort: browser.port, parallel: true, answerTimeout: Duration.milliseconds(200))
            Issue.record("An unknown instance was found.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("didn’t answer for the instance CATS") == true)
            #expect(error.errorDescription?.contains("Enter the instance’s port instead") == true)
        }
    }

    @Test("A profile with a named instance and no port connects through the Browser’s port, says so in Test Connection, names the instance in PRELOGIN, and later connections reuse the port: catches a named instance refused or asked about every time")
    func connectsToNamedInstance() async throws {
        let server = try await ScriptedTDSServer.start { $0.instanceName = "PUGS" }
        defer { server.stop() }
        let browser = try await FakeSQLServerBrowser.start(instances: ["PUGS": Int(server.port)])
        defer { browser.stop() }
        var connector = SQLServerConnector.scriptedSignIn()
        connector.services.browserPort = browser.port
        connector.services.browserAnswerTimeout = .milliseconds(500)
        let host = "127.0.0.1"
        TDSInstancePorts.forget(host: host, instance: "PUGS")
        let profile = server.profile { $0.port = nil; $0.instanceName = "PUGS" }
        let steps = ClientStepLog()
        _ = try await connector.test(profile, secrets: server.secrets) { steps.record($0) }
        #expect(steps.outcome(.resolving)?.outcome == .succeeded && steps.outcome(.resolving)?.detail == "The instance PUGS listens on port \(server.port).")
        #expect(server.events.contains(.preloginInstance("PUGS")))
        #expect(server.logins.last?.serverName == "127.0.0.1\\PUGS")
        let session = try await connector.connect(profile, secrets: server.secrets)
        await session.disconnect()
        #expect(browser.questions == ["PUGS"])
        TDSInstancePorts.forget(host: host, instance: "PUGS")
    }

    @Test("A remembered port that no longer works is forgotten, the Browser is asked again, and the connection goes to the new port: catches a named instance that can’t be reached after it restarts on another port")
    func staleRememberedPort() async throws {
        let server = try await ScriptedTDSServer.start { $0.instanceName = "STALE" }
        defer { server.stop() }
        let browser = try await FakeSQLServerBrowser.start(instances: ["STALE": Int(server.port)])
        defer { browser.stop() }
        // Another scripted server answers on the remembered port, but it isn't the instance.
        let other = try await ScriptedTDSServer.start { $0.instanceName = "OTHER" }
        defer { other.stop() }
        var connector = SQLServerConnector.scriptedSignIn()
        connector.services.browserPort = browser.port
        connector.services.browserAnswerTimeout = .milliseconds(500)
        TDSInstancePorts.remember(Int(other.port), host: "127.0.0.1", instance: "STALE")
        let session = try await connector.connect(server.profile { $0.port = nil; $0.instanceName = "STALE" }, secrets: server.secrets)
        await session.disconnect()
        #expect(other.events.contains(.preloginInstance("STALE")) && other.logins.isEmpty)
        #expect(browser.questions == ["STALE"] && server.logins.count >= 1)
        #expect(TDSInstancePorts.port(host: "127.0.0.1", instance: "STALE") == Int(server.port))
        TDSInstancePorts.forget(host: "127.0.0.1", instance: "STALE")
    }

    @Test("A named instance without a port can’t go through an SSH tunnel or a proxy, and says to enter the port: catches a Browser question sent where it can’t arrive")
    func namedInstanceThroughProxy() async throws {
        var profile = SQLServerProfile(host: "db.example.com", instanceName: "PUGS", authentication: .sqlLogin(user: "sa"))
        profile.proxy = ProxySettings(kind: .socks5, host: "proxy.example.com", port: 1080)
        do {
            _ = try SQLServerConnector.scripted().makeFactory(profile, secrets: ConnectionSecrets(password: "x"), tunnel: nil)
            Issue.record("A named instance went through a proxy.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("can’t ask the SQL Server Browser which port the instance PUGS listens on") == true)
        }
    }
}
