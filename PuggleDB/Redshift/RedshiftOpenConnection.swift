import Foundation
import PuggleDBKit

/// Redshift's facts about a connection in a Redshift window, for Redshift's own areas.
extension RelationalOpenConnection {
    /// The signed-in cluster or workgroup, as Redshift's (its profile, and connections of its own); nil until connected,
    /// and for other kinds.
    var redshiftSession: (any RedshiftSession)? { session as? any RedshiftSession }

    /// The saved Redshift settings it signed in with; nil for other kinds.
    var redshiftProfile: RedshiftProfile? { saved.redshift }
}
