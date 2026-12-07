import Foundation

/// What the programs on PostgreSQL drivers share: Redshift speaks PostgreSQL's protocol, so each language's usual
/// PostgreSQL driver connects to it, signing in with a user name and password only. Each program asks for its values
/// as text, which reads the same on Redshift as on PostgreSQL whatever the column's type.
extension RedshiftQueryCodePrograms {
    /// The statement with its parameters numbered in order of first use, so a driver that sends `$n` itself sends none
    /// the statement doesn't use (Redshift can't tell the type of a parameter that goes unused), and the value of each.
    static func renumberedQuery(_ input: Input) -> (sql: String, values: [String?]) {
        let (sql, order) = RedshiftQueryCodeSQL.renumbered(input.sql)
        return (sql, order.map { input.values[$0 - 1] })
    }

    /// The TLS mode allow, which tries without TLS first, for a driver that has no such mode.
    static func noAllowNote(library: String, notes: inout QueryCodeNotes) {
        notes.add("\(library) has no allow mode, so this program connects without TLS, as allow does when the server takes that.")
    }

    /// The TLS mode prefer, which falls back to no TLS, for a driver that has no such mode.
    static func noPreferNote(library: String, notes: inout QueryCodeNotes) {
        notes.add("\(library) has no prefer mode, so this program uses TLS without checking the server's certificate, as require does.")
    }
}
