import Foundation

/// How a server tells two database names apart, for a list of a connection’s databases that keeps a name chosen
/// elsewhere unless the server takes it for one listed.
public enum RelationalDatabaseNames {
    /// Whether `one` and `other` name one database on a `kind` server whose `dialect` says what it is. PostgreSQL, and
    /// MySQL where `lower_case_table_names` is 0 (or isn’t known yet), tell names apart scalar by scalar: in capitals and
    /// small letters, and in how an accent is written. MySQL with 1 or 2 takes capitals and small letters alike (and
    /// still tells the ways of writing an accent apart). SQL Server compares names by its collation (the one of the
    /// server a `SQLServerServerDescribing` dialect knows, else the usual one), as `SQLServerNameComparison` reads it,
    /// never taking two names the server keeps apart for one: a binary one scalar by scalar; the others, linguistic,
    /// ignore spaces at the end and take capitals, kana and widths alike unless their flags or their family’s sort tell
    /// them apart (Czech’s “cH” and “ch”, Turkish’s “I” and “i”), and fold accents, and the two ways of writing one,
    /// only in Latin1_General’s family.
    public static func areSame(_ one: String, _ other: String, kind: DatabaseKind, dialect: (any RelationalDialect)?) -> Bool {
        switch kind {
        case .mySQL, .auroraMySQL, .mariaDB:
            let foldsCase = ((dialect as? MySQLDialect)?.server?.lowerCaseTableNames ?? 0) != 0
            return foldsCase ? MySQLQuoting.isSameName(one, other) : MySQLQuoting.isSameText(one, other)
        case .sqlServer, .azureSQL:
            let collation = (dialect as? any SQLServerServerDescribing)?.server?.collation ?? ""
            return SQLServerNameComparison(collation: collation).areSame(one, other)
        default:
            return ScalarName.same(one, other)
        }
    }
}
