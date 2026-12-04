import Foundation

/// How strong a server makes new passwords be (its `validate_password` settings), for advice while a password is chosen.
/// Any account may read it, except one whose password has expired, which may run nothing but the statement that changes
/// it.
public struct MySQLPasswordPolicy: Hashable, Sendable {
    /// How much is checked (`validate_password.policy`).
    public enum Level: Hashable, Sendable {
        /// The length alone.
        case low
        /// The length, and the kinds of characters.
        case medium
        /// The length, the kinds of characters, and the words of the server’s dictionary.
        case strong
    }

    /// How much is checked.
    public var level: Level
    /// The fewest characters (`length`).
    public var length: Int
    /// The fewest upper case letters, and the fewest lower case ones (`mixed_case_count`).
    public var mixedCaseCount: Int
    /// The fewest digits (`number_count`).
    public var digitCount: Int
    /// The fewest characters that aren’t letters or digits (`special_char_count`).
    public var symbolCount: Int
    /// The account’s own name is refused, forwards and backwards (`check_user_name`).
    public var refusesUserName: Bool
    /// The server has a dictionary whose words are refused (`dictionary_file`).
    public var hasDictionary: Bool
    /// How much of a password must differ from the one before it, in percent of its characters, for an account that gives
    /// that one to change it (`changed_characters_percentage`).
    public var changedPercentage: Int

    /// A policy; the defaults are MySQL’s own.
    public init(level: Level = .medium, length: Int = 8, mixedCaseCount: Int = 1, digitCount: Int = 1, symbolCount: Int = 1, refusesUserName: Bool = true,
                hasDictionary: Bool = false, changedPercentage: Int = 0) {
        self.level = level
        self.length = length
        self.mixedCaseCount = mixedCaseCount
        self.digitCount = digitCount
        self.symbolCount = symbolCount
        self.refusesUserName = refusesUserName
        self.hasDictionary = hasDictionary
        self.changedPercentage = changedPercentage
    }

    /// The policy in a server’s `validate_password` variables, by name, as its component (`validate_password.length`) or
    /// its older plug-in (`validate_password_length`) names them; nil when it has none, so it doesn’t check passwords.
    init?(variables: [String: String]) {
        func value(_ name: String) -> String? { variables["validate_password." + name] ?? variables["validate_password_" + name] }
        func count(_ name: String) -> Int { value(name).flatMap { Int($0) } ?? 0 }
        guard let policy = value("policy") else { return nil }
        self.init(level: policy == "0" || policy.uppercased() == "LOW" ? .low : policy == "2" || policy.uppercased() == "STRONG" ? .strong : .medium,
                  length: count("length"), mixedCaseCount: count("mixed_case_count"), digitCount: count("number_count"),
                  symbolCount: count("special_char_count"), refusesUserName: value("check_user_name")?.uppercased() == "ON",
                  hasDictionary: value("dictionary_file")?.isEmpty == false, changedPercentage: count("changed_characters_percentage"))
    }

    /// The policy of a connected session’s server; nil when the server doesn’t check passwords.
    public static func read(session: any MySQLSession) async throws -> MySQLPasswordPolicy? {
        let rows = try await MySQLServerAdmin.rows(MySQLAccountStatements.passwordValidationQuery, session: session)
        return MySQLPasswordPolicy(variables: Dictionary(rows.map { ($0.string("Variable_name"), $0.string("Value")) }, uniquingKeysWith: { first, _ in first }))
    }

    /// What it asks of a new password: “The server asks for at least 8 characters, with at least 1 upper and 1 lower case
    /// letter, 1 digit and 1 symbol. The account’s own name is refused.”
    public var summary: String {
        func some(_ count: Int, _ what: String) -> String { "\(count) \(what)\(count == 1 ? "" : "s")" }
        var kinds: [String] = []
        if level != .low {
            if mixedCaseCount > 0 { kinds.append("\(mixedCaseCount) upper and \(some(mixedCaseCount, "lower case letter"))") }
            if digitCount > 0 { kinds.append(some(digitCount, "digit")) }
            if symbolCount > 0 { kinds.append(some(symbolCount, "symbol")) }
        }
        let characters = length > 0 ? "at least \(some(length, "character"))" : ""
        let mix = kinds.isEmpty ? "" : "at least " + MySQLServerAdmin.list(kinds)
        let asked = [characters, mix].filter { !$0.isEmpty }.joined(separator: ", with ")
        var sentences = [asked.isEmpty ? "The server asks for no particular length or characters." : "The server asks for \(asked)."]
        if refusesUserName { sentences.append("The account’s own name is refused.") }
        if level == .strong, hasDictionary { sentences.append("Words in the server’s dictionary are refused.") }
        if changedPercentage > 0 { sentences.append("\(changedPercentage)% of its characters may have to differ from the old one’s.") }
        return sentences.joined(separator: " ")
    }

    /// Advice for a server whose policy couldn’t be read.
    public static let usualAdvice = "The server’s password policy decides what it takes, and can’t be read while the password is expired. MySQL’s usual one "
        + "asks for at least 8 characters, with upper and lower case letters, a digit and a symbol."

    /// The same advice for a MariaDB connection, naming MariaDB’s usual policy (simple_password_check’s).
    public static let mariaDBUsualAdvice = "The server’s password policy decides what it takes, and can’t be read while the password is expired. MariaDB’s "
        + "usual one asks for at least 8 characters, with upper and lower case letters, a digit and a symbol."

    /// `usualAdvice`, or on a MariaDB connection `mariaDBUsualAdvice`.
    public static func usualAdvice(isMariaDB: Bool) -> String {
        isMariaDB ? mariaDBUsualAdvice : usualAdvice
    }
}
