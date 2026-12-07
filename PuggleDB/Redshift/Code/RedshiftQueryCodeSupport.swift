import Foundation
import PuggleDBKit

/// Query Code's languages in Redshift consoles (`RedshiftQueryCode`): programs that connect with the saved connection's
/// settings, sign in its way with secrets read from environment variables, and run the statement in the console's
/// database.
nonisolated enum RedshiftQueryCodeSupport {
    /// The languages Query Code writes a Redshift statement in.
    static var languages: [RelationalCodeLanguage] {
        RedshiftQueryCode.Language.allCases.map { RelationalCodeLanguage(id: $0.rawValue, title: $0.displayName) }
    }

    /// The statement as a program in `language` (a `RelationalCodeLanguage.id`), in `database` when it isn't empty; nil
    /// when the connection isn't Redshift's or the language isn't one of `languages`.
    static func code(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        guard let profile = connection.redshift, let language = RedshiftQueryCode.Language(rawValue: language) else { return nil }
        return RedshiftQueryCode.generate(sql: sql, parameters: parameters, profile: profile, database: database, language: language)
    }
}
