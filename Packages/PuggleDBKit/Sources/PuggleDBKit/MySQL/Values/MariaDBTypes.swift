import Foundation

/// The types only MariaDB has, and how PuggleDB reads them: UUID (text such as `123e4567-e89b-12d3-a456-426614174000`),
/// INET4 and INET6 (addresses as text), and its JSON, which is LONGTEXT the server checks with `JSON_VALID`.
enum MariaDBTypes {
    /// The category of a type only MariaDB has, by its name ("uuid", "inet6"); nil for every other name.
    static func category(of name: String) -> RelationalValueCategory? {
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "uuid": .uuid
        case "inet4", "inet6": .network
        default: nil
        }
    }
}
