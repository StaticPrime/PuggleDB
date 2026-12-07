import CryptoKit
import Foundation

/// What a user is to Snowflake (its TYPE): a person, a service (no password, no first, middle or last name, no MFA), or
/// a legacy service (a service that may still sign in with a password, which Snowflake is phasing out). A user whose
/// TYPE isn't set is taken for a person.
public enum SnowflakeUserType: String, Hashable, Sendable, CaseIterable, Identifiable {
    case person = "PERSON"
    case service = "SERVICE"
    case legacyService = "LEGACY_SERVICE"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .person: "Person"
        case .service: "Service"
        case .legacyService: "Legacy service"
        }
    }

    /// Whether it may sign in with a password.
    public var takesPassword: Bool { self != .service }

    /// Whether it has a first, middle and last name, must-change-password and MFA's bypass: a person's.
    public var isPerson: Bool { self == .person }
}

/// A user, as SHOW USERS lists it. A role that neither owns the user nor has MANAGE GRANTS sees only its name
/// (`isPartial`).
public struct SnowflakeUser: Hashable, Sendable, Identifiable {
    public var name: String
    public var loginName: String
    public var displayName: String
    public var firstName: String
    public var lastName: String
    public var email: String
    public var comment: String
    /// Its TYPE as Snowflake writes it ("PERSON", "SERVICE"…); empty when it isn't set.
    public var typeText: String
    public var isDisabled: Bool
    public var mustChangePassword: Bool
    /// Snowflake has locked it (after five failed sign-ins in a row, for a while).
    public var isLockedBySnowflake: Bool
    /// Minutes until the lock after failed sign-ins lifts; nil or 0 when it isn't locked.
    public var minsToUnlock: Int?
    /// When the lock lifts, as SHOW writes it.
    public var lockedUntil: String
    /// Days until it expires, as SHOW writes it ("29.99"); empty when it doesn't.
    public var daysToExpiry: String
    public var expiresAt: String
    public var defaultWarehouse: String
    public var defaultNamespace: String
    public var defaultRole: String
    /// As SHOW writes it: `["ALL"]`, `[]`; empty when it isn't set.
    public var defaultSecondaryRoles: String
    public var owner: String
    public var createdOn: String
    public var lastSuccessLogin: String
    public var hasPassword: Bool
    public var hasRSAPublicKey: Bool
    public var hasMFA: Bool
    public var hasProgrammaticAccessToken: Bool
    /// SHOW USERS gave little more than its name (no login name, no owner): the session's role can't see the rest.
    public var isPartial: Bool

    public init(name: String, loginName: String = "", displayName: String = "", firstName: String = "", lastName: String = "", email: String = "",
                comment: String = "", typeText: String = "", isDisabled: Bool = false, mustChangePassword: Bool = false, isLockedBySnowflake: Bool = false,
                minsToUnlock: Int? = nil, lockedUntil: String = "", daysToExpiry: String = "", expiresAt: String = "", defaultWarehouse: String = "",
                defaultNamespace: String = "", defaultRole: String = "", defaultSecondaryRoles: String = "", owner: String = "", createdOn: String = "",
                lastSuccessLogin: String = "", hasPassword: Bool = false, hasRSAPublicKey: Bool = false, hasMFA: Bool = false,
                hasProgrammaticAccessToken: Bool = false, isPartial: Bool = false) {
        self.name = name
        self.loginName = loginName
        self.displayName = displayName
        self.firstName = firstName
        self.lastName = lastName
        self.email = email
        self.comment = comment
        self.typeText = typeText
        self.isDisabled = isDisabled
        self.mustChangePassword = mustChangePassword
        self.isLockedBySnowflake = isLockedBySnowflake
        self.minsToUnlock = minsToUnlock
        self.lockedUntil = lockedUntil
        self.daysToExpiry = daysToExpiry
        self.expiresAt = expiresAt
        self.defaultWarehouse = defaultWarehouse
        self.defaultNamespace = defaultNamespace
        self.defaultRole = defaultRole
        self.defaultSecondaryRoles = defaultSecondaryRoles
        self.owner = owner
        self.createdOn = createdOn
        self.lastSuccessLogin = lastSuccessLogin
        self.hasPassword = hasPassword
        self.hasRSAPublicKey = hasRSAPublicKey
        self.hasMFA = hasMFA
        self.hasProgrammaticAccessToken = hasProgrammaticAccessToken
        self.isPartial = isPartial
    }

