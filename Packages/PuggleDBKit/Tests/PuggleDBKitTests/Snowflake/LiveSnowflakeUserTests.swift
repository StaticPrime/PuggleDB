import Foundation
import Testing
@testable import PuggleDBKit

/// Users against the local Snowflake stand-in: SHOW USERS read as the Users list reads it, with a user the draft made.
/// (The stand-in has no SHOW ROLES or SHOW GRANTS, so roles and grants are tested against canned replies only.)
@Suite("Live: Snowflake users", .enabled(if: SnowflakeLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct LiveSnowflakeUserTests {
    @Test("SHOW USERS, read a page at a time, lists a user CREATE USER made, by its name")
    func users() async throws {
        let session = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        do {
            // The stand-in takes CREATE USER with no properties only: a draft with no type writes that.
            var draft = SnowflakeUserDraft()
            draft.name = "LIVE_SF_JANE"
            draft.type = nil
            let create = SnowflakeUserSQL.create(draft)
            #expect(create.statements == ["CREATE USER LIVE_SF_JANE"])
            let connection = try await session.openSnowflakeConnection(to: "")
            let events = try await SnowflakeLive.events(connection, create.statements[0])
            await connection.close()
            #expect(SnowflakeLive.errors(events).isEmpty, "\(SnowflakeLive.errors(events).map(\.message))")

            let users = try await SnowflakeUserCatalog.users(session: session)
            let jane = try #require(users.first { $0.name == "LIVE_SF_JANE" })
            #expect(!jane.isDisabled && !jane.isLocked && !jane.isExpired)
            #expect(users.map(\.name) == users.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }
}
