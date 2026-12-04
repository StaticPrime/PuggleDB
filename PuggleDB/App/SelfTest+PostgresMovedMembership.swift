#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// Edit Role's groups, for a role moved from a group to another whose name differs from it only in how an accent is
/// written (`é` as one scalar, and `e` with U+0301), which are two roles to PostgreSQL: the move is a change the sheet
/// sees at once, made with its chips and its group picker or set through a binding, and its statements take the role
/// out of the one group and put it in the other, each as its name is written. A made-up role, on the main self-test's
/// sample PostgreSQL connection, never saved. Check names start with "postgresql roles: ".
extension SelfTest {
    static func checkPostgresMovedMembership(connection: PostgresOpenConnection) {
        guard let session = connection.session else {
            check("the PostgreSQL connection is connected for Edit Role's groups", false)
            return
        }
        let group = writtenTwoWays("puggledb_t_group")
        let member = "puggledb_t_member"
        let moved = ["REVOKE \(PostgresSQL.quoteIdentifier(group.composed)) FROM \(PostgresSQL.quoteIdentifier(member))",
                     "GRANT \(PostgresSQL.quoteIdentifier(group.decomposed)) TO \(PostgresSQL.quoteIdentifier(member))"]
        let model = PostgresRolesModel(connection: connection, session: session)
        withExtendedLifetime(model) {
            let editor = PostgresRoleEditorState(model: model, original: PGRole(name: member, canLogin: true, memberOf: [group.composed]))
            let read = { _ = editor.preview; _ = editor.draft.memberOf }

            // With the sheet's own chip, then its group picker: out of the one, into the other.
            let removed = isSeen(read) { editor.draft.memberOf.removeAll { ScalarName.same($0, group.composed) } }
            editor.pickGroups()
            let picked = isSeen(read) { editor.picking?.choose([group.decomposed]) }
            editor.picking = nil
            let pickedStatements = membershipStatements(editor)
            check("postgresql roles: moving a role in Edit Role from a group to another whose name differs from it only in how an accent is written, "
                  + "with its chips and its group picker, is a change the sheet sees at once, and its statements take the role out of the one and put "
                  + "it in the other, as each is written",
                  removed && picked && memberBytes(editor.draft.memberOf) == memberBytes([group.decomposed])
                      && memberBytes(pickedStatements) == memberBytes(moved),
                  "seen: removed \(removed), picked \(picked); \(pickedStatements.joined(separator: "; "))")

            // Through a binding, which sets the role as a whole: back, then moved again.
            let groups = Bindable(editor).draft.memberOf
            let seenBack = isSeen(read) { groups.wrappedValue = [group.composed] }
            let unchanged = membershipStatements(editor).isEmpty && memberBytes(editor.draft.memberOf) == memberBytes([group.composed])
            let seenAgain = isSeen(read) { groups.wrappedValue = [group.decomposed] }
            let againStatements = membershipStatements(editor)
            check("postgresql roles: a role's groups set through a binding, moved from a group to another whose name differs from it only in how an "
                  + "accent is written, and back, are a change Edit Role sees at once, kept as they're written",
                  seenBack && unchanged && seenAgain && memberBytes(againStatements) == memberBytes(moved),
                  "seen: back \(seenBack), again \(seenAgain); back unchanged \(unchanged); \(againStatements.joined(separator: "; "))")
        }
    }

    /// The statements Edit Role would run for the role as the sheet has it; none when it can't build it.
    private static func membershipStatements(_ editor: PostgresRoleEditorState) -> [String] {
        guard case .success(let built) = editor.built() else { return [] }
        return editor.statements(for: built.role, password: built.password)
    }

    /// Names as their UTF-8 bytes, to tell apart two that `==` takes for one.
    private static func memberBytes(_ names: [String]) -> [[UInt8]] { names.map { Array($0.utf8) } }
}
#endif
