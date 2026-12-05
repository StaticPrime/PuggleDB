import Testing
@testable import PuggleDBKit

/// The SQLite built into PuggleDB.
@Suite("SQLite library")
struct SQLiteLibraryTests {
    @Test("The bundled SQLite is 3.54.1, built with full-text search, R*Tree, math functions, dbstat, column metadata, URIs, API armor and serialized threading, and without loadable extensions: catches a library or an option swapped by accident")
    func library() {
        #expect(SQLiteLibrary.version == "3.54.1" && SQLiteLibrary.versionNumber == 3_054_001)
        #expect(SQLiteLibrary.sourceID.hasPrefix("2026-10-16 "))
        let options = Set(SQLiteLibrary.compileOptions)
        for option in ["ENABLE_FTS3", "ENABLE_FTS3_PARENTHESIS", "ENABLE_FTS4", "ENABLE_FTS5", "ENABLE_RTREE", "ENABLE_GEOPOLY", "ENABLE_MATH_FUNCTIONS",
                       "ENABLE_DBSTAT_VTAB", "ENABLE_COLUMN_METADATA", "USE_URI", "ENABLE_API_ARMOR", "OMIT_LOAD_EXTENSION", "THREADSAFE=1"] {
            #expect(options.contains(option), "\(option) is missing")
        }
        #expect(!options.contains { $0.hasPrefix("DQS=") }, "double-quoted strings must keep SQLite's default, for older files")
    }
}
