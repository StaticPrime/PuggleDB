import Foundation

/// A group of users, the older way to grant to many users at once, as PG_GROUP lists it. A group can't hold the grant
/// option, scoped grants or system privileges; roles can (dg/r_CREATE_GROUP.html, dg/r_GRANT.html).
public struct RedshiftGroup: Hashable, Sendable, Identifiable {
    public var name: String
    public var groupID: Int?
    /// Its users, by name.
    public var members: [String]

    public init(name: String, groupID: Int? = nil, members: [String] = []) {
        self.name = name
        self.groupID = groupID
        self.members = members
    }

    public var id: String { name }

    public var grantee: RedshiftGrantee { .group(name) }

    /// The user IDs in PG_GROUP's `grolist`, as Redshift writes an integer array: `{100,101}`; none for NULL or `{}`.
    static func memberIDs(_ text: String?) -> [Int] {
        guard let text else { return [] }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "{} ")).split(separator: ",").compactMap {
            Int($0.trimmingCharacters(in: .whitespaces))
        }
    }
}

/// The statements that make, change and drop groups.
public enum RedshiftGroupSQL {
    /// `CREATE GROUP analysts WITH USER jane, bob`.
    public static func create(_ name: String, users: [String] = []) -> String {
        "CREATE GROUP " + RedshiftAccessNames.quoted(name) + (users.isEmpty ? "" : " WITH USER " + list(users))
    }

    /// `ALTER GROUP analysts ADD USER jane, bob`.
    public static func addUsers(_ users: [String], to group: String) -> String {
        "ALTER GROUP " + RedshiftAccessNames.quoted(group) + " ADD USER " + list(users)
    }

    /// `ALTER GROUP analysts DROP USER jane`: takes users out of the group (the users stay).
    public static func dropUsers(_ users: [String], from group: String) -> String {
        "ALTER GROUP " + RedshiftAccessNames.quoted(group) + " DROP USER " + list(users)
    }

    /// `ALTER GROUP analysts RENAME TO readers`.
    public static func rename(_ name: String, to newName: String) -> String {
        "ALTER GROUP " + RedshiftAccessNames.quoted(name) + " RENAME TO " + RedshiftAccessNames.quoted(newName)
    }

    /// `DROP GROUP analysts`. Redshift refuses while the group holds a privilege on anything (dg/r_DROP_GROUP.html).
    public static func drop(_ name: String) -> String {
        "DROP GROUP " + RedshiftAccessNames.quoted(name)
    }

    /// The statements that take a group from its users `original` to `members`: one ALTER GROUP adding the new ones, one
    /// dropping those gone.
    public static func membershipChanges(of group: String, from original: [String], to members: [String]) -> [String] {
        let added = members.filter { !original.contains($0) }
        let dropped = original.filter { !members.contains($0) }
        return (added.isEmpty ? [] : [addUsers(added, to: group)]) + (dropped.isEmpty ? [] : [dropUsers(dropped, from: group)])
    }

    /// Every group, with its users' IDs.
    public static let groups = "SELECT groname, grosysid, grolist FROM pg_catalog.pg_group ORDER BY groname"

    private static func list(_ users: [String]) -> String {
        users.map(RedshiftAccessNames.quoted).joined(separator: ", ")
    }
}
