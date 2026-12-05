import Foundation
internal import CSQLite

/// The SQLite library built into PuggleDB (the `CSQLite` target): the same SQLite on every Mac, whatever the system has.
public enum SQLiteLibrary {
    /// SQLite's version: "3.54.1".
    public static var version: String { String(cString: sqlite3_libversion()) }

    /// SQLite's version as one number: 3054001 for 3.54.1.
    public static var versionNumber: Int { Int(sqlite3_libversion_number()) }

    /// The check-in SQLite was built from, with its date: "2026-10-16 14:45:20 555e07ef…".
    public static var sourceID: String { String(cString: sqlite3_sourceid()) }

    /// The options SQLite was built with, as `PRAGMA compile_options` lists them ("ENABLE_FTS5", "THREADSAFE=1").
    public static var compileOptions: [String] {
        var options: [String] = []
        var index: Int32 = 0
        while let option = sqlite3_compileoption_get(index) {
            options.append(String(cString: option))
            index += 1
        }
        return options
    }
}
