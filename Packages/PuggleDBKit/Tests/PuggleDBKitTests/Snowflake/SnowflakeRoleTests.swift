import Foundation
import Testing
@testable import PuggleDBKit

/// Roles: SHOW ROLES and SHOW DATABASE ROLES from canned replies, who has a role (SHOW GRANTS OF ROLE) and a user's roles
/// (SHOW GRANTS TO USER), and the SQL that makes, renames, comments, drops, grants and revokes them.
@Suite("Snowflake roles")
struct SnowflakeRoleTests {
    static let roleColumns = ["created_on", "name", "is_default", "is_current", "is_inherited", "assigned_to_users", "granted_to_roles", "granted_roles",
                              "owner", "comment"]
    static let databaseRoleColumns = ["created_on", "name", "is_default", "is_current", "is_inherited", "granted_to_roles", "granted_to_database_roles",
                                      "granted_database_roles", "owner", "comment", "owner_role_type"]
    static let grantsOfColumns = ["created_on", "role", "granted_to", "grantee_name", "granted_by"]

    @Test("SHOW ROLES: by name, with their counts, owner and comment; the roles Snowflake defines marked")
    func roles() async throws {
        let session = SnowflakeCanned.session([
            "SHOW ROLES": SnowflakeCanned.show(Self.roleColumns, [
                ["name": "SYSADMIN", "is_current": "Y", "is_inherited": "N", "assigned_to_users": "2", "granted_to_roles": "1", "granted_roles": "1",
                 "comment": "System administrator can create and manage databases and warehouses."],
                ["name": "ANALYST", "is_default": "Y", "is_inherited": "Y", "assigned_to_users": "3", "granted_to_roles": "1", "granted_roles": "0",
                 "owner": "USERADMIN", "comment": "Reads the shop"],
                ["name": "ACCOUNTADMIN", "assigned_to_users": "1"],
            ]),
        ])
        let roles = try await SnowflakeRoleCatalog.roles(session: session)
        #expect(roles.map(\.name) == ["ACCOUNTADMIN", "ANALYST", "SYSADMIN"])
        #expect(roles[1].owner == "USERADMIN" && roles[1].comment == "Reads the shop" && roles[1].isDefault && roles[1].isInherited && !roles[1].isCurrent)
        #expect(roles[1].assignedToUsers == 3 && roles[1].grantedToRoles == 1 && roles[1].grantedRoles == 0 && !roles[1].isSystem)
        #expect(roles[0].isSystem && roles[2].isSystem && roles[2].isCurrent && roles[0].grantedRoles == nil)
        #expect(roles[1].grantee == .role("ANALYST") && session.sentSQL == ["SHOW ROLES"])
    }

    @Test("SHOW DATABASE ROLES: a database's roles, by name, each knowing its database")
    func databaseRoles() async throws {
        let session = SnowflakeCanned.session([
            "SHOW DATABASE ROLES IN DATABASE \"Shop Data\"": SnowflakeCanned.show(Self.databaseRoleColumns, [
                ["name": "WRITER", "granted_to_roles": "1", "granted_to_database_roles": "0", "granted_database_roles": "1", "owner": "SYSADMIN"],
                ["name": "READER", "granted_to_roles": "2", "granted_to_database_roles": "1", "granted_database_roles": "0", "comment": "Reads"],
            ]),
        ])
        let roles = try await SnowflakeRoleCatalog.databaseRoles(in: "Shop Data", session: session)
        #expect(roles.map(\.name) == ["READER", "WRITER"] && roles.allSatisfy { $0.database == "Shop Data" })
        #expect(roles[0].grantedToRoles == 2 && roles[0].grantedToDatabaseRoles == 1 && roles[0].comment == "Reads" && roles[1].grantedDatabaseRoles == 1)
        #expect(roles[0].id == "Shop Data.READER" && roles[0].grantee.sql == "DATABASE ROLE \"Shop Data\".READER")
    }

