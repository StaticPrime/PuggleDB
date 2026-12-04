import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB’s connection strings: `mariadb://` links, read and written by MariaDB connections.
@Suite("MariaDB connection strings")
struct MariaDBConnectionStringTests {
    @Test("MariaDB connections read and write mariadb:// links (jdbc:mariadb:// too) and still read mysql:// ones; MySQL connections don’t take mariadb://: catches a MariaDB link pasted as nothing")
    func connectionStrings() throws {
        let base = MySQLProfile(name: "Maria", kind: .mariaDB, host: "localhost")
        let read = try MySQLConnectionString.parse("mariadb://jane:p%40ss@db.example.com:3307/pugshop?sslMode=verify-full", onto: base)
        #expect(read.profile.kind == .mariaDB && read.profile.host == "db.example.com" && read.profile.port == 3307 && read.profile.database == "pugshop")
        #expect(read.profile.authentication == .password(user: "jane") && read.password == "p@ss" && read.profile.tlsMode == .verifyIdentity)
        let java = try MySQLConnectionString.parse("jdbc:mariadb://db.example.com/pugshop?sslMode=trust", onto: base)
        #expect(java.profile.host == "db.example.com" && java.profile.tlsMode == .required)
        #expect(try MySQLConnectionString.parse("mysql://db.example.com/pugshop", onto: base).profile.kind == .mariaDB)
        let made = try MySQLConnectionString.parse("mariadb://admin@db.example.com/pugshop", kind: .mariaDB)
        #expect(made.profile.kind == .mariaDB && made.profile.aws == nil)
        let written = MySQLConnectionString.format(read.profile)
        #expect(written.hasPrefix("mariadb://jane@db.example.com:3307/pugshop"))
        #expect(try MySQLConnectionString.parse(written, onto: base).profile == read.profile)
        #expect(MySQLConnectionString.isMariaDBConnectionString(" jdbc:mariadb://db/x") && MySQLConnectionString.isMariaDBConnectionString("MariaDB://db"))
        #expect(!MySQLConnectionString.isMariaDBConnectionString("mysql://db/x"))
        #expect(MySQLConnectionString.format(MySQLProfile(name: "My", kind: .mySQL, host: "db")).hasPrefix("mysql://"))
        #expect(throws: ConnectionStringError.notMySQL) { try MySQLConnectionString.parse("mariadb://db/x", onto: MySQLProfile(kind: .mySQL)) }
        #expect(throws: ConnectionStringError.self) { try MySQLConnectionString.parse("mysql://db/x?ssl-mode=trust", onto: MySQLProfile(kind: .mySQL)) }
        #expect(throws: ConnectionStringError.emptyMariaDB) { try MySQLConnectionString.parse("  ", onto: base) }
        #expect(throws: ConnectionStringError.notMariaDB) { try MySQLConnectionString.parse("postgres://db/x", onto: base) }
        #expect(throws: ConnectionStringError.unsupportedMySQLSetting(key: "mysqlx://",
                                                                      reason: "it’s MySQL’s X Protocol, which MariaDB doesn’t speak. Use mariadb:// and the server’s port (3306).")) {
            try MySQLConnectionString.parse("mysqlx://db/x", onto: base)
        }
    }
}
