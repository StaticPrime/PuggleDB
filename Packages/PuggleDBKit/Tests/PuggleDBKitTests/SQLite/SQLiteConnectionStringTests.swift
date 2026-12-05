import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's connection strings: paths, `file:` URIs, `sqlite:` and JDBC links and .NET settings, read into profile
/// drafts, and told apart from other kinds' strings.
@Suite("SQLite connection strings")
struct SQLiteConnectionStringTests {
    private let home = SQLiteProfile.homeFolder

    @Test("Paths and file: URIs name the file, with read-only and immutable from the URI")
    func pathsAndURIs() throws {
        #expect(try SQLiteConnectionString.parse("/Users/pug/shop.sqlite").path == "/Users/pug/shop.sqlite")
        #expect(try SQLiteConnectionString.parse("  \"/Users/pug/My Data/shop.db\" ").path == "/Users/pug/My Data/shop.db")
        #expect(try SQLiteConnectionString.parse("~/Documents/shop.sqlite").path == home + "/Documents/shop.sqlite")
        let readOnly = try SQLiteConnectionString.parse("file:///Users/pug/My%20Data/shop.db?mode=ro&cache=shared")
        #expect(readOnly.path == "/Users/pug/My Data/shop.db" && readOnly.isReadOnly && !readOnly.isImmutable)
        let immutable = try SQLiteConnectionString.parse("file:/Volumes/CD/old.db?immutable=1")
        #expect(immutable.path == "/Volumes/CD/old.db" && immutable.isImmutable)
        #expect(try SQLiteConnectionString.parse("file://localhost/Users/pug/a.db").path == "/Users/pug/a.db")
        let plain = try SQLiteConnectionString.parse("/Users/pug/shop.sqlite")
        #expect(!plain.isReadOnly && plain.enforcesForeignKeys && plain.busyTimeoutMilliseconds == SQLiteProfile.defaultBusyTimeoutMilliseconds
                && plain.fileBookmark == nil)
    }

    @Test("sqlite: and jdbc:sqlite: links, with foreign keys and the busy timeout from their settings")
    func links() throws {
        #expect(try SQLiteConnectionString.parse("sqlite:///Users/pug/shop.db").path == "/Users/pug/shop.db")
        #expect(try SQLiteConnectionString.parse("sqlite:////Users/pug/shop.db").path == "/Users/pug/shop.db")
        let settings = try SQLiteConnectionString.parse("sqlite://~/shop.db?_fk=0&_busy_timeout=2500")
        #expect(settings.path == home + "/shop.db" && !settings.enforcesForeignKeys && settings.busyTimeoutMilliseconds == 2500)
        #expect(try SQLiteConnectionString.parse("jdbc:sqlite:/Users/pug/shop.db").path == "/Users/pug/shop.db")
        let jdbc = try SQLiteConnectionString.parse("jdbc:sqlite:file:/Users/pug/shop.db?mode=ro")
        #expect(jdbc.path == "/Users/pug/shop.db" && jdbc.isReadOnly)
    }

    @Test(".NET's settings: the data source, read-only, foreign keys and timeouts")
    func settings() throws {
        let first = try SQLiteConnectionString.parse("Data Source=/Users/pug/shop.db;Version=3;Read Only=True;Foreign Keys=False;BusyTimeout=1000")
        #expect(first.path == "/Users/pug/shop.db" && first.isReadOnly && !first.enforcesForeignKeys && first.busyTimeoutMilliseconds == 1000)
        let second = try SQLiteConnectionString.parse("DataSource='~/shop.db'; Mode=ReadOnly; Default Timeout=30")
        #expect(second.path == home + "/shop.db" && second.isReadOnly && second.busyTimeoutMilliseconds == 30_000)
        #expect(try SQLiteConnectionString.parse("Filename=file:/Users/pug/shop.db?immutable=1").isImmutable)
    }

    @Test("What names no file SQLite can open here is refused in a sentence")
    func refusals() {
        func message(_ text: String) -> String? {
            do {
                _ = try SQLiteConnectionString.parse(text)
                return nil
            } catch {
                return (error as? LocalizedError)?.errorDescription
            }
        }
        #expect(message("  ") == ConnectionStringError.emptySQLite.errorDescription)
        #expect(message(":memory:") == "A database in memory isn’t supported: PuggleDB opens database files, not databases held in memory.")
        #expect(message("file::memory:?cache=shared") == message(":memory:"))
        #expect(message("file:shop.db?mode=memory") == "mode=memory isn’t supported: PuggleDB opens database files, not databases held in memory.")
        #expect(message("shop.db") == "A relative path isn’t supported: enter the file’s full path, like ~/Documents/shop.sqlite.")
        #expect(message("Data Source=/Users/pug/shop.db;Password=secret") == "A password isn’t supported: PuggleDB opens SQLite databases that aren’t encrypted.")
        #expect(message("Server=db.example.com;Database=shop") == ConnectionStringError.notSQLite.errorDescription)
        #expect(message("postgresql://db.example.com/shop") == ConnectionStringError.notSQLite.errorDescription)
    }

    @Test("SQLite's strings are told apart from other kinds' when pasted")
    func recognition() {
        for text in ["file:/Users/pug/shop.db", "sqlite:///Users/pug/shop.db", "jdbc:sqlite:/a.db", "Data Source=/Users/pug/shop.db;Version=3",
                     "Data Source=shop.sqlite", "~/shop.sqlite", "/Users/pug/data.db3", "'/Users/pug/My Data/shop.sqlite3'"] {
            #expect(SQLiteConnectionString.looksLikeConnectionString(text), "\(text)")
        }
        for text in ["Data Source=db.example.com;Initial Catalog=shop;User ID=sa", "Server=tcp:db.example.com,1433;Database=shop",
                     "postgresql://db.example.com/shop", "mongodb+srv://cluster0.example.net/", "/Users/pug/notes.txt", "shop"] {
            #expect(!SQLiteConnectionString.looksLikeConnectionString(text), "\(text)")
        }
    }

    @Test("A profile's file: URI reads back as the same file and settings")
    func roundTrip() throws {
        for profile in [SQLiteProfile(path: "/Users/pug/My Data/a?b#c%.db", isReadOnly: true), SQLiteProfile(path: "/Volumes/CD/old.db", isImmutable: true),
                        SQLiteProfile(path: "/Users/pug/shop.sqlite")] {
            let parsed = try SQLiteConnectionString.parse(SQLiteConnectionString.format(profile))
            #expect(parsed.path == profile.path && parsed.isReadOnly == profile.isReadOnly && parsed.isImmutable == profile.isImmutable)
        }
    }
}
