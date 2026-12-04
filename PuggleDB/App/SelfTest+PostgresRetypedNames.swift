#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// Edit Role's and Edit Column's name fields, retyped only in how an accent is written (`é` as one scalar, and `e` with
/// U+0301): the field sets the name through its binding, and the sheet sees that at once, as it sees any other change,
/// rather than taking the name for the one it had. Edit Role's statements and its note on MD5 passwords follow the name
/// as it's typed; so do what Edit Column says of the change and whether it can be saved. Made-up roles and columns, on
/// the main self-test's sample PostgreSQL connection, which lists no roles. Check names start with "postgresql roles: "
/// and "postgresql structure: ".
extension SelfTest {
    static func checkPostgresRetypedNames(connection: PostgresOpenConnection) {
        guard let session = connection.session else {
            check("the PostgreSQL connection is connected for Edit Role's and Edit Column's names retyped", false)
            return
        }

        // Edit Role, on a role whose name has `e` and U+0301.
        let role = writtenTwoWays("puggledb_t_retyped")
        let model = PostgresRolesModel(connection: connection, session: session)
        withExtendedLifetime(model) {
            let editor = PostgresRoleEditorState(model: model, original: PGRole(name: role.decomposed, canLogin: true))
            let field = Bindable(editor).draft.name
            let read = { _ = editor.preview; _ = editor.isRenaming }
            let seen = isSeen(read) { field.wrappedValue = role.composed }
            let kept = retypedBytes(editor.draft.name) == retypedBytes(role.composed)
            let renamed = editor.preview
            let seenBack = isSeen(read) { field.wrappedValue = role.decomposed }
            let keptBack = retypedBytes(editor.draft.name) == retypedBytes(role.decomposed)
            check("postgresql roles: retyping Edit Role's name only in how an accent is written, and back, is a change the sheet sees at once: its "
                  + "statements and its note on MD5 passwords follow the name as it's typed",
                  seen && kept && seenBack && keptBack,
                  "seen \(seen), back \(seenBack); kept \(kept), back \(keptBack); retyped: \(renamed) | back: \(editor.preview)")
        }

        // Edit Column, on a column whose name has `e` and U+0301, in a table without the other.
        let column = writtenTwoWays("puggledb_t_retyped")
        let integer = PGType(oid: PGTypeOID.int4, name: "integer", category: .integer), text = PGType(oid: PGTypeOID.text, name: "text", category: .text)
        let details = PGTableDetails(relation: PGRelation(ref: PGRelationRef(database: "pugshop", schema: "public", name: "orders"), kind: .table),
                                     columns: [PGColumnInfo(name: "id", position: 1, type: integer, isNullable: false, isPrimaryKey: true),
                                               PGColumnInfo(name: column.decomposed, position: 2, type: text)])
        let form = PostgresColumnForm(details: details, original: details.columns[1])
        let name = Bindable(form).name
        let seen = isSeen({ _ = form.problem }) { name.wrappedValue = column.composed }
        let kept = retypedBytes(form.name) == retypedBytes(column.composed)
        let problem = form.problem
        let seenBack = isSeen({ _ = form.problem }) { name.wrappedValue = column.decomposed }
        let keptBack = retypedBytes(form.name) == retypedBytes(column.decomposed)
        check("postgresql structure: retyping Edit Column's name only in how an accent is written, and back, is a change the sheet sees at once: what "
              + "it says of the change, and whether it can be saved, follow the name as it's typed",
              seen && kept && seenBack && keptBack,
              "seen \(seen), back \(seenBack); kept \(kept), back \(keptBack); retyped: \(problem ?? "no problem") | back: \(form.problem ?? "no problem")")
    }

    /// A name's UTF-8 bytes, to tell apart two names that `==` takes for one.
    private static func retypedBytes(_ name: String) -> [UInt8] { Array(name.utf8) }
}
#endif
