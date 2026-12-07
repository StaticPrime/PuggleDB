import Foundation

/// What an IAM role may be used for once ASSUMEROLE is granted on it (dg/r_GRANT.html).
public enum RedshiftAssumeRoleCommand: String, Hashable, Sendable, CaseIterable, Identifiable {
    case all = "ALL"
    case copy = "COPY"
    case unload = "UNLOAD"
    case externalFunction = "EXTERNAL FUNCTION"
    case createModel = "CREATE MODEL"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .all: "Every command"
        case .copy: "COPY"
        case .unload: "UNLOAD"
        case .externalFunction: "External functions"
        case .createModel: "CREATE MODEL"
        }
    }

    /// The command SVV_IAM_PRIVILEGES names (`command_type`: COPY, UNLOAD, EXFUNC, CREATE MODEL).
    public init?(shown: String) {
        let words = shown.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces).uppercased()
        if words == "EXFUNC" { self = .externalFunction } else if let command = Self(rawValue: words) { self = command } else { return nil }
    }
}

/// An IAM role a user, role or group may have Redshift take on for a command, as SVV_IAM_PRIVILEGES lists it.
public struct RedshiftAssumeRoleGrant: Hashable, Sendable, Identifiable {
    /// The IAM role's ARN; `default` for the cluster's or namespace's default IAM role; `ALL` for every role.
    public var role: String
    public var command: RedshiftAssumeRoleCommand
    public var grantee: RedshiftGrantee

    public init(role: String, command: RedshiftAssumeRoleCommand, grantee: RedshiftGrantee) {
        self.role = role
        self.command = command
        self.grantee = grantee
    }

    public var id: String { [role, command.rawValue, grantee.id].joined(separator: "\u{1E}") }

    /// The default IAM role, as the view names it.
    static let defaultRoleShown = "default-aws-iam-role"

    init?(_ row: RedshiftAccessRow) {
        guard let arn = row.text("iam_arn"), let command = row.text("command_type").flatMap(RedshiftAssumeRoleCommand.init(shown:)),
              let type = row.text("identity_type"), let grantee = RedshiftGrantee(shownType: type, name: row["identity_name"] ?? "") else { return nil }
        self.init(role: arn == Self.defaultRoleShown ? "default" : arn, command: command, grantee: grantee)
    }
}

/// The statements that grant and revoke ASSUMEROLE, which only a superuser may run. A superuser always keeps it.
public enum RedshiftAssumeRoleSQL {
    /// `GRANT ASSUMEROLE ON 'arn:aws:iam::123456789012:role/Loader' TO jane FOR COPY, UNLOAD`; `default` and `ALL` as
    /// keywords.
    public static func grant(_ roles: [String], to grantee: RedshiftGrantee, for commands: [RedshiftAssumeRoleCommand]) -> String {
        "GRANT ASSUMEROLE ON " + roleList(roles) + " TO " + grantee.sql + " FOR " + commands.map(\.rawValue).joined(separator: ", ")
    }

    /// `REVOKE ASSUMEROLE ON 'arn:…' FROM jane FOR COPY`: REVOKE takes one command at a time.
    public static func revoke(_ roles: [String], from grantee: RedshiftGrantee, for command: RedshiftAssumeRoleCommand) -> String {
        "REVOKE ASSUMEROLE ON " + roleList(roles) + " FROM " + grantee.sql + " FOR " + command.rawValue
    }

    /// What a superuser runs once before ASSUMEROLE grants mean anything: until then every user may use every IAM role
    /// the cluster has (dg/r_GRANT-usage-notes.html).
    public static let firstUse = "REVOKE ASSUMEROLE ON ALL FROM PUBLIC FOR ALL"

    /// Who may use which IAM role for what: all of it for a superuser or a holder of ACCESS SYSTEM TABLE.
    public static let grants = "SELECT * FROM svv_iam_privileges"

    static func roleList(_ roles: [String]) -> String {
        roles.map { role in
            switch role.lowercased() {
            case "default": "default"
            case "all": "ALL"
            default: RedshiftLiterals.string(role)
            }
        }.joined(separator: ", ")
    }
}

extension RedshiftGrantCatalog {
    /// Who may use which IAM role for what, by grantee, then role and command.
    public static func assumeRoleGrants(session: any RelationalSession) async throws -> [RedshiftAssumeRoleGrant] {
        try await session.withConnection(to: session.defaultDatabase) { connection in
            try await RedshiftAccessQueries.rows(RedshiftAssumeRoleSQL.grants, on: connection).compactMap { RedshiftAssumeRoleGrant($0) }
                .sorted { lhs, rhs in
                    if lhs.grantee != rhs.grantee { return lhs.grantee.precedes(rhs.grantee) }
                    if lhs.role != rhs.role { return RedshiftAccessNames.precedes(lhs.role, rhs.role) }
                    return (RedshiftAssumeRoleCommand.allCases.firstIndex(of: lhs.command) ?? 0) < (RedshiftAssumeRoleCommand.allCases.firstIndex(of: rhs.command) ?? 0)
                }
        }
    }
}