    public var id: String { name }

    /// Its TYPE; nil when it isn't set (a person, to Snowflake) or is one PuggleDB doesn't know.
    public var type: SnowflakeUserType? { SnowflakeUserType(rawValue: typeText.uppercased()) }

    /// Whether it's a service: a SERVICE or LEGACY_SERVICE user.
    public var isService: Bool { type == .service || type == .legacyService }

    /// Locked out for now: after failed sign-ins, or by Snowflake.
    public var isLocked: Bool { (minsToUnlock ?? 0) > 0 || isLockedBySnowflake }

    /// Whether its days ran out.
    public var isExpired: Bool { daysToExpiry.hasPrefix("-") }

    /// Whether its default secondary roles are all its roles (`["ALL"]`); nil when SHOW didn't say.
    public var usesAllSecondaryRoles: Bool? {
        let text = defaultSecondaryRoles.uppercased().filter { !$0.isWhitespace }
        if text.isEmpty { return nil }
        return text.contains("ALL")
    }

    public var grantee: SnowflakeGrantee { .user(name) }

    init?(_ row: SnowflakeShowRow) {
        guard !row.name.isEmpty else { return nil }
        let text = { (column: String) in row.text(column) ?? "" }
        self.init(name: row.name, loginName: text("login_name"), displayName: text("display_name"), firstName: text("first_name"), lastName: text("last_name"),
                  email: text("email"), comment: text("comment"), typeText: text("type"), isDisabled: row.flag("disabled"),
                  mustChangePassword: row.flag("must_change_password"), isLockedBySnowflake: row.flag("snowflake_lock"),
                  minsToUnlock: row.int64("mins_to_unlock").map(Int.init), lockedUntil: text("locked_until_time"), daysToExpiry: text("days_to_expiry"),
                  expiresAt: text("expires_at_time"), defaultWarehouse: text("default_warehouse"), defaultNamespace: text("default_namespace"),
                  defaultRole: text("default_role"), defaultSecondaryRoles: text("default_secondary_roles"), owner: text("owner"),
                  createdOn: text("created_on"), lastSuccessLogin: text("last_success_login"), hasPassword: row.flag("has_password"),
                  hasRSAPublicKey: row.flag("has_rsa_public_key"), hasMFA: row.flag("has_mfa"), hasProgrammaticAccessToken: row.flag("has_pat"),
                  isPartial: row.text("login_name") == nil && row.text("owner") == nil)
    }
}

/// One property DESCRIBE USER lists: its value, its default and what it is.
public struct SnowflakeUserProperty: Hashable, Sendable, Identifiable {
    /// "DISPLAY_NAME", "RSA_PUBLIC_KEY_FP".
    public var name: String
    /// Nil when it isn't set (DESCRIBE writes `null`).
    public var value: String?
    public var defaultValue: String?
    public var description: String

    public init(name: String, value: String?, defaultValue: String? = nil, description: String = "") {
        self.name = name
        self.value = value
        self.defaultValue = defaultValue
        self.description = description
    }

    public var id: String { name }
}

/// What DESCRIBE USER says of a user: every property, with the two public keys and their fingerprints among them.
public struct SnowflakeUserDescription: Hashable, Sendable {
    public var properties: [SnowflakeUserProperty]

    public init(properties: [SnowflakeUserProperty]) {
        self.properties = properties
    }

    /// A property's value; nil when it isn't set.
    public func value(_ name: String) -> String? {
        properties.first { $0.name == name }?.value
    }

    /// A public key slot's key (its base64, as set) and Snowflake's fingerprint of it; nil when the slot is empty.
    public func publicKey(_ slot: SnowflakeUserKeySlot) -> (key: String, fingerprint: String)? {
        guard let key = value(slot.property) else { return nil }
        return (key, value(slot.property + "_FP") ?? "")
    }

