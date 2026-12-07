import Foundation
import Testing
@testable import PuggleDBKit

/// Users: SHOW USERS and DESCRIBE USER read from canned replies, the SQL of CREATE, ALTER and DROP USER with passwords
/// hidden in reviews, public keys and their fingerprints, and programmatic access tokens.
@Suite("Snowflake users")
struct SnowflakeUserTests {
    static let userColumns = ["name", "created_on", "login_name", "display_name", "first_name", "last_name", "email", "mins_to_unlock", "days_to_expiry",
                              "comment", "disabled", "must_change_password", "snowflake_lock", "default_warehouse", "default_namespace", "default_role",
                              "default_secondary_roles", "ext_authn_duo", "ext_authn_uid", "mins_to_bypass_mfa", "owner", "last_success_login",
                              "expires_at_time", "locked_until_time", "has_password", "has_rsa_public_key", "type", "has_mfa", "has_pat",
                              "has_workload_identity"]

    /// A 2048-bit RSA public key, and its fingerprint as `openssl rsa -pubin -outform DER | openssl dgst -sha256 -binary |
    /// openssl enc -base64` gives it (Snowflake's way).
    static let publicKeyPEM = """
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
    static let publicKeyFingerprint = "SHA256:AoBjWGbOPDLJYgjI2YoHQ2HDscOr3cgmLNE+5YuaEUY="
    /// The same key as PKCS #1 writes it.
    static let rsaPublicKeyPEM = """
        -----BEGIN RSA PUBLIC KEY-----
        MIIBCgKCAQEAnDRZXerMd1RF6GLT+/qB3y0Pra7AFHYcHKEGfDO3VG2Vj1gMRE1o
        s9L7dOl8kcrdZRKLBGLvdF8pHpNZ3qKvnukO+7eHunyWNpksJxR/sdaXygSPkli3
        PJIGf7HuEoYzStCL5CFE89p/I/wMKNKZXeILZWLVOXXYDSv3a+KP+XnrlOT8drM1
        YdNs4Gn/YwL7T6I1Dog+kdpbNSJLL9T06oZs/XIoOWEWiUAbBVs3ltwwQGO+bG87
        zcY7gi9TWZQmyd9AKCn3HZ3HB9Pg6RdFH2b+3TKVylwv532UnzEVcvsORErSShd/
        neHzrerpEP/ssv/AuzXLOf8DvanAWGrQwQIDAQAB
        -----END RSA PUBLIC KEY-----
        """

    @Test("SHOW USERS: each user's names, type, state and defaults; a user the role can't see has only its name")
    func users() async throws {
        let session = SnowflakeCanned.session([
            "SHOW USERS LIMIT 10000": SnowflakeCanned.show(Self.userColumns, [
                ["name": "LOADER", "login_name": "LOADER", "display_name": "LOADER", "type": "SERVICE", "disabled": "false", "has_rsa_public_key": "true",
                 "has_pat": "true", "default_role": "LOADING", "default_secondary_roles": "[]"],
                ["name": "JANE", "login_name": "JANE@EXAMPLE.COM", "display_name": "Jane", "first_name": "Jane", "last_name": "Doe", "email": "jane@example.com",
                 "disabled": "false", "must_change_password": "true", "mins_to_unlock": "12", "days_to_expiry": "-0.5", "default_warehouse": "COMPUTE_WH",
                 "default_namespace": "SHOP.PUBLIC", "default_role": "ANALYST", "default_secondary_roles": "[\"ALL\"]", "has_password": "true",
                 "has_mfa": "true", "owner": "USERADMIN", "type": "PERSON"],
                ["name": "OLD", "disabled": "true", "snowflake_lock": "false", "type": "LEGACY_SERVICE"],
                ["name": "SECRET"],
            ]),
        ])
        let users = try await SnowflakeUserCatalog.users(session: session)
        #expect(users.map(\.name) == ["JANE", "LOADER", "OLD", "SECRET"])
        let jane = try #require(users.first)
        #expect(jane.loginName == "JANE@EXAMPLE.COM" && jane.displayName == "Jane" && jane.firstName == "Jane" && jane.lastName == "Doe")
        #expect(jane.type == .person && !jane.isService && jane.isLocked && jane.minsToUnlock == 12 && jane.isExpired && jane.mustChangePassword)
        #expect(jane.defaultRole == "ANALYST" && jane.defaultNamespace == "SHOP.PUBLIC" && jane.usesAllSecondaryRoles == true && jane.hasPassword && jane.hasMFA)
        #expect(users[1].type == .service && users[1].isService && users[1].hasRSAPublicKey && users[1].hasProgrammaticAccessToken
            && users[1].usesAllSecondaryRoles == false && !users[1].isLocked)
        #expect(users[2].type == .legacyService && users[2].isDisabled && users[2].isService)
        #expect(users[3].isPartial && users[3].type == nil && !users[0].isPartial)
        #expect(session.sentSQL == ["SHOW USERS LIMIT 10000"])
    }

    @Test("DESCRIBE USER: its properties, `null` read as unset, and each public key with Snowflake's fingerprint; a draft from them")
    func describe() async throws {
        let session = SnowflakeCanned.session([
            "DESCRIBE USER \"jane.doe\"": SnowflakeCanned.show(["property", "value", "default", "description"], [
                ["property": "NAME", "value": "jane.doe", "default": "null", "description": "Name"],
                ["property": "DISPLAY_NAME", "value": "Jane", "default": "null"],
                ["property": "MIDDLE_NAME", "value": "Q", "default": "null"],
                ["property": "COMMENT", "value": "null", "default": "null"],
                ["property": "TYPE", "value": "PERSON", "default": "null"],
                ["property": "DISABLED", "value": "false", "default": "false"],
                ["property": "MUST_CHANGE_PASSWORD", "value": "true", "default": "false"],
                ["property": "DEFAULT_ROLE", "value": "ANALYST", "default": "null"],
                ["property": "DEFAULT_SECONDARY_ROLES", "value": "[]", "default": "null"],
                ["property": "RSA_PUBLIC_KEY", "value": "MIIBIjANBg", "default": "null"],
                ["property": "RSA_PUBLIC_KEY_FP", "value": "SHA256:abc=", "default": "null"],
                ["property": "RSA_PUBLIC_KEY_2", "value": "null", "default": "null"],
                ["property": "RSA_PUBLIC_KEY_2_FP", "value": "null", "default": "null"],
            ]),
            "SHOW PARAMETERS LIKE 'NETWORK_POLICY' IN USER \"jane.doe\"": SnowflakeCanned.show(["key", "value", "default", "level", "description", "type"], [
                ["key": "NETWORK_POLICY", "value": "OFFICE_ONLY", "level": "USER", "type": "STRING"],
            ]),
        ])
        let description = try await SnowflakeUserCatalog.describe("jane.doe", session: session)
        #expect(description.value("DISPLAY_NAME") == "Jane" && description.value("COMMENT") == nil && description.properties.first?.description == "Name")
        #expect(description.publicKey(.first)?.key == "MIIBIjANBg" && description.publicKey(.first)?.fingerprint == "SHA256:abc=" && description.publicKey(.second) == nil)
        let policy = try await SnowflakeUserCatalog.networkPolicy(of: "jane.doe", session: session)
        #expect(policy == "OFFICE_ONLY")

        let user = SnowflakeUser(name: "jane.doe", loginName: "JANE", displayName: "J", email: "jane@example.com", typeText: "PERSON")
        let draft = SnowflakeUserDraft(user: user, description: description, networkPolicy: policy)
        #expect(draft.name == "jane.doe" && draft.displayName == "Jane" && draft.middleName == "Q" && draft.email == "jane@example.com" && draft.type == .person)
        #expect(draft.mustChangePassword && !draft.isDisabled && draft.defaultRole == "ANALYST" && draft.secondaryRoles == .primaryOnly)
        #expect(draft.publicKey == "MIIBIjANBg" && draft.publicKey2.isEmpty && draft.networkPolicy == "OFFICE_ONLY")
    }

    @Test("A network policy set on the account rather than the user isn't the user's; a role that can't see it gets none")
    func networkPolicyLevels() async throws {
        let session = SnowflakeCanned.session([
            "SHOW PARAMETERS LIKE 'NETWORK_POLICY' IN USER JANE": SnowflakeCanned.show(["key", "value", "default", "level", "description", "type"], [
                ["key": "NETWORK_POLICY", "value": "CORP", "level": "ACCOUNT"],
            ]),
        ])
        #expect(try await SnowflakeUserCatalog.networkPolicy(of: "JANE", session: session) == nil)
        #expect(try await SnowflakeUserCatalog.networkPolicy(of: "BOB", session: session) == nil)
    }

    @Test("CREATE USER: each property set on a line of its own, names quoted as Snowflake needs, the password hidden in the review")
    func create() {
        var draft = SnowflakeUserDraft()
        draft.name = "JANE"
        draft.loginName = "jane@example.com"
        draft.displayName = "Jane Doe"
        draft.firstName = "Jane"
        draft.lastName = "O'Doe"
        draft.email = "jane@example.com"
        draft.password = "s3cret'pw"
        draft.mustChangePassword = true
        draft.defaultWarehouse = "COMPUTE_WH"
        draft.defaultNamespace = "SHOP.Sales Team"
        draft.defaultRole = "analyst"
        draft.secondaryRoles = .all
        draft.daysToExpiry = "30"
        draft.networkPolicy = "OFFICE_ONLY"
        draft.comment = "Joined in May"
        let change = SnowflakeUserSQL.create(draft)
        #expect(change.statements == ["""
            CREATE USER JANE
              LOGIN_NAME = 'jane@example.com'
              DISPLAY_NAME = 'Jane Doe'
              FIRST_NAME = 'Jane'
              LAST_NAME = 'O''Doe'
              EMAIL = 'jane@example.com'
              TYPE = PERSON
              PASSWORD = 's3cret''pw'
              MUST_CHANGE_PASSWORD = TRUE
              DAYS_TO_EXPIRY = 30
              DEFAULT_WAREHOUSE = COMPUTE_WH
              DEFAULT_NAMESPACE = SHOP."Sales Team"
              DEFAULT_ROLE = "analyst"
              DEFAULT_SECONDARY_ROLES = ('ALL')
              NETWORK_POLICY = OFFICE_ONLY
              COMMENT = 'Joined in May'
            """])
        #expect(change.secrets == ["'s3cret''pw'"])
        #expect(change.redactedStatements[0].contains("PASSWORD = '••••••••'") && !change.redactedStatements[0].contains("s3cret"))
        #expect(draft.problem == nil)
    }

    @Test("A service user: no password, names or must-change; the form says what it can't have")
    func serviceUser() throws {
        var draft = SnowflakeUserDraft()
        draft.name = "LOADER"
        draft.type = .service
        draft.firstName = "Ignored"
        draft.publicKey = try SnowflakeUserPublicKey(pasted: Self.publicKeyPEM).body
        let change = SnowflakeUserSQL.create(draft)
        #expect(change.statements.first?.hasPrefix("CREATE USER LOADER\n  TYPE = SERVICE\n  RSA_PUBLIC_KEY = 'MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAnDRZ") == true)
        #expect(change.statements.first?.contains("FIRST_NAME") == false && change.secrets.isEmpty)
        #expect(draft.problem == "A service user has no first, middle or last name.")
        draft.firstName = ""
        draft.password = "pw"
        #expect(draft.problem == "A service user signs in with a key pair or a token, never a password.")
        draft.type = .legacyService
        #expect(draft.problem == nil && SnowflakeUserSQL.create(draft).statements[0].contains("PASSWORD = 'pw'")
            && !SnowflakeUserSQL.create(draft).statements[0].contains("MUST_CHANGE_PASSWORD"))
        draft.name = " "
        #expect(draft.problem == "Type the user’s name.")
        draft.name = "X"
        draft.daysToExpiry = "soon"
        #expect(draft.problem == "Days to expiry is a whole number of days.")
    }

    @Test("ALTER USER: one SET with what changed, one UNSET with what was cleared, then RENAME TO; nothing changed is no statement")
    func alter() {
        var original = SnowflakeUserDraft()
        original.name = "JANE"
        original.displayName = "Jane"
        original.email = "jane@example.com"
        original.comment = "Old"
        original.defaultRole = "ANALYST"
        original.secondaryRoles = .all
        original.daysToExpiry = "10"
        #expect(SnowflakeUserSQL.alter(original, to: original).isEmpty)
        var draft = original
        draft.name = "JANE_DOE"
        draft.displayName = "Jane Doe"
        draft.email = ""
        draft.comment = ""
        draft.defaultRole = "SYSADMIN"
        draft.secondaryRoles = .primaryOnly
        draft.daysToExpiry = ""
        draft.isDisabled = true
        draft.password = "n3w"
        draft.mustChangePassword = true
        let change = SnowflakeUserSQL.alter(original, to: draft)
        #expect(change.statements == [
            "ALTER USER JANE SET\n  DISPLAY_NAME = 'Jane Doe'\n  PASSWORD = 'n3w'\n  MUST_CHANGE_PASSWORD = TRUE\n  DISABLED = TRUE\n  DEFAULT_ROLE = SYSADMIN\n  DEFAULT_SECONDARY_ROLES = ()",
            "ALTER USER JANE UNSET EMAIL, DAYS_TO_EXPIRY, COMMENT",
            "ALTER USER JANE RENAME TO JANE_DOE",
        ])
        #expect(change.secrets == ["'n3w'"] && change.redactedStatements[0].contains("PASSWORD = '••••••••'"))

        var service = original
        service.type = .service
        service.secondaryRoles = nil
        #expect(SnowflakeUserSQL.alter(original, to: service).statements == ["ALTER USER JANE SET\n  TYPE = SERVICE", "ALTER USER JANE UNSET DEFAULT_SECONDARY_ROLES"])
    }

    @Test("Drop, disable, unlock, set a password, set and remove a public key")
    func smallChanges() throws {
        #expect(SnowflakeUserSQL.drop("jane") == "DROP USER \"jane\"")
        #expect(SnowflakeUserSQL.setDisabled("JANE", true) == "ALTER USER JANE SET DISABLED = TRUE")
        #expect(SnowflakeUserSQL.setDisabled("JANE", false) == "ALTER USER JANE SET DISABLED = FALSE")
        #expect(SnowflakeUserSQL.unlock("JANE") == "ALTER USER JANE SET MINS_TO_UNLOCK = 0")
        #expect(SnowflakeUserSQL.rename("JANE", to: "Jane") == "ALTER USER JANE RENAME TO \"Jane\"")
        let password = SnowflakeUserSQL.setPassword("JANE", "a\\b", mustChange: true)
        #expect(password.statements == ["ALTER USER JANE SET PASSWORD = 'a\\\\b' MUST_CHANGE_PASSWORD = TRUE"] && password.secrets == ["'a\\\\b'"])
        #expect(password.redactedStatements == ["ALTER USER JANE SET PASSWORD = '••••••••' MUST_CHANGE_PASSWORD = TRUE"])
        let key = try SnowflakeUserPublicKey(pasted: Self.publicKeyPEM)
        #expect(SnowflakeUserSQL.setPublicKey("JANE", slot: .second, key: key) == "ALTER USER JANE SET RSA_PUBLIC_KEY_2 = '" + key.body + "'")
        #expect(SnowflakeUserSQL.setPublicKey("JANE", slot: .first, key: nil) == "ALTER USER JANE UNSET RSA_PUBLIC_KEY")
    }

    @Test("A pasted public key: PEM, PKCS #1 or bare base64 give Snowflake's base64 and fingerprint; private keys, weak and non-RSA keys are refused")
    func publicKeys() throws {
        let key = try SnowflakeUserPublicKey(pasted: "  " + Self.publicKeyPEM + "\n")
        #expect(key.fingerprint == Self.publicKeyFingerprint && key.bits == 2048 && key.body.hasPrefix("MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAnDRZ"))
        #expect(!key.body.contains("\n") && SnowflakeUserPublicKey.fingerprint(ofBody: key.body) == Self.publicKeyFingerprint)
        let pkcs1 = try SnowflakeUserPublicKey(pasted: Self.rsaPublicKeyPEM)
        #expect(pkcs1.body == key.body && pkcs1.fingerprint == Self.publicKeyFingerprint)
        let bare = try SnowflakeUserPublicKey(pasted: key.body)
        #expect(bare == key)

        func problem(_ text: String) -> String? {
            do {
                _ = try SnowflakeUserPublicKey(pasted: text)
                return nil
            } catch {
                return error.message
            }
        }
        #expect(problem("-----BEGIN PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY-----")?.hasPrefix("That’s a private key.") == true)
        #expect(problem("""
            -----BEGIN PUBLIC KEY-----
            MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQC2eqV4aUsqNU18kmprnMU+ha3q
            wmKw5b/8F3UuTQFxJDUpVDN/c8/+R7TcE7kby8HydSeZk78JIXx8zW4G2kV++/UP
            biUmAEtipifAV2q9bc9Dp2iXmgisytcrNdfqD3Dru0hGBDeoj8By/8leDTkM03OB
            100yWEyKUdFcVLIlFQIDAQAB
            -----END PUBLIC KEY-----
            """) == "That’s a 1024-bit RSA key, which is too weak. Snowflake’s key-pair sign-in takes an RSA key of 2048 bits or more.")
        #expect(problem("""
            -----BEGIN PUBLIC KEY-----
            MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE02XhZ37z8f/pMQFWTQWJtHozu/dL
            lAz7DAB9ZYjrGuX6c3HyARgSdp6LXTSLGeEgT+3pS4p+7+o7x6PymD5FwQ==
            -----END PUBLIC KEY-----
            """)?.hasPrefix("That public key isn’t an RSA key.") == true)
        #expect(problem("hello there")?.hasPrefix("That isn’t a public key") == true)
        #expect(problem("aGVsbG8=")?.hasPrefix("That public key couldn’t be read") == true)
        #expect(problem("")?.hasPrefix("Paste the user’s public key") == true)
    }

    @Test("Programmatic access tokens: listed without their secrets, added with a role, days and a comment (the secret read once from the result), removed")
    func tokens() async throws {
        let session = SnowflakeCanned.session([
            "SHOW USER PROGRAMMATIC ACCESS TOKENS FOR USER JANE": SnowflakeCanned.show(
                ["name", "user_name", "role_restriction", "expires_at", "status", "comment", "created_on", "created_by", "mins_to_bypass_required_network_policy"], [
                    ["name": "NIGHTLY", "user_name": "JANE", "role_restriction": "LOADING", "expires_at": "2027-01-05 10:00:00.000 -0800", "status": "ACTIVE",
                     "comment": "Loads", "created_by": "USERADMIN"],
                    ["name": "CI", "user_name": "JANE", "status": "EXPIRED"],
                ]),
        ])
        let tokens = try await SnowflakeUserCatalog.tokens(of: "JANE", session: session)
        #expect(tokens.map(\.name) == ["CI", "NIGHTLY"] && tokens[1].roleRestriction == "LOADING" && tokens[1].isActive && !tokens[0].isActive)
        #expect(tokens[1].comment == "Loads" && tokens[1].createdBy == "USERADMIN" && tokens[1].expiresAt.hasPrefix("2027-01-05"))
        #expect(try await SnowflakeUserCatalog.tokens(of: "BOB", session: session).isEmpty)

        #expect(SnowflakeUserSQL.addToken(user: "JANE", name: "nightly", roleRestriction: "LOADING", daysToExpiry: 30, comment: "Jane's loads")
            == "ALTER USER JANE ADD PROGRAMMATIC ACCESS TOKEN \"nightly\" ROLE_RESTRICTION = 'LOADING' DAYS_TO_EXPIRY = 30 COMMENT = 'Jane''s loads'")
        #expect(SnowflakeUserSQL.addToken(user: "JANE", name: "CI") == "ALTER USER JANE ADD PROGRAMMATIC ACCESS TOKEN CI")
        #expect(SnowflakeUserSQL.removeToken(user: "JANE", name: "CI") == "ALTER USER JANE REMOVE PROGRAMMATIC ACCESS TOKEN CI")
        let text = RelationalColumnType(name: "VARCHAR", category: .text)
        let result = RelationalResult(columns: [RelationalColumn(name: "token_name", type: text), RelationalColumn(name: "token_secret", type: text)],
                                      rows: [["CI", "eyJraWQiOi.secret"]], rowsAffected: nil, summary: "")
        #expect(SnowflakeUserToken.secret(from: result)?.name == "CI" && SnowflakeUserToken.secret(from: result)?.secret == "eyJraWQiOi.secret")
        #expect(SnowflakeUserToken.secret(from: RelationalResult(columns: [], rows: [], rowsAffected: nil, summary: "")) == nil)
    }
}
