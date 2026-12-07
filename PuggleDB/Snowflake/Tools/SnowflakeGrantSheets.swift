import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: Revoke

/// The review of revoking privileges: one REVOKE for each object and grantee, with the choice to take back only the grant
/// option, and CASCADE (what the grantees granted on with it goes too).
@MainActor
enum SnowflakeGrantRevoking {
    static func review(_ grants: [SnowflakeGrant], connection runner: SnowflakeGrantRunner) -> RelationalChangeState {
        var options: [RelationalChangeOption] = []
        if grants.contains(where: \.grantOption) {
            options.append(RelationalChangeOption(id: "grantOptionOnly", title: "Only the grant option",
                                                  help: "They keep the privileges but can’t grant them to others (REVOKE GRANT OPTION FOR)", isOn: false))
        }
        options.append(RelationalChangeOption(id: "cascade", title: "CASCADE",
                                              help: "Also revoke what they granted to others with the grant option; without it, Snowflake refuses when they did",
                                              isOn: false))
        let first = grants[0]
        let title = grants.count == 1 ? "Revoke \(first.privilege) on \(first.objectName.isEmpty ? "the account" : first.objectName) from \(first.grantee.displayName)?"
            : "Revoke \(grants.count) privileges?"
        let grantees = Set(grants.map(\.grantee.displayName)).sorted()
        return RelationalChangeState(title: title, message: "\(SnowflakeGrantWords.list(grantees)) can’t do it any more, unless another of their roles may.",
                                     actionTitle: "Revoke", isDestructive: true, connection: runner, options: options) { values in
            RelationalChange(statements: SnowflakeGrantSQL.revokes(of: grants, grantOptionOnly: values["grantOptionOnly"] ?? false, cascade: values["cascade"] ?? false),
                             mode: .eachOnItsOwn, database: "")
        }
    }
}

// MARK: The grantee

/// A role or database role chosen in a sheet.
@Observable
final class SnowflakeGrantGranteeChoice {
    var kind: SnowflakeGrantee.Kind = .role
    var name = ""
    let roles: [String]
    let databaseRoles: [String]
    /// The database whose roles may be chosen; nil when only account roles may be.
    let database: String?

    init(roles: [String], databaseRoles: [String], database: String?) {
        self.roles = roles
        self.databaseRoles = databaseRoles
        self.database = database
    }

    var kinds: [SnowflakeGrantee.Kind] { database == nil ? [.role] : [.role, .databaseRole] }

    var names: [String] { kind == .databaseRole ? databaseRoles : roles }

    var grantee: SnowflakeGrantee? {
        guard !name.isEmpty else { return nil }
        if kind == .databaseRole, let database { return .databaseRole(database, name) }
        return .role(name)
    }
}

private struct SnowflakeGrantGranteeFields: View {
    @Bindable var choice: SnowflakeGrantGranteeChoice
    var label = "To"

    var body: some View {
        if choice.kinds.count > 1 {
            FieldRow(label, width: 90) {
                Picker("Kind", selection: $choice.kind) {
                    ForEach(choice.kinds, id: \.self) { kind in Text(kind.title).tag(kind) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Grant to a")
                .onChange(of: choice.kind) { choice.name = "" }
            }
        }
        FieldRow(choice.kinds.count > 1 ? "" : label, width: 90) {
            Picker("Grantee", selection: $choice.name) {
                Text(choice.kind == .databaseRole ? "Choose a Database Role" : "Choose a Role").tag("")
                ForEach(choice.names, id: \.self) { name in Text(name).tag(name) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Grantee")
        }
    }
}

/// A checklist of privileges, two columns, with ALL standing for every one.
private struct SnowflakeGrantPrivilegeChecklist: View {
    let privileges: [String]
    @Binding var chosen: Set<String>
    @Binding var all: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("ALL PRIVILEGES (every one below)", isOn: $all).toggleStyle(.checkbox).font(.db(12, .medium))
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 4) {
                    ForEach(privileges, id: \.self) { privilege in
                        Toggle(privilege, isOn: Binding(get: { all || chosen.contains(privilege) },
                                                        set: { if $0 { chosen.insert(privilege) } else { chosen.remove(privilege) } }))
                            .toggleStyle(.checkbox)
                            .font(.code(11.5))
                            .disabled(all)
                    }
                }
                .padding(6)
            }
            .frame(height: min(CGFloat((privileges.count + 1) / 2) * 22 + 14, 230))
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
        }
    }
}

// MARK: Grant

/// Grant…: privileges on the tab's object to a role (or a role of its database), with or without the grant option.
@Observable
final class SnowflakeGrantFormState {
    let object: SnowflakeGrantObject
    var chosen: Set<String> = []
    var all = false
    var withGrantOption = false
    let grantee: SnowflakeGrantGranteeChoice

    init(object: SnowflakeGrantObject, roles: [String], databaseRoles: [String]) {
        self.object = object
        grantee = SnowflakeGrantGranteeChoice(roles: roles, databaseRoles: databaseRoles, database: object.database)
    }

