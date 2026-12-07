#if DEBUG
import Foundation
import PuggleDBKit

/// The made-up account's users, roles and grants, as the access tools read them (`SampleSnowflakeData.answer` asks here
/// first): SHOW USERS and SHOW ROLES with every column (the same users and roles as before), DESCRIBE USER, a user's
/// network policy and programmatic access tokens, SHOW GRANTS ON, TO and OF, SHOW FUTURE GRANTS, SHOW DATABASE ROLES,
/// and ADD PROGRAMMATIC ACCESS TOKEN's secret. CREATE ROLE AUDITOR is refused for want of a privilege (error 003001), as
/// a role without CREATE ROLE is.
nonisolated extension SampleSnowflakeData {
    /// The made-up secret of every token the account makes.
    static let sampleTokenSecret = "pat-made-up-0123456789abcdef"

    static let userColumns = ["name", "created_on", "login_name", "display_name", "first_name", "last_name", "email", "mins_to_unlock", "days_to_expiry",
                              "comment", "disabled", "must_change_password", "snowflake_lock", "default_warehouse", "default_namespace", "default_role",
                              "default_secondary_roles", "ext_authn_duo", "ext_authn_uid", "has_mfa", "has_pat", "owner", "last_success_login",
                              "expires_at_time", "locked_until_time", "has_password", "has_rsa_public_key", "type"]
    static let grantColumns = ["created_on", "privilege", "granted_on", "name", "granted_to", "grantee_name", "grant_option", "granted_by"]
    static let created = "2026-01-12 09:30:00.000 -0800"

    /// The answer to an access statement; nil for any other.
    static func accessAnswer(to text: String, upper: String, context: SnowflakeSessionContext) -> [RelationalEvent]? {
        let last = text.split(whereSeparator: \.isWhitespace).last.map { name(String($0)) } ?? ""
        if upper.hasPrefix("SHOW USERS") { return users() }
        if upper.hasPrefix("SHOW ROLES") { return accountRoles(context) }
        if upper.hasPrefix("DESCRIBE USER ") || upper.hasPrefix("DESC USER ") { return describeUser(last) }
        if upper.hasPrefix("SHOW PARAMETERS LIKE 'NETWORK_POLICY' IN USER ") {
            return show(["key", "value", "default", "level", "description", "type"],
                        last == "LOADER" ? [["key": "NETWORK_POLICY", "value": "OFFICE_ONLY", "level": "USER", "type": "STRING"]] : [])
        }
        if upper.hasPrefix("SHOW USER PROGRAMMATIC ACCESS TOKENS") {
            return show(["name", "user_name", "role_restriction", "expires_at", "status", "comment", "created_on", "created_by"], last == "LOADER" ? [
                ["name": "NIGHTLY_LOAD", "user_name": "LOADER", "role_restriction": "SYSADMIN", "expires_at": "2027-01-12 09:30:00.000 -0800",
                 "status": "ACTIVE", "comment": "The nightly load", "created_on": created, "created_by": "PUGGLE"],
            ] : [])
        }
        if upper.hasPrefix("ALTER USER "), let range = upper.range(of: " ADD PROGRAMMATIC ACCESS TOKEN ") {
            let token = upper[range.upperBound...].split(whereSeparator: \.isWhitespace).first.map { name(String($0)) } ?? "TOKEN"
            return show(["token_name", "token_secret"], [["token_name": token, "token_secret": sampleTokenSecret]])
        }
        if upper.hasPrefix("SHOW GRANTS OF ") { return grantsOf(upper, last) }
        if upper.hasPrefix("SHOW GRANTS TO USER ") {
            return show(["created_on", "role", "granted_to", "grantee_name", "granted_by"], (last == "PUGGLE" ? ["SYSADMIN", "ACCOUNTADMIN"] : ["SYSADMIN"]).map {
                ["created_on": created, "role": $0, "granted_to": "USER", "grantee_name": last, "granted_by": "SECURITYADMIN"]
            })
        }
        if upper.hasPrefix("SHOW GRANTS TO ") { return grantsTo(upper, last) }
        if upper.hasPrefix("SHOW GRANTS ON ") { return grantsOn(upper, text) }
        if upper.hasPrefix("SHOW FUTURE GRANTS IN ") { return futureGrants(upper) }
        if upper.hasPrefix("SHOW DATABASE ROLES IN DATABASE ") {
            guard last == "SHOP" else { return show(["created_on", "name", "owner", "comment"], []) }
            return show(["created_on", "name", "is_default", "is_current", "is_inherited", "granted_to_roles", "granted_to_database_roles",
                         "granted_database_roles", "owner", "comment", "owner_role_type"], [
                ["created_on": created, "name": "READER", "granted_to_roles": "1", "granted_to_database_roles": "1", "granted_database_roles": "0",
                 "owner": "SYSADMIN", "comment": "Reads the shop", "owner_role_type": "ROLE"],
                ["created_on": created, "name": "WRITER", "granted_to_roles": "0", "granted_to_database_roles": "0", "granted_database_roles": "1",
                 "owner": "SYSADMIN", "comment": "", "owner_role_type": "ROLE"],
            ])
        }
        if upper.hasPrefix("CREATE ROLE AUDITOR") {
            return [.message(SnowflakeError(.other, code: 3001, sqlState: "42501", message: "SQL access control error:\nInsufficient privileges to operate on account 'PUGGLE'")
                .serverMessage)]
        }
        return nil
    }

    private static func users() -> [RelationalEvent] {
        show(userColumns, [
            ["name": "LOADER", "created_on": created, "login_name": "LOADER", "display_name": "LOADER", "disabled": "false", "must_change_password": "false",
             "snowflake_lock": "false", "default_warehouse": "COMPUTE_WH", "default_role": "SYSADMIN", "default_secondary_roles": "", "has_mfa": "false",
             "has_pat": "true", "owner": "USERADMIN", "has_password": "false", "has_rsa_public_key": "true", "type": "SERVICE",
             "comment": "Loads the shop’s files"],
            ["name": "PUGGLE", "created_on": created, "login_name": "PUGGLE", "display_name": "Puggle", "first_name": "Pug", "last_name": "Gle",
             "email": "puggle@example.com", "disabled": "false", "must_change_password": "false", "snowflake_lock": "false",
             "default_warehouse": "COMPUTE_WH", "default_namespace": "SHOP.PUBLIC", "default_role": "SYSADMIN", "default_secondary_roles": "[\"ALL\"]",
             "has_mfa": "true", "has_pat": "false", "owner": "ACCOUNTADMIN", "last_success_login": "2026-12-05 08:15:00.000 -0800", "has_password": "true",
             "has_rsa_public_key": "false", "type": "PERSON"],
        ])
    }

    private static func accountRoles(_ context: SnowflakeSessionContext) -> [RelationalEvent] {
        let comments = ["ACCOUNTADMIN": "Account administrator can manage all aspects of the account.",
                        "PUBLIC": "Public role is automatically available to every user in the account.",
                        "SYSADMIN": "System administrator can create and manage databases and warehouses."]
        return show(["created_on", "name", "is_default", "is_current", "is_inherited", "assigned_to_users", "granted_to_roles", "granted_roles", "owner",
                     "comment"], roles.map { role in
            ["created_on": created, "name": role, "is_default": role == "SYSADMIN" ? "Y" : "N", "is_current": role == context.role ? "Y" : "N",
             "is_inherited": role == "PUBLIC" || role == "SYSADMIN" ? "Y" : "N", "assigned_to_users": role == "PUBLIC" ? "0" : "1",
             "granted_to_roles": role == "SYSADMIN" ? "1" : "0", "granted_roles": role == "ACCOUNTADMIN" ? "1" : "0",
             "owner": role == "PUBLIC" || role == "ACCOUNTADMIN" ? "" : "ACCOUNTADMIN", "comment": comments[role] ?? ""]
        })
    }

    private static func describeUser(_ user: String) -> [RelationalEvent] {
        let loader = user == "LOADER"
        var properties: [(String, String)] = [
            ("NAME", user), ("COMMENT", loader ? "Loads the shop’s files" : "null"), ("DISPLAY_NAME", loader ? "LOADER" : "Puggle"), ("LOGIN_NAME", user),
            ("FIRST_NAME", loader ? "null" : "Pug"), ("MIDDLE_NAME", "null"), ("LAST_NAME", loader ? "null" : "Gle"),
            ("EMAIL", loader ? "null" : "puggle@example.com"), ("PASSWORD", loader ? "null" : "********"), ("MUST_CHANGE_PASSWORD", "false"),
            ("DISABLED", "false"), ("DAYS_TO_EXPIRY", "null"), ("DEFAULT_WAREHOUSE", "COMPUTE_WH"), ("DEFAULT_NAMESPACE", loader ? "null" : "SHOP.PUBLIC"),
            ("DEFAULT_ROLE", "SYSADMIN"), ("DEFAULT_SECONDARY_ROLES", loader ? "null" : "[\"ALL\"]"), ("TYPE", loader ? "SERVICE" : "PERSON"),
            ("PASSWORD_LAST_SET_TIME", loader ? "null" : "2026-06-01 10:00:00.000 -0700"),
        ]
        properties += loader
            ? [("RSA_PUBLIC_KEY", sampleKeyBody), ("RSA_PUBLIC_KEY_FP", sampleKeyFingerprint), ("RSA_PUBLIC_KEY_2", "null"), ("RSA_PUBLIC_KEY_2_FP", "null")]
            : [("RSA_PUBLIC_KEY", "null"), ("RSA_PUBLIC_KEY_FP", "null"), ("RSA_PUBLIC_KEY_2", "null"), ("RSA_PUBLIC_KEY_2_FP", "null")]
        return show(["property", "value", "default", "description"], properties.map { ["property": $0.0, "value": $0.1, "default": "null", "description": ""] })
    }

    /// Who has a role: SYSADMIN is ACCOUNTADMIN's and PUGGLE's and LOADER's; ACCOUNTADMIN is PUGGLE's; the database role
    /// SHOP.READER is SYSADMIN's and SHOP.WRITER's.
    private static func grantsOf(_ upper: String, _ role: String) -> [RelationalEvent] {
        let columns = ["created_on", "role", "granted_to", "grantee_name", "granted_by"]
        if upper.hasPrefix("SHOW GRANTS OF DATABASE ROLE ") {
            guard upper.hasSuffix(".READER") else { return show(columns, []) }
            return show(columns, [["role": "SHOP.READER", "granted_to": "ROLE", "grantee_name": "SYSADMIN", "granted_by": "SYSADMIN", "created_on": created],
                                  ["role": "SHOP.READER", "granted_to": "DATABASE_ROLE", "grantee_name": "SHOP.WRITER", "granted_by": "SYSADMIN",
                                   "created_on": created]])
        }
        let grantees: [(String, String)] = switch role {
        case "SYSADMIN": [("ROLE", "ACCOUNTADMIN"), ("USER", "PUGGLE"), ("USER", "LOADER")]
        case "ACCOUNTADMIN": [("USER", "PUGGLE")]
        default: []
        }
        return show(columns, grantees.map { ["role": role, "granted_to": $0.0, "grantee_name": $0.1, "granted_by": "SECURITYADMIN", "created_on": created] })
    }

    /// What a role has: SYSADMIN owns SHOP and its tables and may use COMPUTE_WH; ACCOUNTADMIN has SYSADMIN; SHOP.READER
    /// reads CUSTOMERS.
    private static func grantsTo(_ upper: String, _ role: String) -> [RelationalEvent] {
        func grant(_ privilege: String, _ kind: String, _ name: String, option: Bool = false) -> [String: String] {
            ["created_on": created, "privilege": privilege, "granted_on": kind, "name": name, "granted_to": upper.contains(" DATABASE ROLE ") ? "DATABASE_ROLE" : "ROLE",
             "grantee_name": role, "grant_option": option ? "true" : "false", "granted_by": "SYSADMIN"]
        }
        let rows: [[String: String]] = switch role {
        case "SYSADMIN": [grant("OWNERSHIP", "DATABASE", "SHOP", option: true), grant("USAGE", "WAREHOUSE", "COMPUTE_WH"),
                          grant("OWNERSHIP", "TABLE", "SHOP.PUBLIC.CUSTOMERS", option: true), grant("SELECT", "VIEW", "SHOP.PUBLIC.OPEN_ORDERS"),
                          grant("USAGE", "DATABASE_ROLE", "SHOP.READER")]
        case "ACCOUNTADMIN": [grant("USAGE", "ROLE", "SYSADMIN"), grant("MANAGE GRANTS", "ACCOUNT", "PUGGLEORG")]
        case "PUBLIC": [grant("USAGE", "WAREHOUSE", "COMPUTE_WH")]
        default: [grant("SELECT", "TABLE", "SHOP.PUBLIC.CUSTOMERS"), grant("USAGE", "SCHEMA", "SHOP.PUBLIC")]
        }
        return show(grantColumns + ["granted_by_role_type"], rows)
    }

    /// Who may do what to an object: SYSADMIN owns it, PUBLIC (or SHOP.READER, in SHOP) may read or use it.
    private static func grantsOn(_ upper: String, _ text: String) -> [RelationalEvent] {
        let rest = String(text.dropFirst("SHOW GRANTS ON ".count)).trimmingCharacters(in: .whitespaces)
        if rest.uppercased() == "ACCOUNT" {
            return show(grantColumns, [
                ["created_on": created, "privilege": "CREATE DATABASE", "granted_on": "ACCOUNT", "name": "PUGGLEORG", "granted_to": "ROLE",
                 "grantee_name": "SYSADMIN", "grant_option": "true", "granted_by": ""],
                ["created_on": created, "privilege": "MANAGE GRANTS", "granted_on": "ACCOUNT", "name": "PUGGLEORG", "granted_to": "ROLE",
                 "grantee_name": "ACCOUNTADMIN", "grant_option": "false", "granted_by": ""],
            ])
        }
        let keywords = ["MATERIALIZED VIEW", "DYNAMIC TABLE", "EXTERNAL TABLE", "FILE FORMAT", "DATABASE ROLE", "DATABASE", "SCHEMA", "WAREHOUSE", "TABLE", "VIEW", "STAGE",
                        "SEQUENCE", "FUNCTION", "PROCEDURE", "USER", "ROLE"]
        let kind = keywords.first { upper.hasPrefix("SHOW GRANTS ON " + $0 + " ") } ?? "TABLE"
        let name = String(rest.dropFirst(kind.count)).trimmingCharacters(in: .whitespaces)
        let shown = name.split(separator: ".").map { SampleSnowflakeData.name(String($0)) }.joined(separator: ".")
        let use = ["TABLE", "VIEW", "MATERIALIZED VIEW", "DYNAMIC TABLE", "EXTERNAL TABLE"].contains(kind) ? "SELECT" : "USAGE"
        var rows = [
            ["created_on": created, "privilege": "OWNERSHIP", "granted_on": kind.replacingOccurrences(of: " ", with: "_"), "name": shown, "granted_to": "ROLE",
             "grantee_name": "SYSADMIN", "grant_option": "true", "granted_by": "SYSADMIN"],
            ["created_on": created, "privilege": use, "granted_on": kind.replacingOccurrences(of: " ", with: "_"), "name": shown, "granted_to": "ROLE",
             "grantee_name": "PUBLIC", "grant_option": "false", "granted_by": "SYSADMIN"],
        ]
        if shown.hasPrefix("SHOP"), kind != "DATABASE" {
            rows.append(["created_on": created, "privilege": use, "granted_on": kind.replacingOccurrences(of: " ", with: "_"), "name": shown,
                         "granted_to": "DATABASE_ROLE", "grantee_name": "SHOP.READER", "grant_option": "true", "granted_by": "SYSADMIN"])
        }
        return show(grantColumns, rows)
    }

    private static func futureGrants(_ upper: String) -> [RelationalEvent] {
        let columns = ["created_on", "privilege", "grant_on", "name", "grant_to", "grantee_name", "grant_option"]
        if upper.hasPrefix("SHOW FUTURE GRANTS IN SCHEMA ") {
            return show(columns, [["created_on": created, "privilege": "SELECT", "grant_on": "TABLE", "name": "SHOP.PUBLIC.<TABLE>", "grant_to": "ROLE",
                                   "grantee_name": "PUBLIC", "grant_option": "false"],
                                  ["created_on": created, "privilege": "SELECT", "grant_on": "VIEW", "name": "SHOP.PUBLIC.<VIEW>", "grant_to": "DATABASE_ROLE",
                                   "grantee_name": "SHOP.READER", "grant_option": "false"]])
        }
        return show(columns, [["created_on": created, "privilege": "USAGE", "grant_on": "SCHEMA", "name": "SHOP.<SCHEMA>", "grant_to": "DATABASE_ROLE",
                               "grantee_name": "SHOP.READER", "grant_option": "false"]])
    }

    /// LOADER's public key, as its .pub file has it.
    static let samplePublicKeyPEM = """
        -----BEGIN PUBLIC KEY-----
        MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAnDRZXerMd1RF6GLT+/qB
        3y0Pra7AFHYcHKEGfDO3VG2Vj1gMRE1os9L7dOl8kcrdZRKLBGLvdF8pHpNZ3qKv
        nukO+7eHunyWNpksJxR/sdaXygSPkli3PJIGf7HuEoYzStCL5CFE89p/I/wMKNKZ
        XeILZWLVOXXYDSv3a+KP+XnrlOT8drM1YdNs4Gn/YwL7T6I1Dog+kdpbNSJLL9T0
        6oZs/XIoOWEWiUAbBVs3ltwwQGO+bG87zcY7gi9TWZQmyd9AKCn3HZ3HB9Pg6RdF
        H2b+3TKVylwv532UnzEVcvsORErSShd/neHzrerpEP/ssv/AuzXLOf8DvanAWGrQ
        wQIDAQAB
        -----END PUBLIC KEY-----
        """
    /// The key as DESCRIBE USER shows it: its base64 on one line.
    static var sampleKeyBody: String { samplePublicKeyPEM.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined() }
    /// The fingerprint Snowflake gives the key.
    static let sampleKeyFingerprint = "SHA256:AoBjWGbOPDLJYgjI2YoHQ2HDscOr3cgmLNE+5YuaEUY="
}
#endif
