import Foundation

extension RedshiftGrantSQL {
    /// The statements that take an object's grants from `original` (as `RedshiftGrantCatalog.grants(on:)` read them) to
    /// `edited` (as the Privileges sheet left them). For each grantee, PUBLIC first: REVOKE for the privileges it loses,
    /// REVOKE GRANT OPTION FOR where it keeps a privilege but not the option, then GRANT for what it gains, WITH GRANT
    /// OPTION where that's asked (users only). The object's own privileges, its columns' and each scoped grant have
    /// statements of their own.
    ///
    /// Privileges GRANT doesn't take on their own (a table's RULE and TRIGGER, which come with ALL) are left as they
    /// are, except that a grantee losing every privilege a table takes loses them too: the statement says `REVOKE ALL`.
    /// Grants on other objects are ignored.
    public static func changes(from original: [RedshiftGrant], to edited: [RedshiftGrant], on object: RedshiftGrantObject) -> [String] {
        let before = original.filter { $0.object.id == object.id && $0.isGrantable }
        let after = edited.filter { $0.object.id == object.id && $0.isGrantable }
        var grantees: [RedshiftGrantee] = []
        for grant in before + after where !grantees.contains(grant.grantee) { grantees.append(grant.grantee) }
        var statements: [String] = []
        for grantee in grantees.sorted(by: { $0.precedes($1) }) {
            let was = before.filter { $0.grantee == grantee }
            let now = after.filter { $0.grantee == grantee }
            statements += privilegeChanges(from: options(was.filter(\.isOnObject)), to: options(now.filter(\.isOnObject)), grantee: grantee,
                                           order: { object.type.rank(of: $0) }) { privileges, revoke, optionOnly in
                let listed = revoke && optionOnly ? privileges : collapsed(privileges, on: object.type)
                return revoke ? self.revoke(listed, on: object, from: grantee, grantOptionOnly: optionOnly)
                    : grant(listed, on: object, to: grantee, withGrantOption: optionOnly)
            }
            statements += columnChanges(from: was.filter { $0.column != nil }, to: now.filter { $0.column != nil }, on: object, grantee: grantee)
            for scope in RedshiftGrantScope.allCases {
                let old = options(was.filter { $0.scope == scope })
                let new = options(now.filter { $0.scope == scope })
                statements += privilegeChanges(from: old, to: new, grantee: grantee,
                                               order: { scope.privileges.firstIndex(of: $0) ?? scope.privileges.count }) { privileges, revoke, optionOnly in
                    revoke ? self.revoke(privileges, for: scope, in: object, from: grantee, grantOptionOnly: optionOnly)
                        : grant(privileges, for: scope, in: object, to: grantee, withGrantOption: optionOnly)
                }
            }
        }
        return statements
    }

    /// Each privilege among `grants` and whether it carries the grant option.
    private static func options(_ grants: [RedshiftGrant]) -> [String: Bool] {
        Dictionary(grants.map { ($0.privilege, $0.grantOption) }, uniquingKeysWith: { $0 || $1 })
    }

    /// The statements for one grantee's privileges going from `old` to `new` (each with its grant option), in the order
    /// REVOKE, REVOKE GRANT OPTION FOR, GRANT, GRANT WITH GRANT OPTION. `write(privileges, revoke, optionOnly)` writes
    /// one: for a GRANT, `optionOnly` asks for WITH GRANT OPTION.
    private static func privilegeChanges(from old: [String: Bool], to new: [String: Bool], grantee: RedshiftGrantee, order: (String) -> Int,
                                         write: ([String], Bool, Bool) -> String) -> [String] {
        let lost = ordered(old.keys.filter { new[$0] == nil }, by: order)
        let optionTaken = grantee.takesGrantOption ? ordered(old.keys.filter { old[$0] == true && new[$0] == false }, by: order) : []
        let gained = new.keys.filter { old[$0] == nil }
        let plain = ordered(gained.filter { new[$0] != true || !grantee.takesGrantOption }, by: order)
        let optioned = grantee.takesGrantOption
            ? ordered(gained.filter { new[$0] == true } + old.keys.filter { old[$0] == false && new[$0] == true }, by: order) : []
        var statements: [String] = []
        if !lost.isEmpty { statements.append(write(lost, true, false)) }
        if !optionTaken.isEmpty { statements.append(write(optionTaken, true, true)) }
        if !plain.isEmpty { statements.append(write(plain, false, false)) }
        if !optioned.isEmpty { statements.append(write(optioned, false, true)) }
        return statements
    }

    /// Privileges in the order `order` ranks them, then by name.
    private static func ordered(_ privileges: [String], by order: (String) -> Int) -> [String] {
        privileges.map { (order($0), $0) }.sorted { $0 < $1 }.map(\.1)
    }

    /// One grantee's column privileges going from `old` to `new`: a REVOKE for those it loses, a GRANT for those it gains.
    private static func columnChanges(from old: [RedshiftGrant], to new: [RedshiftGrant], on object: RedshiftGrantObject, grantee: RedshiftGrantee) -> [String] {
        let key: (RedshiftGrant) -> String = { $0.privilege + "\u{1E}" + ($0.column ?? "") }
        let oldKeys = Set(old.map(key))
        let newKeys = Set(new.map(key))
        let lost = columnPrivileges(old.filter { !newKeys.contains(key($0)) }, column: { $0 })
        let gained = columnPrivileges(new.filter { !oldKeys.contains(key($0)) }, column: { $0 })
        return (lost.isEmpty ? [] : [revoke(columns: lost, on: object, from: grantee)]) + (gained.isEmpty ? [] : [grant(columns: gained, on: object, to: grantee)])
    }
}
