#if DEBUG
import Foundation
import PuggleDBKit

/// The Snowflake live self-test's launch options (`-DBSelfTestSnowflake YES`, SelfTest+SnowflakeLive.swift): a connection
/// to a local Snowflake stand-in at `-DBSnowflakeURL` (its base URL, such as `http://127.0.0.1:16461`), reached through
/// the profile's host override, with plain HTTP when the URL says so (only to this Mac). The stand-in takes any account,
/// user and password: `-DBSnowflakeAccount` (puggle-shop), `-DBSnowflakeUser` (PUGGLE) and `-DBSnowflakePassword`
/// (stand-in) are there for another account; `-DBSnowflakeLiveWarehouse` and `-DBSnowflakeLiveRole` name what sessions
/// start with (none unless given).
extension DebugLaunchOptions {
    /// The stand-in's base URL, as given.
    static var snowflakeStandInURL: URL? {
        rawArgument("DBSnowflakeURL").flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }

    /// The password the live self-test signs in with.
    static var snowflakeStandInPassword: String { rawArgument("DBSnowflakePassword") ?? "stand-in" }

    /// A connection to the stand-in, starting in `database` (and `schema`): signing in with a password, through the host
    /// override.
    static func snowflakeStandInConnection(_ name: String, database: String = "", schema: String = "") -> SavedConnection? {
        guard let url = snowflakeStandInURL, let host = url.host, !host.isEmpty else { return nil }
        let usesTLS = url.scheme?.lowercased() == "https"
        func option(_ name: String, _ fallback: String) -> String {
            rawArgument(name).flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        }
        return SavedConnection(snowflake: SnowflakeProfile(name: name, color: .blue, account: option("DBSnowflakeAccount", "puggle-shop"), host: host,
                                                           port: url.port ?? (usesTLS ? SnowflakeProfile.defaultPort : 80), usesTLS: usesTLS,
                                                           user: option("DBSnowflakeUser", "PUGGLE"), authentication: .password,
                                                           role: rawArgument("DBSnowflakeLiveRole") ?? "", warehouse: rawArgument("DBSnowflakeLiveWarehouse") ?? "",
                                                           database: database, schema: schema))
    }
}
#endif