    init(rows: [SnowflakeShowRow]) {
        func text(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty, value.lowercased() != "null" else { return nil }
            return value
        }
        properties = rows.compactMap { row in
            guard let name = text(row["property"]) else { return nil }
            return SnowflakeUserProperty(name: name.uppercased(), value: text(row["value"]), defaultValue: text(row["default"]),
                                         description: text(row["description"]) ?? "")
        }
    }
}

/// A user's two public key slots: the second lets a new key be set while the old one still signs in.
public enum SnowflakeUserKeySlot: Int, Hashable, Sendable, CaseIterable, Identifiable {
    case first = 1
    case second = 2

    public var id: Self { self }

    /// "RSA_PUBLIC_KEY", "RSA_PUBLIC_KEY_2".
    public var property: String { self == .first ? "RSA_PUBLIC_KEY" : "RSA_PUBLIC_KEY_2" }

    public var title: String { self == .first ? "Public key 1" : "Public key 2" }
}

/// Whether a user's sessions have their secondary roles: all the roles granted to it (`('ALL')`), or none (`()`).
public enum SnowflakeSecondaryRoles: String, Hashable, Sendable, CaseIterable, Identifiable {
    /// `('ALL')`: every role granted to the user is active beside its primary role.
    case all
    /// `()`: only the primary role.
    case primaryOnly

    public var id: Self { self }

    var sql: String { self == .all ? "('ALL')" : "()" }
}

/// A user as the user form edits it: the properties CREATE USER and ALTER USER set. Names (the user's, its default
/// role, warehouse and namespace, its network policy) are as Snowflake keeps them; texts are as typed. An empty text
/// leaves a property unset.
public struct SnowflakeUserDraft: Hashable, Sendable {
    public var name = ""
    public var loginName = ""
    public var displayName = ""
    public var firstName = ""
    public var middleName = ""
    public var lastName = ""
    public var email = ""
    public var comment = ""
    /// Nil leaves TYPE unset (a person, to Snowflake).
    public var type: SnowflakeUserType? = .person
    /// A new password; empty sets none (and keeps an existing user's).
    public var password = ""
    public var mustChangePassword = false
    public var isDisabled = false
    public var defaultWarehouse = ""
    /// A database, or a database and a schema joined with a dot: "SHOP", "SHOP.PUBLIC".
    public var defaultNamespace = ""
    public var defaultRole = ""
    /// Nil leaves it as it is (all roles, for a new user).
    public var secondaryRoles: SnowflakeSecondaryRoles?
    /// Whole days until the user expires, as typed; empty for none.
    public var daysToExpiry = ""
    public var networkPolicy = ""
    /// The public keys, as Snowflake takes them (base64, no PEM lines); empty for none.
    public var publicKey = ""
    public var publicKey2 = ""

    public init() {}

    /// The draft of an existing user, from SHOW USERS' row, DESCRIBE USER and its network policy.
    public init(user: SnowflakeUser, description: SnowflakeUserDescription?, networkPolicy: String?) {
        name = user.name
        loginName = description?.value("LOGIN_NAME") ?? user.loginName
        displayName = description?.value("DISPLAY_NAME") ?? user.displayName
        firstName = description?.value("FIRST_NAME") ?? user.firstName
        middleName = description?.value("MIDDLE_NAME") ?? ""
        lastName = description?.value("LAST_NAME") ?? user.lastName
        email = description?.value("EMAIL") ?? user.email
        comment = description?.value("COMMENT") ?? user.comment
        type = SnowflakeUserType(rawValue: (description?.value("TYPE") ?? user.typeText).uppercased())
        mustChangePassword = description?.value("MUST_CHANGE_PASSWORD").map { $0.lowercased() == "true" } ?? user.mustChangePassword
        isDisabled = description?.value("DISABLED").map { $0.lowercased() == "true" } ?? user.isDisabled
        defaultWarehouse = description?.value("DEFAULT_WAREHOUSE") ?? user.defaultWarehouse
        defaultNamespace = description?.value("DEFAULT_NAMESPACE") ?? user.defaultNamespace
        defaultRole = description?.value("DEFAULT_ROLE") ?? user.defaultRole
        let secondary = (description?.value("DEFAULT_SECONDARY_ROLES") ?? user.defaultSecondaryRoles).uppercased().filter { !$0.isWhitespace }
        secondaryRoles = secondary.isEmpty ? nil : secondary.contains("ALL") ? .all : .primaryOnly
        self.networkPolicy = networkPolicy ?? ""
        publicKey = description?.publicKey(.first)?.key ?? ""
        publicKey2 = description?.publicKey(.second)?.key ?? ""
    }