    /// The chosen privileges in the order the kind lists them; none for ALL.
    var privileges: [String] { all ? [] : object.type.privileges.filter { chosen.contains($0) } }

    var problem: String? {
        if !all, chosen.isEmpty { return "Choose the privileges to grant." }
        if !all, object.type == .stage, chosen.contains("WRITE"), !chosen.contains("READ") { return "WRITE on an internal stage needs READ too." }
        if grantee.grantee == nil { return "Choose the role that gets them." }
        return nil
    }

    var statement: String? {
        grantee.grantee.map { SnowflakeGrantSQL.grant(privileges, on: object, to: $0, withGrantOption: withGrantOption) }
    }

    static func present(model: SnowflakeGrantsModel) {
        let state = SnowflakeGrantFormState(object: model.object, roles: model.roleNames, databaseRoles: model.databaseRoleNames)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let statement = state.statement, let grantee = state.grantee.grantee,
                  let runner = model.runner() else { return nil }
            let what = state.all ? "every privilege" : SnowflakeGrantWords.list(state.privileges)
            let review = RelationalChangeState(
                title: "Grant \(what) on \(state.object.displayName) to \(grantee.displayName)?",
                message: "\(grantee.kind.title) \(grantee.displayName), and the users and roles that have it, may do it"
                    + (state.withGrantOption ? ", and grant it to others." : "."),
                actionTitle: "Grant", connection: runner, change: RelationalChange(statements: [statement], mode: .eachOnItsOwn, database: ""))
            review.onDone = { [weak model] in model?.changed(notice: "The privileges were granted to \(grantee.displayName).") }
            return review
        }
        RelationalFormFlow.present("Grant Privileges", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeGrantFormView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeGrantFormView: View {
    @Bindable var state: SnowflakeGrantFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Grant Privileges on \(state.object.type == .account ? "the Account" : state.object.displayName)",
                            subtitle: "The privileges Snowflake has for a \(state.object.type.title.lowercased()). Ownership is given with Transfer Ownership….",
                            flow: flow, syntax: syntax, problem: state.problem, width: 560) {
            SnowflakeGrantPrivilegeChecklist(privileges: state.object.type.privileges, chosen: $state.chosen, all: $state.all)
            SnowflakeGrantGranteeFields(choice: state.grantee)
            FieldRow("", width: 90) {
                Toggle("With the grant option: the role may grant them to others", isOn: $state.withGrantOption).toggleStyle(.checkbox)
            }
        }
        .font(.db(12))
    }
}

// MARK: Future grants

/// Grant on Future Objects…: privileges (or ownership) that every object of a kind made later in the database or schema
/// gets: `GRANT … ON FUTURE TABLES IN SCHEMA …`.
@Observable
final class SnowflakeFutureGrantFormState {
    let scope: SnowflakeGrantScope
    var type: SnowflakeGrantObjectType = .table { didSet { if type != oldValue { chosen = [] } } }
    var chosen: Set<String> = []
    var all = false
    /// Gives ownership of the future objects instead of privileges.
    var ownership = false
    var withGrantOption = false
    let grantee: SnowflakeGrantGranteeChoice

    init(scope: SnowflakeGrantScope, roles: [String], databaseRoles: [String]) {
        self.scope = scope
        let database: String = switch scope {
        case .database(let name): name
        case .schema(let database, _): database
        }
        grantee = SnowflakeGrantGranteeChoice(roles: roles, databaseRoles: databaseRoles, database: database)
    }

    /// The kinds future grants reach here: schemas only in a database.
    var kinds: [SnowflakeGrantObjectType] {
        if case .database = scope { return SnowflakeGrantObjectType.futureKinds }
        return SnowflakeGrantObjectType.futureKinds.filter { $0 != .schema }
    }

    var privileges: [String] { all ? [] : type.futurePrivileges.filter { chosen.contains($0) } }

    var problem: String? {
        if !ownership, !all, chosen.isEmpty { return "Choose the privileges future \(Self.plural(type).lowercased()) get." }
        if grantee.grantee == nil { return "Choose the role that gets them." }
        return nil
    }

    var statement: String? {
        guard let role = grantee.grantee else { return nil }
        return ownership ? SnowflakeGrantSQL.transferFutureOwnership(on: type, in: scope, to: role)
            : SnowflakeGrantSQL.grantFuture(privileges, on: type, in: scope, to: role, withGrantOption: withGrantOption)
    }

    /// "Tables", "Materialized Views".
    static func plural(_ type: SnowflakeGrantObjectType) -> String {
        (type.plural ?? type.keyword).capitalized
    }

