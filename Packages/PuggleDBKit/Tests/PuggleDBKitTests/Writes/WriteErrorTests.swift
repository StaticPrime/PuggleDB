import Testing
@testable import PuggleDBKit

/// The errors writes add to `DatabaseError`: readable, never claiming more than the app
/// knows, and redacted like every other message.
@Suite("Write errors")
struct WriteErrorTests {
    @Test("A read-only refusal says the connection is read-only: catches a refused write shown as a server failure")
    func readOnly() {
        #expect(DatabaseError.readOnly.errorDescription == "This connection is read-only. PuggleDB never writes to a read-only connection.")
        #expect(!DatabaseError.readOnly.isConnectionFailure)
    }

    @Test("An unknown outcome says some changes may have been made, and only a lost connection offers Retry: catches ⌘. offering Retry")
    func unknownOutcome() {
        let stopped = DatabaseError.writeStopped
        #expect(stopped.errorDescription?.contains("some changes may have been made") == true)
        #expect(!stopped.isConnectionFailure)

        let lost = DatabaseError.writeInterrupted(by: .connection(message: "The connection to db1:27017 was closed."))
        #expect(lost.errorDescription == "The connection to db1:27017 was closed. The write’s outcome is unknown, so some changes may have been made.")
        #expect(lost.isConnectionFailure)
    }

    @Test("A connection string in an unknown outcome's own message is redacted: catches a password in a write error")
    func redacted() {
        let unknown = DatabaseError.writeOutcomeUnknown(message: "mongodb://admin:hunter2@db1:27017 closed.", connectionLost: true)
        #expect(unknown.errorDescription?.contains("hunter2") == false)
        let lost = DatabaseError.writeInterrupted(by: .connection(message: "mongodb://admin:hunter2@db1:27017 closed."))
        #expect(lost.errorDescription?.contains("hunter2") == false)
    }

    @Test("An interrupted write's cause keeps its server code in the message: catches '(code 11602)' lost from the Retry banner")
    func serverCause() {
        let cause = DatabaseError.server(ServerError(code: 11602, codeName: "InterruptedDueToReplStateChange", message: "operation was interrupted"))
        let interrupted = DatabaseError.writeInterrupted(by: cause)
        #expect(interrupted.errorDescription?.contains("(code 11602, InterruptedDueToReplStateChange)") == true)
        #expect(!interrupted.isConnectionFailure)
    }
}
