import Foundation
import PuggleDBKit

/// Query Code's languages in Snowflake consoles (`SnowflakeQueryCode`): programs with Snowflake's own driver for each
/// language that sign in the connection's way, with secrets read from environment variables, and start in the console's
/// database.
nonisolated enum SnowflakeQueryCodeSupport {
    static var languages: [RelationalCodeLanguage] {
        SnowflakeQueryCode.Language.allCases.map { RelationalCodeLanguage(id: $0.rawValue, title: $0.displayName) }
    }

    static func code(sql: String, parameters: [RelationalParameter], connection: SavedConnection, database: String, language: String) -> String? {
        guard var profile = connection.snowflake, let language = SnowflakeQueryCode.Language(rawValue: language) else { return nil }
        if !database.isEmpty { profile.database = database }
        return SnowflakeQueryCode.generate(sql: sql, parameters: parameters, profile: profile, language: language)
    }
}