    /// Whether the user is a person, to Snowflake: TYPE is PERSON or isn't set.
    public var isPerson: Bool { type == nil || type == .person }

    /// Whether it may have a password: not a SERVICE user.
    public var takesPassword: Bool { type != .service }

    /// What's wrong with it, as a sentence; nil when it can be made.
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Type the user’s name." }
        if !daysToExpiry.isEmpty, Int(daysToExpiry).map({ $0 < 0 }) ?? true { return "Days to expiry is a whole number of days." }
        if !isPerson, !(firstName + middleName + lastName).isEmpty { return "A service user has no first, middle or last name." }
        if !takesPassword, !password.isEmpty { return "A service user signs in with a key pair or a token, never a password." }
        for (name, label) in [(defaultRole, "default role"), (defaultWarehouse, "default warehouse"), (networkPolicy, "network policy")]
            where name.contains("\"") {
            return "The \(label) can’t have a double quote in its name."
        }
        return nil
    }
}

/// A change to users: its statements, and the string literals among them that hold a password, which a review shows
/// hidden (`redactedStatements`).
public struct SnowflakeUserChange: Hashable, Sendable {
    public var statements: [String]
    /// The literals that hold a password (`'…'`, as written).
    public var secrets: [String]

    public init(statements: [String], secrets: [String] = []) {
        self.statements = statements
        self.secrets = secrets
    }

    /// What a review shows: each password as `'••••••••'`.
    public var redactedStatements: [String] {
        let secrets = secrets.filter { !$0.isEmpty }.sorted { $0.utf8.count > $1.utf8.count }
        return statements.map { statement in
            secrets.reduce(statement) { $0.replacingOccurrences(of: $1, with: Self.hidden, options: .literal) }
        }
    }

    /// How a password shows in a review.
    public static let hidden = "'••••••••'"

    public var isEmpty: Bool { statements.isEmpty }
}

// MARK: SQL

/// The statements that make, change and drop users.
public enum SnowflakeUserSQL {
    /// `CREATE USER JANE` with each property the draft sets, a line each.
    public static func create(_ draft: SnowflakeUserDraft) -> SnowflakeUserChange {
        var lines: [String] = []
        var secrets: [String] = []
        func text(_ property: String, _ value: String) {
            if !value.isEmpty { lines.append(property + " = " + SnowflakeNames.literal(value)) }
        }
        text("LOGIN_NAME", draft.loginName)
        text("DISPLAY_NAME", draft.displayName)
        if draft.isPerson {
            text("FIRST_NAME", draft.firstName)
            text("MIDDLE_NAME", draft.middleName)
            text("LAST_NAME", draft.lastName)
        }
        text("EMAIL", draft.email)
        if let type = draft.type { lines.append("TYPE = " + type.rawValue) }
        if draft.takesPassword, !draft.password.isEmpty {
            let literal = SnowflakeNames.literal(draft.password)
            secrets.append(literal)
            lines.append("PASSWORD = " + literal)
            if draft.isPerson { lines.append("MUST_CHANGE_PASSWORD = " + (draft.mustChangePassword ? "TRUE" : "FALSE")) }
        }
        if draft.isDisabled { lines.append("DISABLED = TRUE") }
        if let days = Int(draft.daysToExpiry) { lines.append("DAYS_TO_EXPIRY = \(days)") }
        if !draft.defaultWarehouse.isEmpty { lines.append("DEFAULT_WAREHOUSE = " + SnowflakeNames.quoted(draft.defaultWarehouse)) }
        if !draft.defaultNamespace.isEmpty { lines.append("DEFAULT_NAMESPACE = " + namespace(draft.defaultNamespace)) }
        if !draft.defaultRole.isEmpty { lines.append("DEFAULT_ROLE = " + SnowflakeNames.quoted(draft.defaultRole)) }
        if let roles = draft.secondaryRoles { lines.append("DEFAULT_SECONDARY_ROLES = " + roles.sql) }
        text("RSA_PUBLIC_KEY", draft.publicKey)
        text("RSA_PUBLIC_KEY_2", draft.publicKey2)
        if !draft.networkPolicy.isEmpty { lines.append("NETWORK_POLICY = " + SnowflakeNames.quoted(draft.networkPolicy)) }
        text("COMMENT", draft.comment)
        let statement = "CREATE USER " + SnowflakeNames.quoted(draft.name) + lines.map { "\n  " + $0 }.joined()
        return SnowflakeUserChange(statements: [statement], secrets: secrets)
    }

