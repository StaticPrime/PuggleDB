#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// Drop Role's confirmation, for a made-up role whose name has `e` and U+0301 beside another role whose name has é as one
/// scalar (`é`, and `e` with U+0301, are two names to PostgreSQL): typing the other role's name doesn't confirm dropping
/// this one, and retyping it as this role's own, only in how the accent is written, is a change the Drop Role button
/// sees at once; choosing the other of two heirs whose names differ that way is a change the statements it shows see.
/// On the main self-test's sample PostgreSQL connection, without dropping anything. Check names start with
/// "postgresql roles: ".
extension SelfTest {
    static func checkPostgresDropRoleTypedName(connection: PostgresOpenConnection) async {
        _ = await waitFor(10) { connection.session != nil }
        guard let session = connection.session else {
            check("the PostgreSQL connection is connected for Drop Role's typed name", false)
            return
        }
        let name = writtenTwoWays("puggledb_t_dropped")
        let model = PostgresRolesModel(connection: connection, session: session)
        withExtendedLifetime(model) {
            let state = PostgresRoleDropState(model: model, role: PGRole(name: name.decomposed, canLogin: true))
            let typed = Bindable(state).typedName
            typed.wrappedValue = name.composed
            let confirmedByOther = state.canDrop
            let seen = isSeen({ _ = state.canDrop }) { typed.wrappedValue = name.decomposed }
            check("postgresql roles: Drop Role isn't confirmed by the name of another role that differs from it only in how an accent is written, and "
                  + "retyping it as the role's own is a change the Drop Role button sees at once",
                  !confirmedByOther && seen && state.canDrop && droppedBytes(state.typedName) == droppedBytes(name.decomposed),
                  "confirmed by the other's name \(confirmedByOther); seen \(seen); confirmed by its own \(state.canDrop)")

            let heir = writtenTwoWays("puggledb_t_heir")
            state.owned = .reassign
            let picked = Bindable(state).heir.scalarName
            picked.wrappedValue = ScalarName(heir.composed)
            let heirSeen = isSeen({ _ = state.preview }) { picked.wrappedValue = ScalarName(heir.decomposed) }
            let reassign = "REASSIGN OWNED BY \(PostgresSQL.quoteIdentifier(name.decomposed)) TO \(PostgresSQL.quoteIdentifier(heir.decomposed));"
            check("postgresql roles: choosing the other of two heirs whose names differ only in how an accent is written is a change Drop Role's "
                  + "statements see at once, and they give what it owns to the one chosen, as its name is written",
                  heirSeen && droppedBytes(state.heir) == droppedBytes(heir.decomposed) && Data(state.preview.utf8).range(of: Data(reassign.utf8)) != nil,
                  "seen \(heirSeen); \(state.preview)")
        }
    }

    /// A name's UTF-8 bytes, to tell apart two names that `==` takes for one.
    private static func droppedBytes(_ name: String) -> [UInt8] { Array(name.utf8) }
}
#endif
