import CryptoKit
import Foundation

// MARK: Users

/// Whether a user who isn't a superuser sees other users' rows in the system views it can read (`SYSLOG ACCESS`).
/// UNRESTRICTED doesn't open the views only superusers see (dg/r_CREATE_USER.html).
public enum RedshiftSyslogAccess: String, Hashable, Sendable, CaseIterable, Identifiable {
    case restricted = "RESTRICTED"
    case unrestricted = "UNRESTRICTED"

    public var id: Self { self }

    public var title: String {
        self == .restricted ? "Its own rows (RESTRICTED)" : "Every user’s rows (UNRESTRICTED)"
    }
}

/// A database user, as SVV_USER_INFO lists it, with when its password stops working (PG_USER) and the groups it's in
/// (PG_GROUP). Users belong to the whole cluster or workgroup, not to one database. A user who isn't a superuser sees
/// only its own row in SVV_USER_INFO (dg/r_SVV_USER_INFO.html).
public struct RedshiftUser: Hashable, Sendable, Identifiable {
    public var name: String
    public var userID: Int?
    public var canCreateDatabases: Bool
    /// A superuser, made with CREATEUSER: every privilege, and no connection limit.
    public var isSuperuser: Bool
    public var canUpdateCatalog: Bool
    /// How many connections it may have open at once; nil for no limit (UNLIMITED).
    public var connectionLimit: Int?
    public var syslogAccess: RedshiftSyslogAccess
    /// Seconds an idle session of its lasts; nil when the cluster's or workgroup's setting applies.
    public var sessionTimeout: Int?
    /// Its ID at an identity provider (EXTERNALID); empty for none.
    public var externalID: String
    /// When its password stops working, as Redshift writes it; empty when it doesn't ("infinity" included).
    public var validUntil: String
    /// When it last ran a CREATE statement, as Redshift writes it.
    public var lastDDL: String
    /// The groups it's in, by name.
    public var groups: [String]
    /// Whether its limits and settings were read (SVV_USER_INFO): a user who isn't a superuser sees only its own, so
    /// another user's connection limit, session timeout, SYSLOG ACCESS and identity provider ID aren't known.
    public var detailsKnown: Bool

    public init(name: String, userID: Int? = nil, canCreateDatabases: Bool = false, isSuperuser: Bool = false, canUpdateCatalog: Bool = false,
                connectionLimit: Int? = nil, syslogAccess: RedshiftSyslogAccess = .restricted, sessionTimeout: Int? = nil, externalID: String = "",
                validUntil: String = "", lastDDL: String = "", groups: [String] = [], detailsKnown: Bool = true) {
        self.name = name
        self.userID = userID
        self.canCreateDatabases = canCreateDatabases
        self.isSuperuser = isSuperuser
        self.canUpdateCatalog = canUpdateCatalog
        self.connectionLimit = connectionLimit
        self.syslogAccess = syslogAccess
        self.sessionTimeout = sessionTimeout
        self.externalID = externalID
        self.validUntil = validUntil
        self.lastDDL = lastDDL
        self.groups = groups
        self.detailsKnown = detailsKnown
    }

    public var id: String { name }

    public var grantee: RedshiftGrantee { .user(name) }

    /// Redshift's own user, rdsdb, which can't be changed or dropped (dg/r_ALTER_USER.html, dg/r_DROP_USER.html).
    public var isRedshiftInternal: Bool { name == "rdsdb" }

    /// The prefix of a user made for a sign-in from outside ("IAM:jane", "IAMR:analyst", "AWSIDC:jane", "myco_aad:bob"):
    /// "IAM", "IAMR", "AWSIDC", "myco_aad"; nil for a user without one.
    public var namespace: String? {
        guard let colon = name.firstIndex(of: ":"), colon != name.startIndex else { return nil }
        return String(name[..<colon])
    }

