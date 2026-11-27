import Testing
@testable import PuggleDBKit

/// Database errors as the ports report them: readable, quoting the server with its code, and
/// never showing credentials.
@Suite("Database errors")
struct DatabaseErrorTests {
    private static let timeout = ServerError(code: 50, codeName: "MaxTimeMSExpired", message: "operation exceeded time limit")

    @Test("MaxTimeMSExpired (code 50) is a timeout, so the pager says \"of many\": catches a timed-out count shown as a failure")
    func timeout() {
        #expect(DatabaseError.server(Self.timeout).isTimeout)
        #expect(!DatabaseError.server(ServerError(code: 11600, codeName: "InterruptedAtShutdown", message: "shutting down")).isTimeout)
        #expect(!DatabaseError.server(ServerError(code: nil, codeName: nil, message: "no code")).isTimeout)
        #expect(!DatabaseError.connection(message: "timed out").isTimeout)
    }

    @Test("Only a lost connection is a connection failure, which shows Couldn’t Connect with Retry: catches Retry on a bad query")
    func connectionFailure() {
        #expect(DatabaseError.connection(message: "connection reset").isConnectionFailure)
        #expect(!DatabaseError.server(Self.timeout).isConnectionFailure)
        #expect(!DatabaseError.configuration(message: "bad CA certificate").isConnectionFailure)
        #expect(!DatabaseError.invalidReply(InvalidReplyError(field: "cursor")).isConnectionFailure)
    }

    @Test("The server code is available only for server errors: catches \"(code nil)\" in the Query Failed view")
    func serverCode() {
        #expect(DatabaseError.server(Self.timeout).serverCode == 50)
        #expect(DatabaseError.connection(message: "x").serverCode == nil)
    }

    @Test("A server error reads as the server's message, code and name: catches a Query Failed view without the code")
    func serverMessage() {
        let error = DatabaseError.server(ServerError(code: 2, codeName: "BadValue", message: "unknown operator: $regx"))
        #expect(error.errorDescription == "unknown operator: $regx (code 2, BadValue)")
    }

    @Test("A URI with credentials in any error's message is redacted: catches a server echoing the password into the UI or a log",
          arguments: [
              DatabaseError.server(
                  ServerError(code: 18, codeName: "AuthenticationFailed", message: "Auth failed for mongodb://alice:zebra@db.example.com/admin")
              ),
              DatabaseError.connection(message: "Couldn’t reach mongodb://alice:zebra@db.example.com:27017 (connection refused)"),
              DatabaseError.configuration(message: "SRV lookup failed for mongodb+srv://alice:zebra@cluster0.example.net"),
          ])
    func redactsCredentials(_ error: DatabaseError) throws {
        let description = try #require(error.errorDescription)
        #expect(!description.contains("zebra"))
        #expect(description.contains("alice:****@"))
        #expect(error.localizedDescription == description)
    }

    @Test("The redacted server message keeps the code: catches redaction swallowing \"(code 18, AuthenticationFailed)\"")
    func redactionKeepsCode() {
        let error = DatabaseError.server(ServerError(code: 18, codeName: "AuthenticationFailed", message: "Auth failed for mongodb://alice:zebra@h/db"))
        #expect(error.errorDescription == "Auth failed for mongodb://alice:****@h/db (code 18, AuthenticationFailed)")
    }
}
