import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: New User and Edit User

/// New User… and Edit…: a user's properties (`SnowflakeUserDraft`), then CREATE USER or ALTER USER for review, the
/// password shown hidden. A pasted public key is read as it's pasted, with the fingerprint Snowflake will show for it.
@Observable
final class SnowflakeUserFormState {
    /// The user as it was, when editing; nil for a new one.
    let original: SnowflakeUserDraft?
    var draft: SnowflakeUserDraft
    /// The text pasted into each public key's field.
    var keyTexts: [SnowflakeUserKeySlot: String] = [:]
    /// The keys to remove (when editing, and nothing new is pasted).
    var removesKey: Set<SnowflakeUserKeySlot> = []
    /// The account's roles, for the default role.
    let roles: [String]

    init(original: SnowflakeUserDraft?, roles: [String]) {
        self.original = original
        draft = original ?? SnowflakeUserDraft()
        self.roles = roles
    }

    var isNew: Bool { original == nil }

    /// The key pasted for a slot, or why it can't be one; nil for nothing pasted.
    func pasted(_ slot: SnowflakeUserKeySlot) -> Result<SnowflakeUserPublicKey, SnowflakeUserPublicKey.Problem>? {
        let text = keyTexts[slot] ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do { return .success(try SnowflakeUserPublicKey(pasted: text)) } catch { return .failure(error) }
    }

    /// The fingerprint of the key a slot has now, when editing.
    func currentFingerprint(_ slot: SnowflakeUserKeySlot) -> String? {
        guard let original else { return nil }
        let body = slot == .first ? original.publicKey : original.publicKey2
        return body.isEmpty ? nil : SnowflakeUserPublicKey.fingerprint(ofBody: body) ?? "a key"
    }

    /// The draft with its public keys as pasted, removed or kept.
    var finalDraft: SnowflakeUserDraft {
        var draft = draft
        for slot in SnowflakeUserKeySlot.allCases {
            let kept = original.map { slot == .first ? $0.publicKey : $0.publicKey2 } ?? ""
            let body: String = if case .success(let key)? = pasted(slot) { key.body } else if removesKey.contains(slot) { "" } else { kept }
            if slot == .first { draft.publicKey = body } else { draft.publicKey2 = body }
        }
        draft.name = draft.name.trimmingCharacters(in: .whitespaces)
        return draft
    }

    var change: SnowflakeUserChange {
        original.map { SnowflakeUserSQL.alter($0, to: finalDraft) } ?? SnowflakeUserSQL.create(finalDraft)
    }

    var problem: String? {
        for slot in SnowflakeUserKeySlot.allCases {
            if case .failure(let problem)? = pasted(slot) { return slot.title + ": " + problem.message }
        }
        if let problem = finalDraft.problem { return problem }
        if !isNew, change.isEmpty { return "Nothing is changed yet." }
        return nil
    }

    static func present(original: SnowflakeUserDraft?, model: SnowflakeUsersAndRolesModel) {
        let state = SnowflakeUserFormState(original: original, roles: model.roles.map(\.name))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil else { return nil }
            let change = state.change
            guard let runner = model.runner(hiding: change) else { return nil }
            let name = state.finalDraft.name
            let title = state.isNew ? "Make the user \(name)?" : "Change the user \(original?.name ?? name)?"
            let message = state.isNew
                ? "It signs in with " + (state.finalDraft.password.isEmpty ? "a key pair or a token once it has one" : "its password")
                    + "; it has PUBLIC until it’s granted roles."
                : "The changes are made one statement at a time; its sessions keep running."
            let notes = [SnowflakeGrantWords.caseNote(name, what: "user"), change.secrets.isEmpty ? nil : "The password shows as dots here; it’s sent as typed."]
                .compactMap { $0 }
            let review = RelationalChangeState(title: title, message: message, actionTitle: state.isNew ? "Make User" : "Change User", connection: runner,
                                               change: RelationalChange(statements: change.redactedStatements, mode: .eachOnItsOwn, database: ""), notes: notes)
            review.onDone = { [weak model] in model?.changed(select: (.users, name), notice: state.isNew ? "\(name) was made." : "\(name) was changed.") }
            review.onPartlyApplied = { [weak model] in model?.changed(select: (.users, original?.name ?? name), notice: nil) }
            return review
        }
        RelationalFormFlow.present(state.isNew ? "New User" : "Edit User", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeUserFormView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeUserFormView: View {
    @Bindable var state: SnowflakeUserFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: state.isNew ? "New User" : "Edit \(state.original?.name ?? "User")",
                            subtitle: "Empty fields leave a property unset. Names are as Snowflake keeps them.", flow: flow, syntax: syntax,
                            problem: state.problem, width: 620) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    SnowflakeUserIdentityFields(state: state)
                    Divider()
                    SnowflakeUserSignInFields(state: state)
                    Divider()
                    SnowflakeUserDefaultFields(state: state)
                    Divider()
                    ForEach(SnowflakeUserKeySlot.allCases) { slot in SnowflakeUserKeyField(state: state, slot: slot) }
                }
                .padding(.trailing, 12)
            }
            .frame(height: 470)
        }
        .font(.db(12))
    }
}