    /// The statements that take a user from `original` to `draft`: one ALTER USER … SET with what changed, one UNSET with
    /// what was cleared, then RENAME TO when the name changed. A password typed is set; none keeps the old one.
    public static func alter(_ original: SnowflakeUserDraft, to draft: SnowflakeUserDraft) -> SnowflakeUserChange {
        var sets: [String] = []
        var unsets: [String] = []
        var secrets: [String] = []
        func text(_ property: String, _ old: String, _ new: String) {
            guard old != new else { return }
            if new.isEmpty { unsets.append(property) } else { sets.append(property + " = " + SnowflakeNames.literal(new)) }
        }
        func name(_ property: String, _ old: String, _ new: String, _ sql: (String) -> String = SnowflakeNames.quoted) {
            guard old != new else { return }
            if new.isEmpty { unsets.append(property) } else { sets.append(property + " = " + sql(new)) }
        }
        text("LOGIN_NAME", original.loginName, draft.loginName)
        text("DISPLAY_NAME", original.displayName, draft.displayName)
        if original.type != draft.type {
            if let type = draft.type { sets.append("TYPE = " + type.rawValue) } else { unsets.append("TYPE") }
        }
        text("FIRST_NAME", original.firstName, draft.isPerson ? draft.firstName : "")
        text("MIDDLE_NAME", original.middleName, draft.isPerson ? draft.middleName : "")
        text("LAST_NAME", original.lastName, draft.isPerson ? draft.lastName : "")
        text("EMAIL", original.email, draft.email)
        if draft.takesPassword, !draft.password.isEmpty {
            let literal = SnowflakeNames.literal(draft.password)
            secrets.append(literal)
            sets.append("PASSWORD = " + literal)
        }
        if draft.isPerson, original.mustChangePassword != draft.mustChangePassword || (!draft.password.isEmpty && draft.mustChangePassword) {
            sets.append("MUST_CHANGE_PASSWORD = " + (draft.mustChangePassword ? "TRUE" : "FALSE"))
        }
        if original.isDisabled != draft.isDisabled { sets.append("DISABLED = " + (draft.isDisabled ? "TRUE" : "FALSE")) }
        if original.daysToExpiry != draft.daysToExpiry {
            if let days = Int(draft.daysToExpiry) { sets.append("DAYS_TO_EXPIRY = \(days)") } else { unsets.append("DAYS_TO_EXPIRY") }
        }
        name("DEFAULT_WAREHOUSE", original.defaultWarehouse, draft.defaultWarehouse)
        name("DEFAULT_NAMESPACE", original.defaultNamespace, draft.defaultNamespace, namespace)
        name("DEFAULT_ROLE", original.defaultRole, draft.defaultRole)
        if original.secondaryRoles != draft.secondaryRoles {
            if let roles = draft.secondaryRoles { sets.append("DEFAULT_SECONDARY_ROLES = " + roles.sql) } else { unsets.append("DEFAULT_SECONDARY_ROLES") }
        }
        text("RSA_PUBLIC_KEY", original.publicKey, draft.publicKey)
        text("RSA_PUBLIC_KEY_2", original.publicKey2, draft.publicKey2)
        name("NETWORK_POLICY", original.networkPolicy, draft.networkPolicy)
        text("COMMENT", original.comment, draft.comment)
        let user = SnowflakeNames.quoted(original.name)
        var statements: [String] = []
        if !sets.isEmpty { statements.append("ALTER USER " + user + " SET" + sets.map { "\n  " + $0 }.joined()) }
        if !unsets.isEmpty { statements.append("ALTER USER " + user + " UNSET " + unsets.joined(separator: ", ")) }
        if !draft.name.isEmpty, draft.name != original.name { statements.append(rename(original.name, to: draft.name)) }
        return SnowflakeUserChange(statements: statements, secrets: secrets)
    }

