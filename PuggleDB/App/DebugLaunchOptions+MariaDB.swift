#if DEBUG
import Foundation
import PuggleDBKit

/// MariaDB's launch options, for the MariaDB self-test (`-DBSelfTestMariaDB YES`, SelfTest+MariaDBLive.swift): the sample
/// library's "Pug Shop (MariaDB)" connection at 127.0.0.1:`-DBMariaDBPort` (13511, the MariaDB 10.11 test server, unless
/// given), signing in as `-DBMariaDBUser` (admin) with `-DBMariaDBPassword`, over TLS with Verify Identity: against
/// `-DBMariaDBCA` (base64 of its PEM) when it's given, else against this Mac's authorities, which a MariaDB 11.4 or later
/// server's own certificate passes once the server proves it with the password. `-DBMariaDBLimitedUser`,
/// `-DBMariaDBEd25519User` and `-DBMariaDBParsecUser` name the test servers' other accounts (the same password).
extension DebugLaunchOptions {
    /// Whether the sample library has the sample MariaDB connection: for the MariaDB self-test.
    static var usesSampleMariaDB: Bool { defaults.bool(forKey: "DBSelfTestMariaDB") }

    static var sampleMariaDBPort: Int {
        let port = defaults.integer(forKey: "DBMariaDBPort")
        return port > 0 ? port : 13_511
    }

    /// The certificate authority `-DBMariaDBCA` gives (base64 of its PEM): the test servers' CA.
    static var mariaDBTestCA: CACertificate? {
        decodedPEM(rawArgument("DBMariaDBCA")).map { CACertificate(fileName: "PuggleDB Test CA.pem", pem: $0) }
    }

    /// An account the MariaDB self-test is given by name (`-DBMariaDBLimitedUser`…), or nil.
    static func mariaDBUser(_ option: String) -> String? {
        defaults.string(forKey: option).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// "Pug Shop (MariaDB)": a MariaDB connection to the test server, as above.
    static var sampleMariaDBConnection: SavedConnection {
        var profile = MySQLProfile(id: MySQLProfile.ID(UUID()), name: "Pug Shop (MariaDB)", color: .teal, kind: .mariaDB, host: "127.0.0.1",
                                   port: sampleMariaDBPort, authentication: .password(user: mariaDBUser("DBMariaDBUser") ?? "admin"),
                                   tlsMode: .verifyIdentity)
        if let ca = mariaDBTestCA { profile.certificateAuthorities = .custom(ca) }
        return SavedConnection(mySQL: profile)
    }
}
#endif
