import Foundation

extension MySQLCharacterSet {
    /// The character set and collation for a collation ID, from MySQL 8.0’s and 8.4’s own collation list; nil for an ID
    /// neither has.
    public static func with(id: UInt16) -> MySQLCharacterSet? {
        fatalError("MySQLCharacterSet.with(id:) isn't built yet")
    }
}
