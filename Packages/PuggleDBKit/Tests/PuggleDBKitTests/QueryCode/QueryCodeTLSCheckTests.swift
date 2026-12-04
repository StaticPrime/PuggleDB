import Foundation
import Testing
@testable import PuggleDBKit

/// Query Code’s MySQL programs in Python and PHP for each TLS mode, written out to run against a test server: each signs
/// in as `admin` at 127.0.0.1:3306, with the password in `MYSQL_PASSWORD`, and prints the TLS version its session uses
/// (`Ssl_version`, empty without TLS), so a run shows whether the program’s TLS follows the connection’s. Verify CA and
/// Verify Identity trust `test-ca.pem`, which the run keeps in the folder it runs them from. Required, for a connection
/// with Amazon RDS’s bundle, names no CA file, as a program that checks no certificate needs none (PHP’s turns TLS on
/// with a cipher list alone), and the run has no `global-bundle.pem`, so one that loaded it would stop. Runs only when
/// `PUGGLEDB_QUERY_CODE_TLS_EXPORT` names a folder, and writes `<folder>/<language>/<case>.<extension>` and
/// `<folder>/expected.txt`, a line `<case> tls` or `<case> none` for each case.
enum QueryCodeTLSCheck {
    /// The folder the programs are written to, from `PUGGLEDB_QUERY_CODE_TLS_EXPORT`; nil leaves the suite off.
    static var folder: URL? {
        ProcessInfo.processInfo.environment["PUGGLEDB_QUERY_CODE_TLS_EXPORT"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
    }

    /// One row, whose `Value` is the session’s TLS version, or empty without TLS.
    static let statement = "SHOW SESSION STATUS LIKE 'Ssl_version'"

    static let languages: [(language: MySQLQueryCode.Language, fileExtension: String)] = [(.python, "py"), (.php, "php")]

    /// Each case: its file name, its connection, and whether its program should end up on TLS with a server that offers
    /// TLS without requiring it.
    static let cases: [(name: String, profile: MySQLProfile, usesTLS: Bool)] = {
        func profile(_ tls: MySQLTLSMode, _ authorities: MySQLCertificateAuthorities) -> MySQLProfile {
            MySQLProfile(name: "TLS", kind: .mySQL, host: "127.0.0.1", authentication: .password(user: "admin"), tlsMode: tls,
                         certificateAuthorities: authorities)
        }
        let testCA = MySQLCertificateAuthorities.custom(CACertificate(fileName: "test-ca.pem", pem: ""))
        return [
            ("tls-disabled", profile(.disabled, .system), false),
            ("tls-preferred", profile(.preferred, .system), true),
            ("tls-required-rds", profile(.required, .amazonRDS), true),
            ("tls-verify-ca", profile(.verifyCA, testCA), true),
            ("tls-verify-identity", profile(.verifyIdentity, testCA), true),
        ]
    }()
}

@Suite("Query Code’s MySQL programs for each TLS mode written out to run", .enabled(if: QueryCodeTLSCheck.folder != nil), .timeLimit(.minutes(1)))
struct QueryCodeTLSExportTests {
    @Test("Each TLS mode’s program is written out in Python and PHP, each ending in a line break, with whether it should use TLS")
    func export() throws {
        let folder = try #require(QueryCodeTLSCheck.folder)
        for (language, fileExtension) in QueryCodeTLSCheck.languages {
            let directory = folder.appending(path: language.rawValue)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, profile, _) in QueryCodeTLSCheck.cases {
                let text = MySQLQueryCode.generate(sql: QueryCodeTLSCheck.statement, parameters: [], profile: profile, database: "", language: language)
                #expect(text.hasSuffix("\n"), "\(language)/\(name)")
                try Data(text.utf8).write(to: directory.appending(path: name + "." + fileExtension))
            }
        }
        let expected = QueryCodeTLSCheck.cases.map { $0.name + ($0.usesTLS ? " tls" : " none") }
        try Data((expected.joined(separator: "\n") + "\n").utf8).write(to: folder.appending(path: "expected.txt"))
    }
}