    @Test("Who has a role: the users and roles SHOW GRANTS OF ROLE lists; a user's roles from SHOW GRANTS TO USER, as either form of its columns")
    func hierarchy() async throws {
        let session = SnowflakeCanned.session([
            "SHOW GRANTS OF ROLE ANALYST": SnowflakeCanned.show(Self.grantsOfColumns + ["expires_on"], [
                ["role": "ANALYST", "granted_to": "ROLE", "grantee_name": "SYSADMIN", "granted_by": "USERADMIN"],
                ["role": "ANALYST", "granted_to": "USER", "grantee_name": "JANE", "granted_by": "USERADMIN"],
            ]),
            "SHOW GRANTS OF DATABASE ROLE SHOP.READER": SnowflakeCanned.show(Self.grantsOfColumns, [
                ["role": "SHOP.READER", "granted_to": "ROLE", "grantee_name": "ANALYST", "granted_by": "SYSADMIN"],
                ["role": "SHOP.READER", "granted_to": "DATABASE_ROLE", "grantee_name": "SHOP.WRITER", "granted_by": "SYSADMIN"],
            ]),
            "SHOW GRANTS TO USER JANE": SnowflakeCanned.show(Self.grantsOfColumns, [
                ["role": "ANALYST", "granted_to": "USER", "grantee_name": "JANE", "granted_by": "USERADMIN"],
                ["role": "PUBLIC", "granted_to": "USER", "grantee_name": "JANE", "granted_by": ""],
            ]),
            "SHOW GRANTS TO USER BOB": SnowflakeCanned.show(["created_on", "privilege", "granted_on", "name", "role", "granted_to", "grantee_name", "grant_option",
                                                              "granted_by"], [
                ["privilege": "USAGE", "granted_on": "ROLE", "name": "ANALYST", "role": "ANALYST", "granted_to": "USER", "grantee_name": "BOB"],
                ["privilege": "SELECT", "granted_on": "TABLE", "name": "SHOP.PUBLIC.ORDERS", "granted_to": "USER", "grantee_name": "BOB"],
            ]),
        ])
        let of = try await SnowflakeRoleCatalog.grants(of: .role("ANALYST"), session: session)
        #expect(of.map(\.grantee) == [.role("SYSADMIN"), .user("JANE")] && of.allSatisfy { $0.role == .role("ANALYST") && $0.grantedBy == "USERADMIN" })
        let ofDatabaseRole = try await SnowflakeRoleCatalog.grants(of: .databaseRole("SHOP", "READER"), session: session)
        #expect(ofDatabaseRole.map(\.grantee) == [.role("ANALYST"), .databaseRole("SHOP", "WRITER")])
        let jane = try await SnowflakeRoleCatalog.roles(ofUser: "JANE", session: session)
        #expect(jane.map(\.role) == [.role("ANALYST"), .role("PUBLIC")] && jane.allSatisfy { $0.grantee == .user("JANE") })
        let bob = try await SnowflakeRoleCatalog.roles(ofUser: "BOB", session: session)
        #expect(bob.map(\.role) == [.role("ANALYST")])
    }

    @Test("CREATE, RENAME, COMMENT and DROP of roles and database roles, names quoted as Snowflake needs")
    func statements() {
        #expect(SnowflakeRoleSQL.create("ANALYST") == "CREATE ROLE ANALYST")
        #expect(SnowflakeRoleSQL.create("Data Team", comment: "Jane's team") == "CREATE ROLE \"Data Team\" COMMENT = 'Jane''s team'")
        #expect(SnowflakeRoleSQL.rename("ANALYST", to: "READER") == "ALTER ROLE ANALYST RENAME TO READER")
        #expect(SnowflakeRoleSQL.setComment("ANALYST", "Reads") == "ALTER ROLE ANALYST SET COMMENT = 'Reads'")
        #expect(SnowflakeRoleSQL.setComment("ANALYST", "") == "ALTER ROLE ANALYST UNSET COMMENT")
        #expect(SnowflakeRoleSQL.drop("ORDER") == "DROP ROLE \"ORDER\"")
        #expect(SnowflakeRoleSQL.createDatabaseRole("SHOP", "READER", comment: "Reads") == "CREATE DATABASE ROLE SHOP.READER COMMENT = 'Reads'")
        #expect(SnowflakeRoleSQL.renameDatabaseRole("SHOP", "READER", to: "VIEWER") == "ALTER DATABASE ROLE SHOP.READER RENAME TO SHOP.VIEWER")
        #expect(SnowflakeRoleSQL.setDatabaseRoleComment("SHOP", "READER", "") == "ALTER DATABASE ROLE SHOP.READER UNSET COMMENT")
        #expect(SnowflakeRoleSQL.dropDatabaseRole("shop", "READER") == "DROP DATABASE ROLE \"shop\".READER")
    }