    /// A user from a row of SVV_USER_INFO; nil for a row without a name.
    init?(_ row: RedshiftAccessRow) {
        guard let name = row["user_name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        let limit = row.text("connection_limit")
        let timeout = row.int("session_timeout")
        self.init(name: name, userID: row.int("user_id"), canCreateDatabases: row.flag("createdb"), isSuperuser: row.flag("superuser"),
                  canUpdateCatalog: row.flag("catalog_update"), connectionLimit: limit.flatMap { Int($0) },
                  syslogAccess: RedshiftSyslogAccess(rawValue: (row.text("syslog_access") ?? "").uppercased()) ?? .restricted,
                  sessionTimeout: (timeout ?? 0) > 0 ? timeout : nil, externalID: row.text("external_user_id") ?? "",
                  lastDDL: row.text("last_ddl_timestamp") ?? "")
    }

    /// A user from a row of PG_USER, which lists every user to everyone, without the details only SVV_USER_INFO has.
    init?(catalogRow row: RedshiftAccessRow) {
        guard let name = row["usename"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        let validUntil = row.text("valuntil") ?? ""
        self.init(name: name, userID: row.int("usesysid"), canCreateDatabases: row.flag("usecreatedb"), isSuperuser: row.flag("usesuper"),
                  canUpdateCatalog: row.flag("usecatupd"), validUntil: validUntil.lowercased() == "infinity" ? "" : validUntil, detailsKnown: false)
    }
}

// MARK: Passwords

/// How a new password is kept: as one of the hashed forms CREATE USER and ALTER USER take, made on this Mac, so the
/// password itself never reaches Redshift or the query text its system views keep (dg/r_CREATE_USER.html).
public enum RedshiftPasswordHash: String, Hashable, Sendable, CaseIterable, Identifiable {
    /// `sha256|<digest>|<salt>`: SHA-256 of the password with a random 256-bit salt. The user signs in with Redshift's
    /// SHA-256 exchange, which some older clients don't have.
    case sha256
    /// `md5<hash>`: MD5 of the password and the user's name, what Redshift makes of a plain password. Every client can
    /// sign in with it; renaming the user clears it.
    case md5

    public var id: Self { self }

    public var title: String {
        switch self {
        case .sha256: "SHA-256 with a random salt"
        case .md5: "MD5 with the user’s name"
        }
    }
}

/// The hashed passwords Redshift takes, and its rules for a password.
public enum RedshiftPasswords {
    /// `md5` and the MD5 of the password followed by the user's name, in lower-case hex: password `ez` for `user1` is
    /// `md5153c434b4b77c89e6b94f12c5393af5b` (dg/r_CREATE_USER.html). The name is the one Redshift keeps.
    public static func md5(_ password: String, user: String) -> String {
        "md5" + hex(Insecure.MD5.hash(data: Data((password + user).utf8)))
    }

    /// `sha256|`, the SHA-256 of the password's UTF-8 bytes followed by the salt's, and `|` and the salt, both in
    /// lower-case hex: `Mypassword1` with salt `c721…f6c6` gives `sha256|8217…3ec2|c721…f6c6` (dg/r_CREATE_USER.html).
    public static func sha256(_ password: String, salt: [UInt8]) -> String {
        "sha256|" + hex(SHA256.hash(data: Data(password.utf8) + Data(salt))) + "|" + hex(salt)
    }

    /// The same with a new random 256-bit salt, from CryptoKit's generator.
    public static func sha256(_ password: String) -> String {
        sha256(password, salt: SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
    }

    /// The hashed form of a password for a user, as `hash` keeps it.
    public static func hashed(_ password: String, user: String, as hash: RedshiftPasswordHash) -> String {
        switch hash {
        case .sha256: sha256(password)
        case .md5: md5(password, user: user)
        }
    }

    /// Why Redshift wouldn't take a password, in a sentence; nil when it would. These are the rules Redshift applies to
    /// a password given in clear text (dg/r_CREATE_USER.html); it doesn't check a hash, so they're checked here: 8 to 64
    /// characters, an upper-case letter, a lower-case letter and a digit, and only ASCII 33–126 without ' " \ / or @.
    public static func problem(_ password: String) -> String? {
        if password.isEmpty { return "Type a password." }
        let scalars = Array(password.unicodeScalars)
        if scalars.contains(where: { $0.value < 33 || $0.value > 126 }) {
            return "A password can have only ASCII letters, digits and symbols, without spaces."
        }
        if scalars.contains(where: { "'\"\\/@".unicodeScalars.contains($0) }) { return "A password can’t have ' \" \\ / or @ in it." }
        if scalars.count < 8 || scalars.count > 64 { return "A password is 8 to 64 characters long." }
        let hasUpper = scalars.contains { ("A"..."Z").contains($0) }
        let hasLower = scalars.contains { ("a"..."z").contains($0) }
        let hasDigit = scalars.contains { ("0"..."9").contains($0) }
        if !hasUpper || !hasLower || !hasDigit { return "A password needs an upper-case letter, a lower-case letter and a digit." }
        return nil
    }

    private static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// What a change does to a user's password.
public enum RedshiftPasswordChange: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Keeps the password it has (an existing user only).
    case keep
    /// A new password, as typed; only its hash is sent.
    case set(String)
    /// No password (PASSWORD DISABLE): the user signs in only with IAM's temporary credentials or an identity provider.
    case disable

    /// Never the password itself.
    public var description: String {
        switch self {
        case .keep: "keep"
        case .set: "set(" + ConnectionString.redactionMark + ")"
        case .disable: "disable"
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

// MARK: Drafts

/// How a user is tied to IAM Identity Center for trusted identity propagation (`FEDERATION`): with group roles in every
/// federation mode, or only where the resource federates groups (dg/r_CREATE_USER.html).
public enum RedshiftUserFederation: String, Hashable, Sendable, CaseIterable, Identifiable {
    case withGroups = "WITH GROUPS"
    case withoutGroups = "WITHOUT GROUPS"

    public var id: Self { self }
}

/// A user as the user sheet edits it: what CREATE USER and ALTER USER set. Names are as Redshift keeps them; a new name
/// is folded to lower case as Redshift folds a bare one, except a federated user's, which must match the identity
/// provider's subject exactly.
public struct RedshiftUserDraft: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var name = ""
    public var password = RedshiftPasswordChange.keep
    public var passwordHash = RedshiftPasswordHash.sha256
    /// When the password stops working, as Redshift takes it ("2027-06-30 00:00:00", "infinity"); empty for never.
    public var validUntil = ""
    public var canCreateDatabases = false
    /// CREATEUSER, which makes a superuser: every privilege on every object, and no connection limit.
    public var isSuperuser = false
    /// Nil for no limit (UNLIMITED).
    public var connectionLimit: Int?
    /// Seconds, 60 to 1,728,000; nil for the cluster's or workgroup's setting.
    public var sessionTimeout: Int?
    public var syslogAccess = RedshiftSyslogAccess.restricted
    /// Its ID at the identity provider; empty for none. A user with one has no password.
    public var externalID = ""
    /// The groups it's in.
    public var groups: [String] = []
    /// The roles it has, and whether it may grant each on (WITH ADMIN OPTION).
    public var roles: [RedshiftRoleMembership] = []
    /// Ties a new user to IAM Identity Center (trusted identity propagation); nil for none.
    public var federation: RedshiftUserFederation?

    public init() {}

    /// The draft of an existing user, its password kept.
    public init(user: RedshiftUser, roles: [RedshiftRoleMembership] = []) {
        name = user.name
        validUntil = user.validUntil
        canCreateDatabases = user.canCreateDatabases
        isSuperuser = user.isSuperuser
        connectionLimit = user.connectionLimit
        sessionTimeout = user.sessionTimeout
        syslogAccess = user.syslogAccess
        externalID = user.externalID
        groups = user.groups
        self.roles = roles
    }

    /// The name Redshift will keep for a new user, or for a user renamed: folded, unless the user is federated.
    public var keptName: String {
        federation == nil ? RedshiftAccessNames.newName(name) : name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What's wrong with the draft, as sentences; none when it can be made. `original` is the user it changes (nil for
    /// a new one); `signedInAs` is the session's user.
    public func problems(updating original: RedshiftUser? = nil, signedInAs: String? = nil) -> [String] {
        var problems: [String] = []
        let name = keptName
        if name.isEmpty {
            problems.append("Type the user’s name.")
        } else if name.lowercased() == "public" {
            problems.append("A user can’t be named PUBLIC.")
        } else if name.utf8.count > 127 {
            problems.append("A user’s name is at most 127 bytes long.")
        }
        if federation != nil, !name.isEmpty {
            // The name is the identity: the subject IAM Identity Center sends, as it sends it (dg/r_CREATE_USER.html).
            if name.contains(":") { problems.append("A federated user’s name is its identity, which can’t have a colon.") }
            if (121...127).contains(name.utf8.count) { problems.append("A federated user’s name is at most 120 bytes long.") }
            if name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                problems.append("A federated user’s name can’t have control characters.")
            }
        }
        if let original {
            if original.isRedshiftInternal { problems.append("rdsdb is Redshift’s own user, and can’t be changed.") }
            if name != original.name {
                if let signedInAs, RedshiftAccessNames.same(signedInAs, original.name) || RedshiftAccessNames.folded(signedInAs) == original.name {
                    problems.append("You can’t rename the user you’re signed in as.")
                }
                if password == .keep {
                    problems.append("Renaming a user clears its password: type a new one, or choose No password.")
                }
            }
        } else if password == .keep {
            problems.append("Type a password, or choose No password.")
        }
        if case .set(let text) = password, let problem = RedshiftPasswords.problem(text) { problems.append(problem) }
        let disabled = password == .disable
        if disabled, isSuperuser { problems.append("A superuser must have a password: Redshift doesn’t let one be turned off.") }
        if !externalID.isEmpty, !disabled, original == nil || original?.externalID.isEmpty == true || password != .keep {
            problems.append("A user with an identity provider ID signs in through the provider: choose No password.")
        }
        if !externalID.isEmpty, federation != nil { problems.append("A user can’t have both an identity provider ID and federation.") }
        if federation != nil, original != nil { problems.append("Federation is set when a user is made.") }
        if let sessionTimeout, !(60...1_728_000).contains(sessionTimeout) {
            problems.append("An idle session timeout is from 60 seconds to 1,728,000 seconds (20 days).")
        }
        if let connectionLimit, connectionLimit < 0 { problems.append("A connection limit is a whole number of connections.") }
        return problems
    }

    /// Never the password itself.
    public var description: String {
        "RedshiftUserDraft(name: \(name), password: \(password), superuser: \(isSuperuser), groups: \(groups), roles: \(roles.map(\.role)))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// A change to users, groups or roles: its statements, and the literals among them that hold a password's hash, which
/// reviews show hidden and nothing logs or keeps (`redactedStatements`).
public struct RedshiftAccessChange: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var statements: [String]
    /// The literals that hold a password's hash (`'sha256|…'`, `'md5…'`), as written.
    public var secrets: [String]
    /// Indexes of statements Redshift runs only outside a transaction block (CREATE USER with FEDERATION, and ALTER USER,
    /// which a federated user needs): the change runs one statement at a time, each committing, when there's any.
    public var standalone: Set<Int>
    /// Why those statements run outside a transaction block, in a sentence for the review; nil when none must.
    public var standaloneReason: String?

    public init(statements: [String] = [], secrets: [String] = [], standalone: Set<Int> = [], standaloneReason: String? = nil) {
        self.statements = statements
        self.secrets = secrets
        self.standalone = standalone
        self.standaloneReason = standaloneReason
    }

    /// What a review shows: each password's hash as `'••••••••'`.
    public var redactedStatements: [String] {
        let secrets = secrets.filter { !$0.isEmpty }.sorted { $0.utf8.count > $1.utf8.count }
        return statements.map { statement in
            secrets.reduce(statement) { $0.replacingOccurrences(of: $1, with: Self.hidden, options: .literal) }
        }
    }

    /// How a password shows in a review.
    public static let hidden = "'••••••••'"

    public var isEmpty: Bool { statements.isEmpty }

    /// Whether it can run as one transaction: no statement must run on its own.
    public var runsInOneTransaction: Bool { standalone.isEmpty }

    mutating func append(_ statement: String, secret: String? = nil, standalone isStandalone: Bool = false) {
        if isStandalone { standalone.insert(statements.count) }
        statements.append(statement)
        if let secret { secrets.append(secret) }
    }

    mutating func append(contentsOf other: RedshiftAccessChange) {
        let offset = statements.count
        statements += other.statements
        secrets += other.secrets
        standalone.formUnion(other.standalone.map { $0 + offset })
        standaloneReason = standaloneReason ?? other.standaloneReason
    }

    /// The statements with every hash hidden.
    public var description: String { "RedshiftAccessChange(\(redactedStatements))" }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

// MARK: SQL

/// The statements that make, change and drop users. Passwords go only as hashes; names are quoted as they need.
public enum RedshiftUserSQL {
    /// `CREATE USER jane PASSWORD 'sha256|…'` with each option the draft sets, a line each: CREATEDB, CREATEUSER (a
    /// superuser), SYSLOG ACCESS, IN GROUP, VALID UNTIL, CONNECTION LIMIT, SESSION TIMEOUT, EXTERNALID, and FEDERATION
    /// last, which Redshift runs only outside a transaction block or stored procedure (dg/r_CREATE_USER.html).
    public static func create(_ draft: RedshiftUserDraft) -> RedshiftAccessChange {
        let name = draft.keptName
        var change = RedshiftAccessChange()
        var lines: [String] = []
        var secret: String?
        switch draft.password {
        case .set(let text):
            let literal = RedshiftLiterals.string(RedshiftPasswords.hashed(text, user: name, as: draft.passwordHash))
            secret = literal
            lines.append("PASSWORD " + literal)
        case .disable, .keep:
            lines.append("PASSWORD DISABLE")
        }
        if draft.canCreateDatabases { lines.append("CREATEDB") }
        if draft.isSuperuser { lines.append("CREATEUSER") }
        if draft.syslogAccess == .unrestricted { lines.append("SYSLOG ACCESS UNRESTRICTED") }
        if !draft.groups.isEmpty { lines.append("IN GROUP " + draft.groups.map(RedshiftAccessNames.quoted).joined(separator: ", ")) }
        if !draft.validUntil.isEmpty { lines.append("VALID UNTIL " + RedshiftLiterals.string(draft.validUntil)) }
        if let limit = draft.connectionLimit { lines.append("CONNECTION LIMIT \(limit)") }
        if let timeout = draft.sessionTimeout { lines.append("SESSION TIMEOUT \(timeout)") }
        if !draft.externalID.isEmpty { lines.append("EXTERNALID " + externalID(draft.externalID)) }
        if let federation = draft.federation { lines.append("FEDERATION " + federation.rawValue) }
        change.append("CREATE USER " + RedshiftAccessNames.quoted(name) + lines.map { "\n  " + $0 }.joined(), secret: secret,
                      standalone: draft.federation != nil)
        if draft.federation != nil { change.standaloneReason = "Redshift runs CREATE USER with FEDERATION only outside a transaction block." }
        for membership in draft.roles {
            change.append(RedshiftRoleSQL.grant([membership.role], to: .user(name), withAdminOption: membership.adminOption))
        }
        return change
    }

    /// The statements that take a user from `original` to `draft`, one change each: a rename first (the rest then name
    /// the user by its new name, and a new MD5 password is made with it), then superuser off, the password, its expiry,
    /// the identity provider ID, superuser on (a superuser can't be left without a password), the other options, and
    /// the groups and roles it joins or leaves.
    ///
    /// Each ALTER USER runs outside a transaction block: Redshift runs ALTER USER for a federated user (one made or
    /// changed with FEDERATION) only that way, and no catalog view says which users are federated (dg/r_ALTER_USER.html).
    public static func alter(_ original: RedshiftUser, to draft: RedshiftUserDraft, originalRoles: [RedshiftRoleMembership] = []) -> RedshiftAccessChange {
        var change = RedshiftAccessChange()
        var name = original.name
        let newName = draft.keptName
        if !newName.isEmpty, newName != original.name {
            change.append(rename(original.name, to: newName), standalone: true)
            name = newName
        }
        let user = "ALTER USER " + RedshiftAccessNames.quoted(name)
        if original.isSuperuser, !draft.isSuperuser { change.append(user + " NOCREATEUSER", standalone: true) }
        let expiryChanged = draft.validUntil != original.validUntil
        switch draft.password {
        case .set(let text):
            let literal = RedshiftLiterals.string(RedshiftPasswords.hashed(text, user: name, as: draft.passwordHash))
            let expiry = expiryChanged ? " VALID UNTIL " + RedshiftLiterals.string(draft.validUntil.isEmpty ? "infinity" : draft.validUntil) : ""
            change.append(user + " PASSWORD " + literal + expiry, secret: literal, standalone: true)
        case .disable:
            change.append(user + " PASSWORD DISABLE", standalone: true)
            if expiryChanged {
                change.append(user + " VALID UNTIL " + RedshiftLiterals.string(draft.validUntil.isEmpty ? "infinity" : draft.validUntil), standalone: true)
            }
        case .keep:
            if expiryChanged {
                change.append(user + " VALID UNTIL " + RedshiftLiterals.string(draft.validUntil.isEmpty ? "infinity" : draft.validUntil), standalone: true)
            }
        }
        if draft.externalID != original.externalID, !draft.externalID.isEmpty {
            change.append(user + " EXTERNALID " + externalID(draft.externalID), standalone: true)
        }
        if !original.isSuperuser, draft.isSuperuser { change.append(user + " CREATEUSER", standalone: true) }
        if draft.canCreateDatabases != original.canCreateDatabases {
            change.append(user + (draft.canCreateDatabases ? " CREATEDB" : " NOCREATEDB"), standalone: true)
        }
        if draft.syslogAccess != original.syslogAccess { change.append(user + " SYSLOG ACCESS " + draft.syslogAccess.rawValue, standalone: true) }
        if draft.connectionLimit != original.connectionLimit {
            change.append(user + " CONNECTION LIMIT " + (draft.connectionLimit.map(String.init) ?? "UNLIMITED"), standalone: true)
        }
        if draft.sessionTimeout != original.sessionTimeout {
            change.append(user + (draft.sessionTimeout.map { " SESSION TIMEOUT \($0)" } ?? " RESET SESSION TIMEOUT"), standalone: true)
        }
        for group in draft.groups where !original.groups.contains(group) { change.append(RedshiftGroupSQL.addUsers([name], to: group)) }
        for group in original.groups where !draft.groups.contains(group) { change.append(RedshiftGroupSQL.dropUsers([name], from: group)) }
        change.append(contentsOf: RedshiftRoleSQL.membershipChanges(of: .user(name), from: originalRoles, to: draft.roles))
        if !change.standalone.isEmpty { change.standaloneReason = federatedUserReason }
        return change
    }

    /// Why a change to a user runs one statement at a time.
    static let federatedUserReason = "Redshift changes a federated user only outside a transaction block, and its catalog doesn’t say which users are federated."

    /// `ALTER USER jane RENAME TO joan`. Redshift clears the password of a user it renames (the name is part of its
    /// hash), so the user can't sign in until it has a new one (dg/r_ALTER_USER.html).
    public static func rename(_ name: String, to newName: String) -> String {
        "ALTER USER " + RedshiftAccessNames.quoted(name) + " RENAME TO " + RedshiftAccessNames.quoted(newName)
    }

    /// `ALTER USER jane PASSWORD 'sha256|…'`, the hash among the secrets.
    public static func setPassword(_ name: String, _ password: String, as hash: RedshiftPasswordHash = .sha256) -> RedshiftAccessChange {
        let literal = RedshiftLiterals.string(RedshiftPasswords.hashed(password, user: name, as: hash))
        return RedshiftAccessChange(statements: ["ALTER USER " + RedshiftAccessNames.quoted(name) + " PASSWORD " + literal], secrets: [literal])
    }

    /// `ALTER USER jane NOLOGIN`: locks the user out until it's unlocked with a new password.
    public static func lock(_ name: String) -> String {
        "ALTER USER " + RedshiftAccessNames.quoted(name) + " NOLOGIN"
    }

    /// `ALTER USER jane LOGIN PASSWORD 'sha256|…'`: unlocks a user with a new password, and clears its failed sign-ins.
    public static func unlock(_ name: String, password: String, as hash: RedshiftPasswordHash = .sha256) -> RedshiftAccessChange {
        let literal = RedshiftLiterals.string(RedshiftPasswords.hashed(password, user: name, as: hash))
        return RedshiftAccessChange(statements: ["ALTER USER " + RedshiftAccessNames.quoted(name) + " LOGIN PASSWORD " + literal], secrets: [literal])
    }

    /// `DROP USER jane`.
    public static func drop(_ name: String) -> String {
        "DROP USER " + RedshiftAccessNames.quoted(name)
    }

    /// An identity provider's ID as EXTERNALID takes it: in double quotes, as AWS's example writes it, so its case stays.
    static func externalID(_ id: String) -> String {
        "\"" + ScalarText.doubling("\"", in: id) + "\""
    }

    // MARK: Reading

    /// Every user the session's user can see: all of them for a superuser, its own row for anyone else.
    public static let users = "SELECT * FROM svv_user_info ORDER BY user_name"
}
