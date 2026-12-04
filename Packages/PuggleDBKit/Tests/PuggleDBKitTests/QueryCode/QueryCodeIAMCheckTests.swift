import Foundation
import Testing
@testable import PuggleDBKit

/// Query Code’s programs that make an IAM sign-in token, in the languages `QueryCodeExportTests` leaves out: written out
/// so those languages’ own tools can check them, and the tokens those programs print, made with no network and AWS’s
/// documentation example keys, compared with PuggleDB’s for the same inputs and second. Each suite runs only when its
/// variable names a folder or file: the export writes `<folder>/<kind>/<language>/<case>.<extension>`, and the comparison
/// reads lines of `<kind>-<language>-<plain or session> <token>` (`session` for a token made with a session token too)
/// and writes what it found beside them, in `<file>.report`.
enum QueryCodeIAMCheck {
    /// The folder the programs are written to, from `PUGGLEDB_QUERY_CODE_IAM_EXPORT`; nil leaves the export off.
    static var folder: URL? { path("PUGGLEDB_QUERY_CODE_IAM_EXPORT") }

    /// The file of printed tokens, from `PUGGLEDB_QUERY_CODE_IAM_TOKENS`; nil leaves the comparison off.
    static var tokens: URL? { path("PUGGLEDB_QUERY_CODE_IAM_TOKENS") }

    private static func path(_ variable: String) -> URL? {
        ProcessInfo.processInfo.environment[variable].flatMap { $0.isEmpty ? nil : URL(filePath: $0) }
    }

    private static let python = (name: "python", fileExtension: "py")
    private static let javascript = (name: "javascript", fileExtension: "js")
    private static let java = (name: "java", fileExtension: "java")
    private static let ruby = (name: "ruby", fileExtension: "rb")
    private static let rust = (name: "rust", fileExtension: "rs")

    /// Each kind’s IAM cases from `QueryCodeExport`, and the languages they’re written in: every language whose program
    /// makes the token with an AWS library, but Go, PHP and C#, which `QueryCodeExportTests` writes.
    static let kinds: [(kind: String, languages: [(name: String, fileExtension: String)], cases: [QueryCodeExport.Case])] = [
        ("postgresql", [python, javascript, java, ruby, rust], QueryCodeExport.postgreSQL.filter { $0.name.contains("iam") }),
        ("mysql", [python, javascript, java, ruby], QueryCodeExport.mySQL.filter { $0.name.hasPrefix("iam-") }),
        ("aurora", [python, javascript, java, ruby], QueryCodeExport.aurora.filter { $0.name.hasSuffix("-iam") }),
    ]

    /// AWS’s documentation example keys, which the token printers sign with.
    static let accessKeyID = "AKIDEXAMPLE"
    static let secretAccessKey = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
    static let sessionToken = "FQoGZXIvYXdzE+/token="

    /// PuggleDB’s token for the case each kind’s token printers run, as `QueryCodeExport` gives its inputs: PostgreSQL’s
    /// `iam-rds` (an endpoint typed in mixed case) and MySQL’s `iam-disabled`, each signed as that kind’s connection
    /// signs it.
    static let puggleDBToken: [String: @Sendable (AWSCredentials, Date) -> String] = [
        "postgresql": {
            PGRDSAuthToken.make(host: "MyDB.abc123xyz.US-West-2.rds.amazonaws.com", port: 5432, user: "o'neil", region: "us-west-2", credentials: $0, date: $1)
        },
        "mysql": {
            RDSAuthToken.make(host: QueryCodeExport.rdsHost.lowercased(), port: MySQLProfile.defaultPort, user: "jane_iam",
                              region: "us-east-1", credentials: $0, date: $1)
        },
    ]

    /// Whether two tokens sign the same request: the same host and port, with or without the path’s `/` (which every
    /// signer signs as `/`), and the same query items in any order, the signature among them.
    static func sameRequest(_ one: String, _ other: String) -> Bool {
        func parts(_ token: String) -> (host: Substring, items: [Substring]) {
            let halves = token.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            var host = halves[0]
            if host.hasSuffix("/") { host = host.dropLast() }
            return (host, halves.count > 1 ? halves[1].split(separator: "&").sorted() : [])
        }
        let (first, second) = (parts(one), parts(other))
        return first.host == second.host && first.items == second.items
    }