    /// `ALTER USER JANE RENAME TO JANE_DOE`.
    public static func rename(_ name: String, to newName: String) -> String {
        "ALTER USER " + SnowflakeNames.quoted(name) + " RENAME TO " + SnowflakeNames.quoted(newName)
    }

    /// `DROP USER JANE`.
    public static func drop(_ name: String) -> String {
        "DROP USER " + SnowflakeNames.quoted(name)
    }

    /// `ALTER USER JANE SET DISABLED = TRUE` (or FALSE): a disabled user can't sign in, and its sessions end.
    public static func setDisabled(_ name: String, _ disabled: Bool) -> String {
        "ALTER USER " + SnowflakeNames.quoted(name) + " SET DISABLED = " + (disabled ? "TRUE" : "FALSE")
    }

    /// `ALTER USER JANE SET MINS_TO_UNLOCK = 0`: lifts the lock Snowflake puts on a user after failed sign-ins.
    public static func unlock(_ name: String) -> String {
        "ALTER USER " + SnowflakeNames.quoted(name) + " SET MINS_TO_UNLOCK = 0"
    }

    /// `ALTER USER JANE SET PASSWORD = '…' MUST_CHANGE_PASSWORD = TRUE`, its password among the secrets.
    public static func setPassword(_ name: String, _ password: String, mustChange: Bool?) -> SnowflakeUserChange {
        let literal = SnowflakeNames.literal(password)
        let statement = "ALTER USER " + SnowflakeNames.quoted(name) + " SET PASSWORD = " + literal
            + (mustChange.map { " MUST_CHANGE_PASSWORD = " + ($0 ? "TRUE" : "FALSE") } ?? "")
        return SnowflakeUserChange(statements: [statement], secrets: [literal])
    }

    /// `ALTER USER JANE SET RSA_PUBLIC_KEY = 'MIIB…'`, or `UNSET RSA_PUBLIC_KEY` to remove the slot's key.
    public static func setPublicKey(_ name: String, slot: SnowflakeUserKeySlot, key: SnowflakeUserPublicKey?) -> String {
        let user = "ALTER USER " + SnowflakeNames.quoted(name)
        guard let key else { return user + " UNSET " + slot.property }
        return user + " SET " + slot.property + " = " + SnowflakeNames.literal(key.body)
    }

    /// `ALTER USER JANE ADD PROGRAMMATIC ACCESS TOKEN CI ROLE_RESTRICTION = 'ANALYST' DAYS_TO_EXPIRY = 30 COMMENT = '…'`:
    /// its result's row has the token's secret, which no other statement shows again.
    public static func addToken(user: String, name: String, roleRestriction: String = "", daysToExpiry: Int? = nil, comment: String = "") -> String {
        var sql = "ALTER USER " + SnowflakeNames.quoted(user) + " ADD PROGRAMMATIC ACCESS TOKEN " + SnowflakeNames.quoted(name)
        if !roleRestriction.isEmpty { sql += " ROLE_RESTRICTION = " + SnowflakeNames.literal(roleRestriction) }
        if let daysToExpiry { sql += " DAYS_TO_EXPIRY = \(daysToExpiry)" }
        if !comment.isEmpty { sql += " COMMENT = " + SnowflakeNames.literal(comment) }
        return sql
    }

    /// `ALTER USER JANE REMOVE PROGRAMMATIC ACCESS TOKEN CI`: the token stops working at once.
    public static func removeToken(user: String, name: String) -> String {
        "ALTER USER " + SnowflakeNames.quoted(user) + " REMOVE PROGRAMMATIC ACCESS TOKEN " + SnowflakeNames.quoted(name)
    }

    /// `DESCRIBE USER JANE`.
    public static func describe(_ name: String) -> String { "DESCRIBE USER " + SnowflakeNames.quoted(name) }

    /// `SHOW PARAMETERS LIKE 'NETWORK_POLICY' IN USER JANE`.
    public static func showNetworkPolicy(of name: String) -> String { "SHOW PARAMETERS LIKE 'NETWORK_POLICY' IN USER " + SnowflakeNames.quoted(name) }

