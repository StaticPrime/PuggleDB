import Foundation

/// The catalog stamps an explorer last read on one connection, by database, to tell which databases changed since: a
/// stamp is a short text that changes whenever a database’s catalog does (objects made, altered or dropped). Databases
/// are told apart by their names as written, scalar by scalar, so of two whose names differ only in how an accent is
/// written, which PostgreSQL, MySQL and SQL Server under a binary collation keep apart, each has a stamp of its own,
/// and a change to one is no change to the other.
public struct RelationalCatalogStamps: Sendable {
    /// Each database’s stamp, as last read.
    public private(set) var stamps: [ScalarName: String] = [:]

    /// No stamps read yet.
    public init() {}

    /// Keeps the stamps just read (`found`) and returns the databases whose stamp differs from the one read before, as
    /// named, in the order of their names’ bytes. A database read for the first time hasn’t changed, and one missing from
    /// `found` keeps the stamp it had.
    public mutating func take(_ found: [ScalarName: String]) -> [String] {
        let changed = found.compactMap { name, stamp in stamps[name].flatMap { $0 == stamp ? nil : name.text } }
        stamps.merge(found) { _, new in new }
        return changed.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}
