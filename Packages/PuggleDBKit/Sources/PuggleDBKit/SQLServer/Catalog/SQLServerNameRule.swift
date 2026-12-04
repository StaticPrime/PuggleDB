import Foundation

/// How SQL Server tells names apart under a collation. The usual collations take two names that differ only in how an
/// accent is written (`é`, and `e` followed by U+0301) for one, as Swift’s strings do; a binary collation (`_BIN`,
/// `_BIN2`) compares code points, so it keeps both, and only their Unicode scalars tell them apart.
enum SQLServerNameRule {
    /// Whether `collation` (“Latin1_General_100_BIN2_UTF8”) is binary; false for nil or an empty name.
    static func isBinary(_ collation: String?) -> Bool {
        guard let collation else { return false }
        return collation.uppercased().split(separator: "_").contains { $0 == "BIN" || $0 == "BIN2" }
    }
}