private struct SnowflakeUserIdentityFields: View {
    @Bindable var state: SnowflakeUserFormState

    var body: some View {
        FieldRow("Name", width: 120) {
            VStack(alignment: .leading, spacing: 3) {
                TextField("JANE", text: $state.draft.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("User name")
                if let note = SnowflakeGrantWords.caseNote(state.draft.name, what: "user") {
                    Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        FieldRow("Type", width: 120) {
            Picker("Type", selection: $state.draft.type) {
                Text("Not set (a person)").tag(SnowflakeUserType?.none)
                ForEach(SnowflakeUserType.allCases) { type in Text(type.title).tag(SnowflakeUserType?.some(type)) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("User type")
        }
        FieldRow("Login name", width: 120) {
            TextField("Its name", text: $state.draft.loginName).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Login name")
        }
        FieldRow("Display name", width: 120) {
            TextField("Its name", text: $state.draft.displayName).textFieldStyle(.roundedBorder).accessibilityLabel("Display name")
        }
        FieldRow("Name", width: 120) {
            HStack(spacing: 6) {
                TextField("First", text: $state.draft.firstName).textFieldStyle(.roundedBorder).accessibilityLabel("First name")
                TextField("Middle", text: $state.draft.middleName).textFieldStyle(.roundedBorder).accessibilityLabel("Middle name")
                TextField("Last", text: $state.draft.lastName).textFieldStyle(.roundedBorder).accessibilityLabel("Last name")
            }
            .disabled(!state.draft.isPerson)
            .help(state.draft.isPerson ? "The person’s names" : "A service user has no first, middle or last name")
        }
        FieldRow("Email", width: 120) {
            TextField("None", text: $state.draft.email).textFieldStyle(.roundedBorder).accessibilityLabel("Email")
        }
        FieldRow("Comment", width: 120) {
            TextField("None", text: $state.draft.comment).textFieldStyle(.roundedBorder).accessibilityLabel("Comment")
        }
    }
}

private struct SnowflakeUserSignInFields: View {
    @Bindable var state: SnowflakeUserFormState

    var body: some View {
        FieldRow(state.isNew ? "Password" : "New password", width: 120) {
            SecureField(state.draft.takesPassword ? (state.isNew ? "None" : "Unchanged") : "A service user has none", text: $state.draft.password)
                .textFieldStyle(.roundedBorder)
                .disabled(!state.draft.takesPassword)
                .accessibilityLabel("Password")
        }
        FieldRow("", width: 120) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Must change the password at the next sign-in", isOn: $state.draft.mustChangePassword)
                    .disabled(!state.draft.isPerson)
                Toggle("Disabled: it can’t sign in", isOn: $state.draft.isDisabled)
            }
            .toggleStyle(.checkbox)
        }
        FieldRow("Days to expiry", width: 120) {
            HStack(spacing: 6) {
                TextField("Never", text: $state.draft.daysToExpiry).textFieldStyle(.roundedBorder).frame(width: 90).accessibilityLabel("Days to expiry")
                Text("after which it can’t sign in").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
        FieldRow("Network policy", width: 120) {
            TextField("The account’s", text: $state.draft.networkPolicy).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Network policy")
        }
    }
}

private struct SnowflakeUserDefaultFields: View {
    @Bindable var state: SnowflakeUserFormState

    var body: some View {
        FieldRow("Default role", width: 120) {
            Picker("Default role", selection: $state.draft.defaultRole) {
                Text("None").tag("")
                if !state.draft.defaultRole.isEmpty, !state.roles.contains(state.draft.defaultRole) {
                    Text(state.draft.defaultRole).tag(state.draft.defaultRole)
                }
                ForEach(state.roles, id: \.self) { role in Text(role).tag(role) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Default role")
        }
        FieldRow("Secondary roles", width: 120) {
            Picker("Secondary roles", selection: $state.draft.secondaryRoles) {
                Text("Not set").tag(SnowflakeSecondaryRoles?.none)
                Text("All its roles").tag(SnowflakeSecondaryRoles?.some(.all))
                Text("Its primary role only").tag(SnowflakeSecondaryRoles?.some(.primaryOnly))
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Default secondary roles")
        }
        FieldRow("Default warehouse", width: 120) {
            TextField("None", text: $state.draft.defaultWarehouse).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Default warehouse")
        }
        FieldRow("Default namespace", width: 120) {
            TextField("None (a database, or DATABASE.SCHEMA)", text: $state.draft.defaultNamespace).textFieldStyle(.roundedBorder).font(.code(12))
                .accessibilityLabel("Default namespace")
        }
    }
}

/// A public key's field: paste a PEM (or its base64), and see the fingerprint Snowflake will show for it.
private struct SnowflakeUserKeyField: View {
    @Bindable var state: SnowflakeUserFormState
    let slot: SnowflakeUserKeySlot

    var body: some View {
        FieldRow(slot.title, width: 120) {
            VStack(alignment: .leading, spacing: 4) {
                TextEditor(text: Binding(get: { state.keyTexts[slot] ?? "" }, set: { state.keyTexts[slot] = $0 }))
                    .font(.code(10.5))
                    .frame(height: 52)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
                    .accessibilityLabel(slot.title)
                    .overlay(alignment: .topLeading) {
                        if (state.keyTexts[slot] ?? "").isEmpty {
                            Text("Paste -----BEGIN PUBLIC KEY----- …").font(.code(10.5)).foregroundStyle(Theme.textTertiary).padding(5).allowsHitTesting(false)
                        }
                    }
                SnowflakeUserKeyCaption(result: state.pasted(slot), current: state.currentFingerprint(slot))
                if state.currentFingerprint(slot) != nil, state.pasted(slot) == nil {
                    Toggle("Remove it", isOn: Binding(get: { state.removesKey.contains(slot) },
                                                      set: { if $0 { state.removesKey.insert(slot) } else { state.removesKey.remove(slot) } }))
                        .toggleStyle(.checkbox)
                }
            }
        }
    }
}

/// Under a key's field: the pasted key's fingerprint and size, why it isn't one, or the key the user has now.
struct SnowflakeUserKeyCaption: View {
    let result: Result<SnowflakeUserPublicKey, SnowflakeUserPublicKey.Problem>?
    let current: String?

    var body: some View {
        switch result {
        case .success(let key)?:
            Label("\(key.bits)-bit RSA key, fingerprint \(key.fingerprint)", systemImage: "checkmark.seal")
                .font(.db(11)).foregroundStyle(Theme.success).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        case .failure(let problem)?:
            Label(problem.message, systemImage: "exclamationmark.triangle.fill")
                .font(.db(11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
        case nil:
            Text(current.map { "Now: \($0). Paste a key to replace it." } ?? "None. The fingerprint shows as you paste.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: Set Password

/// Set Password…: a new password, typed twice, for ALTER USER … SET PASSWORD (shown hidden in its review).
@Observable
final class SnowflakeUserPasswordFormState {
    let user: SnowflakeUser
    var password = ""
    var confirmation = ""
    var mustChange = true

    init(user: SnowflakeUser) {
        self.user = user
    }

    var isPerson: Bool { user.type?.isPerson ?? true }

    var problem: String? {
        if password.isEmpty { return "Type the new password." }
        if password != confirmation { return "The two passwords aren’t the same." }
        return nil
    }

    var change: SnowflakeUserChange { SnowflakeUserSQL.setPassword(user.name, password, mustChange: isPerson ? mustChange : nil) }

    static func present(user: SnowflakeUser, model: SnowflakeUsersAndRolesModel) {
        let state = SnowflakeUserPasswordFormState(user: user)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil else { return nil }
            let change = state.change
            guard let runner = model.runner(hiding: change) else { return nil }
            let review = RelationalChangeState(
                title: "Set \(user.name)’s password?",
                message: state.isPerson && state.mustChange ? "\(user.name) signs in with it once, then must choose another." : "\(user.name) signs in with it from now on.",
                actionTitle: "Set Password", connection: runner,
                change: RelationalChange(statements: change.redactedStatements, mode: .eachOnItsOwn, database: ""),
                notes: ["The password shows as dots here; it’s sent as typed."])
            review.onDone = { [weak model] in model?.changed(select: (.users, user.name), notice: "\(user.name)’s password was set.") }
            return review
        }
        RelationalFormFlow.present("Set Password", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeUserPasswordView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeUserPasswordView: View {
    @Bindable var state: SnowflakeUserPasswordFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Set \(state.user.name)’s Password", subtitle: "Snowflake checks it against the account’s password policy.", flow: flow,
                            syntax: syntax, problem: state.problem, width: 480) {
            FieldRow("Password", width: 100) {
                SecureField("New password", text: $state.password).textFieldStyle(.roundedBorder).accessibilityLabel("New password")
            }
            FieldRow("Again", width: 100) {
                SecureField("The same", text: $state.confirmation).textFieldStyle(.roundedBorder).accessibilityLabel("New password again")
            }
            if state.isPerson {
                FieldRow("", width: 100) {
                    Toggle("Must change it at the next sign-in", isOn: $state.mustChange).toggleStyle(.checkbox)
                }
            }
        }
        .font(.db(12))
    }
}

// MARK: Public Key

/// Public key Set…: a pasted key for one of the user's two slots, with its fingerprint, for ALTER USER … SET
/// RSA_PUBLIC_KEY (or _2). Two slots let a key be replaced without a gap: set the new one in the other slot, move the
/// clients over, then remove the old one.
@Observable
final class SnowflakeUserKeyFormState {
    let user: SnowflakeUser
    var slot: SnowflakeUserKeySlot
    var text = ""

    init(user: SnowflakeUser, slot: SnowflakeUserKeySlot) {
        self.user = user
        self.slot = slot
    }

    var key: Result<SnowflakeUserPublicKey, SnowflakeUserPublicKey.Problem> {
        do { return .success(try SnowflakeUserPublicKey(pasted: text)) } catch { return .failure(error) }
    }

    var problem: String? {
        if case .failure(let problem) = key { return problem.message }
        return nil
    }

    static func present(user: SnowflakeUser, slot: SnowflakeUserKeySlot, model: SnowflakeUsersAndRolesModel) {
        let state = SnowflakeUserKeyFormState(user: user, slot: slot)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, case .success(let key) = state.key, let runner = model.runner() else { return nil }
            let slot = state.slot
            let review = RelationalChangeState(
                title: "Set \(user.name)’s \(slot.title.lowercased())?", message: "Clients sign in as \(user.name) with the private key that goes with it.",
                actionTitle: "Set Key", connection: runner,
                change: RelationalChange(statements: [SnowflakeUserSQL.setPublicKey(user.name, slot: slot, key: key)], mode: .eachOnItsOwn, database: ""),
                notes: ["Its fingerprint is \(key.fingerprint): DESCRIBE USER shows the same one once it’s set."])
            review.onDone = { [weak model] in model?.changed(select: (.users, user.name), notice: "\(user.name)’s \(slot.title.lowercased()) was set.") }
            return review
        }
        RelationalFormFlow.present("Public Key", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeUserKeyView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeUserKeyView: View {
    @Bindable var state: SnowflakeUserKeyFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Set \(state.user.name)’s Public Key", subtitle: "Paste the public key (often rsa_key.pub), never the private one.",
                            flow: flow, syntax: syntax, problem: state.problem, width: 560) {
            FieldRow("Slot", width: 70) {
                Picker("Slot", selection: $state.slot) {
                    ForEach(SnowflakeUserKeySlot.allCases) { slot in Text(slot.title).tag(slot) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Key slot")
            }
            FieldRow("Key", width: 70) {
                VStack(alignment: .leading, spacing: 4) {
                    TextEditor(text: $state.text)
                        .font(.code(10.5))
                        .frame(height: 120)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
                        .accessibilityLabel("Public key")
                    SnowflakeUserKeyCaption(result: state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : state.key, current: nil)
                }
            }
        }
        .font(.db(12))
    }
}

// MARK: Programmatic access tokens

/// Add Token…: a programmatic access token for the user (ALTER USER … ADD PROGRAMMATIC ACCESS TOKEN), limited to a role
/// or not, for some days. Its secret is shown once, after it's made (`SnowflakeUserTokenSecretState`).
@Observable
final class SnowflakeUserTokenFormState {
    let user: SnowflakeUser
    let roles: [String]
    var name = ""
    var roleRestriction = ""
    var days = "15"
    var comment = ""

    init(user: SnowflakeUser, roles: [String]) {
        self.user = user
        self.roles = roles
    }

    var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Type a name for the token." }
        if !days.isEmpty, (Int(days) ?? 0) < 1 { return "Days to expiry is a whole number of days, 1 or more." }
        if user.isService, roleRestriction.isEmpty { return "A service user’s token is limited to one role: choose it." }
        return nil
    }

    var statement: String {
        SnowflakeUserSQL.addToken(user: user.name, name: name.trimmingCharacters(in: .whitespaces), roleRestriction: roleRestriction, daysToExpiry: Int(days),
                                  comment: comment)
    }

    static func present(user: SnowflakeUser, model: SnowflakeUsersAndRolesModel) {
        let state = SnowflakeUserTokenFormState(user: user, roles: model.roles.map(\.name))
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let runner = model.runner() else { return nil }
            let name = state.name.trimmingCharacters(in: .whitespaces)
            let review = RelationalChangeState(
                title: "Add the token \(name) for \(user.name)?",
                message: "Snowflake shows its secret once, when it’s made: PuggleDB shows it then, for you to copy.",
                actionTitle: "Add Token", connection: runner,
                change: RelationalChange(statements: [state.statement], mode: .eachOnItsOwn, database: ""))
            review.onDone = { [weak model, weak runner] in
                model?.changed(select: (.users, user.name), notice: "The token \(name) was added for \(user.name).")
                guard let model, let token = runner?.token else { return }
                Task { @MainActor in SnowflakeUserTokenSecretState.present(user: user.name, name: token.name.isEmpty ? name : token.name, secret: token.secret,
                                                                           over: model.hostWindow) }
            }
            return review
        }
        RelationalFormFlow.present("Add Token", over: model.hostWindow, flow: flow, form: state) {
            SnowflakeUserTokenView(state: state, flow: flow, syntax: model.connection.dialect ?? SnowflakeDialect())
        }
    }
}

private struct SnowflakeUserTokenView: View {
    @Bindable var state: SnowflakeUserTokenFormState
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Add a Token for \(state.user.name)", subtitle: "A programmatic access token signs in where a password would, for scripts and tools.",
                            flow: flow, syntax: syntax, problem: state.problem, width: 520) {
            FieldRow("Name", width: 110) {
                TextField("CI_TOKEN", text: $state.name).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Token name")
            }
            FieldRow("Limited to", width: 110) {
                Picker("Limited to", selection: $state.roleRestriction) {
                    Text(state.user.isService ? "Choose a Role" : "Any of its roles").tag("")
                    ForEach(state.roles, id: \.self) { role in Text(role).tag(role) }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Role restriction")
            }
            FieldRow("Days to expiry", width: 110) {
                HStack(spacing: 6) {
                    TextField("15", text: $state.days).textFieldStyle(.roundedBorder).frame(width: 70).accessibilityLabel("Days to expiry")
                    Text("Snowflake’s default is 15").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
            }
            FieldRow("Comment", width: 110) {
                TextField("None", text: $state.comment).textFieldStyle(.roundedBorder).accessibilityLabel("Comment")
            }
        }
        .font(.db(12))
    }
}

/// The sheet that shows a new token's secret, the one time Snowflake gives it: hidden until shown, with Copy.
@Observable
final class SnowflakeUserTokenSecretState {
    /// The sheet shown, for the self-tests.
    static weak var shown: SnowflakeUserTokenSecretState?

    let user: String
    let name: String
    let secret: String
    var isRevealed = false
    var isCopied = false
    @ObservationIgnored var close: () -> Void = {}

    init(user: String, name: String, secret: String) {
        self.user = user
        self.name = name
        self.secret = secret
    }

    func copy() {
        SnowflakeGrantWords.copy(secret)
        isCopied = true
    }

    static func present(user: String, name: String, secret: String, over window: NSWindow?) {
        let state = SnowflakeUserTokenSecretState(user: user, name: name, secret: secret)
        shown = state
        RelationalSheet.present("Token Secret", over: window) { closer in
            state.close = { [weak state] in
                closer.close()
                if SnowflakeUserTokenSecretState.shown === state { SnowflakeUserTokenSecretState.shown = nil }
            }
            return SnowflakeUserTokenSecretView(state: state)
        }
    }
}

private struct SnowflakeUserTokenSecretView: View {
    @Bindable var state: SnowflakeUserTokenSecretState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "key.horizontal.fill").foregroundStyle(Theme.accent)
                Text("Copy the Token’s Secret Now").font(.db(15, .bold))
            }
            Text("This is the secret of \(state.user)’s token \(state.name). Snowflake shows it this once: copy it and keep it somewhere safe, as you would a password.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(state.isRevealed ? state.secret : String(repeating: "•", count: 32))
                    .font(.code(12))
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    .accessibilityLabel(state.isRevealed ? "Token secret" : "Token secret, hidden")
                Button(state.isRevealed ? "Hide" : "Show") { state.isRevealed.toggle() }
            }
            HStack {
                if state.isCopied {
                    Label("Copied", systemImage: "checkmark.circle.fill").font(.db(12)).foregroundStyle(Theme.success)
                }
                Spacer()
                Button("Copy Secret") { state.copy() }
                Button("Done") { state.close() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 520)
    }
}