    /// `SHOW USER PROGRAMMATIC ACCESS TOKENS FOR USER JANE`.
    public static func showTokens(of name: String) -> String { "SHOW USER PROGRAMMATIC ACCESS TOKENS FOR USER " + SnowflakeNames.quoted(name) }

    /// A namespace as DEFAULT_NAMESPACE takes it: `SHOP`, `SHOP.PUBLIC`, each part quoted as needed.
    static func namespace(_ text: String) -> String {
        SnowflakeNames.qualified(text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).map(String.init))
    }
}

// MARK: Reading

/// Reads users with SHOW and DESCRIBE, which need no warehouse.
public enum SnowflakeUserCatalog {
    /// The account's users the session's role may see, by name, read a page of 10,000 at a time.
    public static func users(session: any RelationalSession) async throws -> [SnowflakeUser] {
        try await session.withConnection(to: "") { connection in
            try await SnowflakeShowCommands.pagedRows("SHOW USERS", on: connection)
        }
        .compactMap(SnowflakeUser.init)
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Everything DESCRIBE USER says of a user.
    public static func describe(_ name: String, session: any RelationalSession) async throws -> SnowflakeUserDescription {
        SnowflakeUserDescription(rows: try await SnowflakeGrantCatalog.rows(SnowflakeUserSQL.describe(name), session: session))
    }

    /// The network policy set on the user itself; nil when there's none, or the role can't see it.
    public static func networkPolicy(of name: String, session: any RelationalSession) async throws -> String? {
        let rows = try await session.withConnection(to: "") { connection in
            try await SnowflakeShowCommands.optionalRows(SnowflakeUserSQL.showNetworkPolicy(of: name), on: connection)
        }
        guard let row = rows.first(where: { ($0["key"] ?? "").uppercased() == "NETWORK_POLICY" }), (row["level"] ?? "").uppercased() == "USER" else { return nil }
        return row.text("value")
    }

    /// The user's programmatic access tokens, by name; none when the role can't list them.
    public static func tokens(of name: String, session: any RelationalSession) async throws -> [SnowflakeUserToken] {
        try await session.withConnection(to: "") { connection in
            try await SnowflakeShowCommands.optionalRows(SnowflakeUserSQL.showTokens(of: name), on: connection)
        }
        .compactMap(SnowflakeUserToken.init)
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// MARK: Programmatic access tokens

/// A programmatic access token, as SHOW USER PROGRAMMATIC ACCESS TOKENS lists it (never its secret).
public struct SnowflakeUserToken: Hashable, Sendable, Identifiable {
    public var name: String
    public var user: String
    /// The role its sessions are limited to; empty when they have the user's roles.
    public var roleRestriction: String
    public var expiresAt: String
    /// ACTIVE, EXPIRED or DISABLED.
    public var status: String
    public var comment: String
    public var createdOn: String
    public var createdBy: String

    public init(name: String, user: String = "", roleRestriction: String = "", expiresAt: String = "", status: String = "", comment: String = "",
                createdOn: String = "", createdBy: String = "") {
        self.name = name
        self.user = user
        self.roleRestriction = roleRestriction
        self.expiresAt = expiresAt
        self.status = status
        self.comment = comment
        self.createdOn = createdOn
        self.createdBy = createdBy
    }

    public var id: String { name }

    public var isActive: Bool { status.uppercased() == "ACTIVE" }

    init?(_ row: SnowflakeShowRow) {
        guard !row.name.isEmpty else { return nil }
        self.init(name: row.name, user: row.text("user_name") ?? "", roleRestriction: row.text("role_restriction") ?? "", expiresAt: row.text("expires_at") ?? "",
                  status: row.text("status") ?? "", comment: row.text("comment") ?? "", createdOn: row.text("created_on") ?? "",
                  createdBy: row.text("created_by") ?? "")
    }

    /// The new token's name and secret from ADD PROGRAMMATIC ACCESS TOKEN's result (`token_name`, `token_secret`); nil
    /// when the result has none.
    public static func secret(from result: RelationalResult) -> (name: String, secret: String)? {
        let columns = result.columns.map { $0.name.lowercased() }
        guard let row = result.rows.first else { return nil }
        let values = SnowflakeShowRow(columns: columns, row: row)
        guard let secret = values.text("token_secret") else { return nil }
        return (values.text("token_name") ?? "", secret)
    }
}

// MARK: Public keys

/// An RSA public key pasted for a user's key-pair sign-in: read from PEM (`BEGIN PUBLIC KEY`, or PKCS #1's `BEGIN RSA
/// PUBLIC KEY`) or from its base64 alone, with the fingerprint Snowflake shows for it (`RSA_PUBLIC_KEY_FP`: SHA-256 of
/// the DER SubjectPublicKeyInfo, in base64, after `SHA256:`).
public struct SnowflakeUserPublicKey: Hashable, Sendable {
    /// The key as Snowflake takes it: the base64 of its DER SubjectPublicKeyInfo, on one line.
    public let body: String
    /// "SHA256:…".
    public let fingerprint: String
    /// The modulus's size.
    public let bits: Int

    /// Why pasted text isn't a public key Snowflake takes, in a sentence.
    public struct Problem: Error, LocalizedError, Hashable, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// Reads a pasted key. Throws a `Problem` that says what's wrong: a private key pasted by mistake, a key that isn't
    /// RSA, one under 2,048 bits, or text that isn't a key.
    public init(pasted text: String) throws(Problem) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { throw Problem(message: "Paste the user’s public key: the text of its .pub file, BEGIN PUBLIC KEY and all.") }
        if trimmed.contains("PRIVATE KEY") {
            throw Problem(message: "That’s a private key. Paste the public key (often rsa_key.pub): the private key stays with whoever signs in.")
        }
        let isPKCS1 = trimmed.contains("BEGIN RSA PUBLIC KEY")
        let base64 = trimmed.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("-----") && !$0.contains(":") }.joined()
            .filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: base64), !data.isEmpty else {
            throw Problem(message: "That isn’t a public key: paste the text of its .pub file, from -----BEGIN PUBLIC KEY----- to -----END PUBLIC KEY-----.")
        }
        let modulus: [UInt8]
        let spki: [UInt8]
        do {
            if isPKCS1 {
                let parts = try DERReader.single(Array(data)).children()
                guard parts.count == 2 else { throw SSHWireError("an RSA public key has a modulus and an exponent") }
                modulus = try parts[0].positiveInteger()
                spki = SnowflakeKeyPair.subjectPublicKeyInfo(modulus: modulus, exponent: try parts[1].positiveInteger())
            } else {
                let info = try DERReader.single(Array(data)).children()
                guard info.count == 2, let algorithm = try info[0].children().first else { throw SSHWireError("a public key info has two parts") }
                guard try algorithm.objectIdentifier() == "1.2.840.113549.1.1.1" else {
                    throw Problem(message: "That public key isn’t an RSA key. Snowflake’s key-pair sign-in takes an RSA key of 2048 bits or more.")
                }
                let key = try DERReader.single(try info[1].bits()).children()
                guard key.count == 2 else { throw SSHWireError("an RSA public key has a modulus and an exponent") }
                modulus = try key[0].positiveInteger()
                spki = Array(data)
            }
        } catch let problem as Problem {
            throw problem
        } catch {
            throw Problem(message: "That public key couldn’t be read: paste the whole of its .pub file, from -----BEGIN PUBLIC KEY----- to -----END PUBLIC KEY-----.")
        }
        let bits = modulus.count * 8 - (modulus.first.map { $0.leadingZeroBitCount } ?? 0)
        guard bits >= 2048 else {
            throw Problem(message: "That’s a \(bits)-bit RSA key, which is too weak. Snowflake’s key-pair sign-in takes an RSA key of 2048 bits or more.")
        }
        self.bits = bits
        body = Data(spki).base64EncodedString()
        fingerprint = Self.fingerprint(ofBody: body) ?? ""
    }

    /// The fingerprint of a key as Snowflake keeps it (its base64), as Snowflake computes it: "SHA256:" and the base64
    /// of the SHA-256 of its DER bytes; nil when the text isn't base64.
    public static func fingerprint(ofBody body: String) -> String? {
        guard let data = Data(base64Encoded: body.filter { !$0.isWhitespace }), !data.isEmpty else { return nil }
        return "SHA256:" + Data(SHA256.hash(data: data)).base64EncodedString()
    }
}
