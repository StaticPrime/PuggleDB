import Foundation

// MARK: Query Code

/// A SQL statement as a program in another language, with the connection's settings (no password).
public enum PGQueryCode {
    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, java, csharp, go, ruby, php, rust

        public var id: Self { self }

        public var displayName: String {
            switch self {
            case .python: "Python"
            case .javascript: "JavaScript (Node.js)"
            case .java: "Java"
            case .csharp: "C#"
            case .go: "Go"
            case .ruby: "Ruby"
            case .php: "PHP"
            case .rust: "Rust"
            }
        }
    }

    /// A complete program that connects, runs `sql` with `parameters` (`$1`…, as values), and prints each row.
    public static func generate(sql: String, parameters: [String?], profile: PostgresProfile, database: String, language: Language) -> String {
        PGQueryCodePrograms.program(PGQueryCodeInput(sql: sql, parameters: parameters, profile: profile, database: database), language: language)
    }
}