    static func present(model: SnowflakeGrantsModel) {
        guard let scope = model.scope else { return }
        let state = SnowflakeFutureGrantFormState(scope: scope, roles: model.roleNames, databaseRoles: model.databaseRoleNames)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let statement = state.statement, let grantee = state.grantee.grantee,
                  let runner = model.runner() else { return nil }
            let kind = Self.plural(state.type).lowercased()
            let review = RelationalChangeState(
                title: state.ownership ? "Make \(grantee.displayName) the owner of future \(kind) in \(scope.displayName)?"
                    : "Grant privileges on future \(kind) in \(scope.displayName) to \(grantee.displayName)?",
                message: "Each \(state.type.title.lowercased()) made in \(scope.displayName) from now on "
                    + (state.ownership ? "is owned by \(grantee.displayName)." : "gives \(grantee.displayName) these privileges; ones made before are left as they are."),
                actionTitle: "Grant", connection: runner, change: RelationalChange(statements: [statement], mode: .eachOnItsOwn, database: ""),
                notes: scope.isDatabase ? ["Future grants in a schema come first: where a schema has its own for \(kind), these don’t apply there."] : [])
            review.onDone = { [weak model] in model?.changed(notice: "The future grant was made.") }
            return review
        }
        RelationalFormFlow.present("Future Grants", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeFutureGrantFormView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

extension SnowflakeGrantScope {
    var isDatabase: Bool { if case .database = self { true } else { false } }
}

private struct SnowflakeFutureGrantFormView: View {
    @Bindable var state: SnowflakeFutureGrantFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Grant on Future Objects in \(state.scope.displayName)", subtitle: "What objects of a kind made here later get.",
                            flow: flow, syntax: syntax, problem: state.problem, width: 560) {
            FieldRow("Future", width: 90) {
                Picker("Kind", selection: $state.type) {
                    ForEach(state.kinds) { type in Text(SnowflakeFutureGrantFormState.plural(type)).tag(type) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Kind of object")
            }
            FieldRow("Give", width: 90) {
                Picker("Give", selection: $state.ownership) {
                    Text("Privileges").tag(false)
                    Text("Ownership").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Give privileges or ownership")
            }
            if !state.ownership {
                SnowflakeGrantPrivilegeChecklist(privileges: state.type.futurePrivileges, chosen: $state.chosen, all: $state.all)
            }
            SnowflakeGrantGranteeFields(choice: state.grantee)
            if !state.ownership {
                FieldRow("", width: 90) {
                    Toggle("With the grant option", isOn: $state.withGrantOption).toggleStyle(.checkbox)
                }
            }
        }
        .font(.db(12))
    }
}

// MARK: Ownership

/// Transfer Ownership…: the object to another role (`GRANT OWNERSHIP … TO ROLE …`), its grants copied or revoked.
@Observable
final class SnowflakeOwnershipFormState {
    let object: SnowflakeGrantObject
    let owner: SnowflakeGrantee?
    var currentGrants: SnowflakeCurrentGrants = .copy
    let grantee: SnowflakeGrantGranteeChoice

    init(object: SnowflakeGrantObject, owner: SnowflakeGrantee?, roles: [String], databaseRoles: [String]) {
        self.object = object
        self.owner = owner
        grantee = SnowflakeGrantGranteeChoice(roles: roles, databaseRoles: databaseRoles, database: object.type.level == .schema ? object.database : nil)
    }

    var problem: String? {
        guard let role = grantee.grantee else { return "Choose the role that will own it." }
        if role == owner { return "\(role.displayName) owns it already." }
        return nil
    }

    var statement: String? {
        grantee.grantee.map { SnowflakeGrantSQL.transferOwnership(of: object, to: $0, currentGrants: currentGrants) }
    }

    static func present(model: SnowflakeGrantsModel) {
        let state = SnowflakeOwnershipFormState(object: model.object, owner: model.owner, roles: model.roleNames, databaseRoles: model.databaseRoleNames)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let statement = state.statement, let grantee = state.grantee.grantee,
                  let runner = model.runner() else { return nil }
            let review = RelationalChangeState(
                title: "Make \(grantee.displayName) the owner of \(state.object.displayName)?",
                message: (state.owner.map { "\($0.displayName) stops owning it. " } ?? "")
                    + (state.currentGrants == .copy ? "The privileges others have on it are kept." : "The privileges others have on it are revoked."),
                actionTitle: "Transfer Ownership", isDestructive: state.currentGrants == .revoke, connection: runner,
                change: RelationalChange(statements: [statement], mode: .eachOnItsOwn, database: ""))
            review.onDone = { [weak model] in model?.changed(notice: "\(grantee.displayName) owns \(state.object.displayName) now.") }
            return review
        }
        RelationalFormFlow.present("Transfer Ownership", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeOwnershipFormView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeOwnershipFormView: View {
    @Bindable var state: SnowflakeOwnershipFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Transfer Ownership of \(state.object.displayName)",
                            subtitle: state.owner.map { "Owned by \($0.displayName) now. The owner may do anything to it, and grant it." } ?? "The owner may do anything to it.",
                            flow: flow, syntax: syntax, problem: state.problem, width: 520) {
            SnowflakeGrantGranteeFields(choice: state.grantee, label: "New owner")
            FieldRow("Its grants", width: 90) {
                Picker("Its grants", selection: $state.currentGrants) {
                    Text("Keep them (COPY CURRENT GRANTS)").tag(SnowflakeCurrentGrants.copy)
                    Text("Revoke them (REVOKE CURRENT GRANTS)").tag(SnowflakeCurrentGrants.revoke)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
                .accessibilityLabel("What happens to its grants")
            }
        }
        .font(.db(12))
    }
}