    @Test("GRANT and REVOKE of roles to roles and users, and of database roles to roles and database roles; what Snowflake refuses, said first")
    func grantsOfRoles() {
        #expect(SnowflakeRoleSQL.grant(.role("ANALYST"), to: .user("JANE")) == "GRANT ROLE ANALYST TO USER JANE")
        #expect(SnowflakeRoleSQL.grant(.role("ANALYST"), to: .role("SYSADMIN")) == "GRANT ROLE ANALYST TO ROLE SYSADMIN")
        #expect(SnowflakeRoleSQL.grant(.databaseRole("SHOP", "READER"), to: .role("ANALYST")) == "GRANT DATABASE ROLE SHOP.READER TO ROLE ANALYST")
        #expect(SnowflakeRoleSQL.grant(.databaseRole("SHOP", "READER"), to: .databaseRole("SHOP", "WRITER"))
            == "GRANT DATABASE ROLE SHOP.READER TO DATABASE ROLE SHOP.WRITER")
        #expect(SnowflakeRoleSQL.revoke(.role("ANALYST"), from: .user("jane")) == "REVOKE ROLE ANALYST FROM USER \"jane\"")
        #expect(SnowflakeRoleSQL.grantRefusal(.role("ANALYST"), to: .user("JANE")) == nil)
        #expect(SnowflakeRoleSQL.grantRefusal(.role("ANALYST"), to: .role("ANALYST")) == "A role can’t be granted to itself.")
        #expect(SnowflakeRoleSQL.grantRefusal(.databaseRole("SHOP", "READER"), to: .user("JANE"))?.hasPrefix("A database role can’t be granted to a user") == true)
        #expect(SnowflakeRoleSQL.grantRefusal(.databaseRole("SHOP", "READER"), to: .databaseRole("CRM", "X"))?.contains("its own database (SHOP)") == true)
        #expect(SnowflakeRoleSQL.grantRefusal(.role("ANALYST"), to: .databaseRole("SHOP", "X")) == "An account role can’t be granted to a database role.")
        #expect(SnowflakeRoleSQL.showGrants(of: .databaseRole("SHOP", "READER")) == "SHOW GRANTS OF DATABASE ROLE SHOP.READER")
    }

    @Test("Grantees as SHOW GRANTS names them: kinds with underscores, database roles with their database, quoted parts")
    func grantees() {
        #expect(SnowflakeGrantee(shownKind: "ROLE", name: "ANALYST") == .role("ANALYST"))
        #expect(SnowflakeGrantee(shownKind: "DATABASE_ROLE", name: "SHOP.READER") == .databaseRole("SHOP", "READER"))
        #expect(SnowflakeGrantee(shownKind: "DATABASE_ROLE", name: "\"Shop Data\".\"Read.Only\"") == .databaseRole("Shop Data", "Read.Only"))
        #expect(SnowflakeGrantee(shownKind: "USER", name: "jane.doe") == .user("jane.doe"))
        #expect(SnowflakeGrantee(shownKind: "SHARE", name: "SALES_SHARE")?.sql == "SHARE SALES_SHARE")
        #expect(SnowflakeGrantee(shownKind: "DATABASE_ROLE", name: "READER") == nil && SnowflakeGrantee(shownKind: "GALAXY", name: "X") == nil)
        #expect(SnowflakeGrantee.databaseRole("Shop Data", "Read.Only").sql == "DATABASE ROLE \"Shop Data\".\"Read.Only\"")
        #expect(SnowflakeGrantee.databaseRole("SHOP", "READER").displayName == "SHOP.READER" && SnowflakeGrantee.user("JANE").sql == "USER JANE")
    }
}