    /// A token’s `X-Amz-Signature` item, which is the same for two tokens that sign the same request however each writes it.
    static func signature(_ token: String) -> Substring? {
        token.split { $0 == "?" || $0 == "&" }.first { $0.hasPrefix("X-Amz-Signature=") }
    }
}

@Suite("Query Code’s IAM programs written out for their languages’ own tools", .enabled(if: QueryCodeIAMCheck.folder != nil), .timeLimit(.minutes(1)))
struct QueryCodeIAMExportTests {
    @Test("Each kind’s IAM programs are written out in Python, JavaScript, Java and Ruby, and PostgreSQL’s in Rust too, each ending in a line break")
    func export() throws {
        let folder = try #require(QueryCodeIAMCheck.folder)
        var count = 0
        for (kind, languages, cases) in QueryCodeIAMCheck.kinds {
            #expect(!cases.isEmpty, "\(kind)")
            for language in languages {
                let directory = folder.appending(path: kind).appending(path: language.name)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for (name, program) in cases {
                    let text = program(language.name)
                    #expect(text.hasSuffix("\n"), "\(kind)/\(language.name)/\(name)")
                    try Data(text.utf8).write(to: directory.appending(path: name + "." + language.fileExtension))
                    count += 1
                }
            }
        }
        #expect(count == QueryCodeIAMCheck.kinds.map { $0.cases.count * $0.languages.count }.reduce(0, +))
    }
}

@Suite("Tokens Query Code’s IAM programs print, against PuggleDB’s", .enabled(if: QueryCodeIAMCheck.tokens != nil), .timeLimit(.minutes(1)))
struct QueryCodeIAMTokenTests {
    @Test("Each program’s token signs the request PuggleDB’s signs for the same inputs and second: catches a program whose AWS library signs another host, port, user or region")
    func tokens() throws {
        let file = try #require(QueryCodeIAMCheck.tokens)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        var report: [String] = []
        // A program that fails prints its error where the token would be, or nothing; lines of other kinds are skipped.
        for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init) {
            let fields = line.split(separator: " ", maxSplits: 1).map(String.init)
            let label = fields.first ?? ""
            let parts = label.split(separator: "-").map(String.init)
            guard parts.count == 3, let make = QueryCodeIAMCheck.puggleDBToken[parts[0]] else { continue }
            let token = fields.count == 2 ? fields[1] : ""
            guard let dateStart = token.range(of: "X-Amz-Date="), let date = formatter.date(from: String(token[dateStart.upperBound...].prefix(16))) else {
                report += [label + ": no token", "  printed: " + token]
                Issue.record("\(label) printed no token: \(token)")
                continue
            }
            let credentials = AWSCredentials(accessKeyID: QueryCodeIAMCheck.accessKeyID, secretAccessKey: QueryCodeIAMCheck.secretAccessKey,
                                             sessionToken: parts[2] == "session" ? QueryCodeIAMCheck.sessionToken : nil)
            let expected = make(credentials, date)
            if QueryCodeIAMCheck.sameRequest(token, expected) {
                report.append(label + ": same")
            } else {
                let signature = QueryCodeIAMCheck.signature(token)
                let written = signature != nil && signature == QueryCodeIAMCheck.signature(expected) ? " (the same signature, written differently)" : ""
                report += [label + ": DIFFERENT" + written, "  program: " + token, "  PuggleDB: " + expected]
                Issue.record("\(label)’s token signs another request than PuggleDB’s\(written): \(token) against \(expected)")
            }
        }
        try (report.joined(separator: "\n") + "\n").write(to: file.appendingPathExtension("report"), atomically: true, encoding: .utf8)
        #expect(!report.isEmpty, "no token lines in \(file.path)")
    }
}
