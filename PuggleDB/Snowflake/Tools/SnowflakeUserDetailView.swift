import AppKit
import PuggleDBKit
import SwiftUI

/// The selected user's side of Users and Roles: its commands, then how it signs in (its password, its public keys with
/// the fingerprints Snowflake shows for them, its programmatic access tokens), its defaults, its roles and its names.
struct SnowflakeUserDetailView: View {
    @Bindable var model: SnowflakeUsersAndRolesModel
    let user: SnowflakeUser

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: user.isService ? "gearshape.fill" : "person.fill").foregroundStyle(Theme.accent)
                Text(user.name).font(.db(14, .semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled).layoutPriority(1)
                SnowflakeUserBadges(user: user)
                Spacer(minLength: 0)
                if model.isLoadingDetail { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)
            actions
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if user.isPartial {
                        SnowflakeGrantProblemBox(text: "The session’s role sees only this user’s name: its owner, or a role with MANAGE GRANTS, sees the rest.",
                                                 symbol: "eye.slash", color: Theme.textSecondary)
                    }
                    if let problem = model.userProblem { SnowflakeGrantProblemBox(text: problem) }
                    SnowflakeUserSignInSection(user: user, description: model.userDescription, networkPolicy: model.userNetworkPolicy)
                    SnowflakeUserKeysSection(model: model, user: user)
                    SnowflakeUserTokensSection(model: model)
                    SnowflakeUserDefaultsSection(user: user, description: model.userDescription)
                    SnowflakeUserRolesSection(model: model)
                    SnowflakeUserNamesSection(user: user, description: model.userDescription)
                }
                .padding(12)
            }
        }
        .background(Theme.canvas)
    }

    private var actions: some View {
        HStack(spacing: 4) {
            let refusal = model.changeRefusal
            BarButton(title: "Edit…", symbol: "pencil", help: refusal ?? "Change the user’s properties", isDisabled: refusal != nil) { model.editUser() }
            if user.type != .service {
                BarButton(title: "Set Password…", symbol: "key", help: refusal ?? "Give the user a new password", isDisabled: refusal != nil) { model.setPassword() }
            }
            BarButton(title: user.isDisabled ? "Enable…" : "Disable…", symbol: user.isDisabled ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.xmark",
                      help: refusal ?? (user.isDisabled ? "Let the user sign in again" : "Stop the user signing in"), isDisabled: refusal != nil) {
                model.toggleDisabled()
            }
            if user.isLocked {
                BarButton(title: "Unlock…", symbol: "lock.open", help: refusal ?? "Lift the lock failed sign-ins put on the user", isDisabled: refusal != nil) {
                    model.unlockUser()
                }
            }
            Spacer()
            BarButton(title: "Drop…", symbol: "trash", help: refusal ?? "Drop the user", isDisabled: refusal != nil) { model.dropUser() }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}

private struct SnowflakeUserSignInSection: View {
    let user: SnowflakeUser
    let description: SnowflakeUserDescription?
    let networkPolicy: String?

    var body: some View {
        SnowflakeGrantSection(title: "Signing In") {
            SnowflakeGrantFactRow(label: "Login name", value: description?.value("LOGIN_NAME") ?? user.loginName, isCode: true)
            SnowflakeGrantFactRow(label: "Type", value: user.type?.title ?? "Not set (a person)")
            SnowflakeGrantFactRow(label: "Password", value: passwordText)
            if let changed = description?.value("PASSWORD_LAST_SET_TIME") {
                SnowflakeGrantFactRow(label: "Password set", value: SnowflakeGrantWords.when(changed), help: changed)
            }
            if user.type?.isPerson ?? true {
                SnowflakeGrantFactRow(label: "Multi-factor", value: user.hasMFA ? "Enrolled" : "Not enrolled")
            }
            SnowflakeGrantFactRow(label: "Last sign-in", value: SnowflakeGrantWords.when(user.lastSuccessLogin), help: user.lastSuccessLogin)
            SnowflakeGrantFactRow(label: "Disabled", value: user.isDisabled ? "Yes: it can’t sign in" : "No")
            SnowflakeGrantFactRow(label: "Locked", value: lockText)
            SnowflakeGrantFactRow(label: "Expires", value: expiryText)
            SnowflakeGrantFactRow(label: "Network policy", value: networkPolicy ?? "The account’s, if it has one", isCode: networkPolicy != nil)
        }
    }

    private var passwordText: String {
        if user.type == .service { return "None: a service user signs in with a key pair or a token" }
        guard user.hasPassword else { return "None" }
        return user.mustChangePassword ? "Set; it must be changed at the next sign-in" : "Set"
    }

    private var lockText: String {
        if user.isLockedBySnowflake { return "Yes: Snowflake locked it" }
        guard user.isLocked else { return "No" }
        return "Yes, after failed sign-ins" + (user.lockedUntil.isEmpty ? "" : ", until \(SnowflakeGrantWords.when(user.lockedUntil))")
    }

    private var expiryText: String {
        if user.isExpired { return "Expired: it can’t sign in" }
        guard !user.daysToExpiry.isEmpty else { return "Never" }
        let days = Double(user.daysToExpiry).map { "In \(Int($0.rounded(.up)).formatted()) days" } ?? user.daysToExpiry
        return days + (user.expiresAt.isEmpty ? "" : " (\(SnowflakeGrantWords.when(user.expiresAt)))")
    }
}

private struct SnowflakeUserKeysSection: View {
    @Bindable var model: SnowflakeUsersAndRolesModel
    let user: SnowflakeUser

    var body: some View {
        SnowflakeGrantSection(title: "Public Keys", subtitle: "key-pair sign-in; two, so a key can be replaced without a gap") {
            ForEach(SnowflakeUserKeySlot.allCases) { slot in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(slot.title).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 150, alignment: .trailing)
                    Text(fingerprint(slot)).font(.code(11.5)).foregroundStyle(key(slot) == nil ? Theme.textTertiary : Theme.textPrimary)
                        .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        .help(key(slot).map { "Snowflake’s fingerprint of the key: " + $0.fingerprint } ?? "No key")
                    Spacer(minLength: 4)
                    Button("Set…") { model.setPublicKey(slot) }
                        .buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
                        .help("Paste a public key for \(slot.title.lowercased())")
                    if key(slot) != nil {
                        Button("Remove…") { model.removePublicKey(slot) }
                            .buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
                    }
                }
            }
        }
    }

    private func key(_ slot: SnowflakeUserKeySlot) -> (key: String, fingerprint: String)? {
        model.userDescription?.publicKey(slot)
    }

    private func fingerprint(_ slot: SnowflakeUserKeySlot) -> String {
        if let key = key(slot) { return key.fingerprint.isEmpty ? "Set" : key.fingerprint }
        if model.userDescription == nil, user.hasRSAPublicKey { return "Set (DESCRIBE USER shows its fingerprint)" }
        return "None"
    }
}

private struct SnowflakeUserTokensSection: View {
    @Bindable var model: SnowflakeUsersAndRolesModel

    var body: some View {
        SnowflakeGrantSection(title: "Programmatic Access Tokens", subtitle: "secrets shown once, when added") {
            Button("Add Token…") { model.addToken() }.buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
        } content: {
            if let problem = model.tokensProblem {
                SnowflakeGrantProblemBox(text: problem, color: Theme.textSecondary)
            } else if model.userTokens.isEmpty {
                Text("None.").font(.db(12)).foregroundStyle(Theme.textTertiary)
            }
            ForEach(model.userTokens) { token in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "key.horizontal").font(.system(size: 11)).foregroundStyle(token.isActive ? Theme.accent : Theme.textTertiary)
                        .accessibilityLabel("Token")
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(token.name).font(.code(12, .semibold)).textSelection(.enabled)
                            if !token.status.isEmpty {
                                RelationalBadge(text: token.status.capitalized, color: token.isActive ? Theme.success : Theme.textSecondary)
                            }
                        }
                        Text(details(token)).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button("Remove…") { model.removeToken(token) }.buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
                }
                .contextMenu {
                    Button("Remove…") { model.removeToken(token) }.disabled(model.changeRefusal != nil)
                    Button("Copy Name") { SnowflakeGrantWords.copy(token.name) }
                }
            }
        }
    }

    private func details(_ token: SnowflakeUserToken) -> String {
        var parts = [token.roleRestriction.isEmpty ? "Any of the user’s roles" : "Only as \(token.roleRestriction)"]
        if !token.expiresAt.isEmpty { parts.append("expires \(SnowflakeGrantWords.when(token.expiresAt))") }
        if !token.comment.isEmpty { parts.append(token.comment) }
        return parts.joined(separator: " · ")
    }
}

private struct SnowflakeUserDefaultsSection: View {
    let user: SnowflakeUser
    let description: SnowflakeUserDescription?

    var body: some View {
        SnowflakeGrantSection(title: "Defaults", subtitle: "where its sessions start") {
            SnowflakeGrantFactRow(label: "Warehouse", value: description?.value("DEFAULT_WAREHOUSE") ?? user.defaultWarehouse, isCode: true)
            SnowflakeGrantFactRow(label: "Namespace", value: description?.value("DEFAULT_NAMESPACE") ?? user.defaultNamespace, isCode: true)
            SnowflakeGrantFactRow(label: "Role", value: description?.value("DEFAULT_ROLE") ?? user.defaultRole, isCode: true)
            SnowflakeGrantFactRow(label: "Secondary roles", value: secondaryText)
        }
    }

    private var secondaryText: String {
        switch user.usesAllSecondaryRoles {
        case true?: "All its roles, beside its primary role"
        case false?: "None: its primary role only"
        case nil: "Not set"
        }
    }
}

private struct SnowflakeUserRolesSection: View {
    @Bindable var model: SnowflakeUsersAndRolesModel

    var body: some View {
        SnowflakeGrantSection(title: "Roles", subtitle: "granted to the user") {
            Button("Grant Role…") { model.grantRoleToUser() }.buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
        } content: {
            if model.userRoles.isEmpty {
                Text(model.isLoadingDetail ? "Reading…" : "None beyond PUBLIC, which every user has.").font(.db(12)).foregroundStyle(Theme.textTertiary)
            }
            ForEach(model.userRoles) { grant in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    SnowflakeGranteeLabel(grantee: grant.role)
                    if !grant.grantedBy.isEmpty {
                        Text("granted by \(grant.grantedBy)").font(.db(11.5)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button("Revoke…") { model.revoke(grant) }.buttonStyle(.borderless).font(.db(11.5)).disabled(model.changeRefusal != nil)
                }
                .contextMenu {
                    Button("Revoke…") { model.revoke(grant) }.disabled(model.changeRefusal != nil)
                    Button("Show Role") { model.select(role: grant.role.name) }
                }
            }
        }
    }
}

private struct SnowflakeUserNamesSection: View {
    let user: SnowflakeUser
    let description: SnowflakeUserDescription?

    var body: some View {
        SnowflakeGrantSection(title: "Names and Notes") {
            SnowflakeGrantFactRow(label: "Display name", value: description?.value("DISPLAY_NAME") ?? user.displayName)
            if user.type?.isPerson ?? true {
                SnowflakeGrantFactRow(label: "Name", value: [description?.value("FIRST_NAME") ?? user.firstName, description?.value("MIDDLE_NAME") ?? "",
                                                            description?.value("LAST_NAME") ?? user.lastName].filter { !$0.isEmpty }.joined(separator: " "))
            }
            SnowflakeGrantFactRow(label: "Email", value: description?.value("EMAIL") ?? user.email)
            SnowflakeGrantFactRow(label: "Comment", value: description?.value("COMMENT") ?? user.comment)
            SnowflakeGrantFactRow(label: "Owner", value: user.owner, isCode: true)
            SnowflakeGrantFactRow(label: "Made", value: SnowflakeGrantWords.when(user.createdOn), help: user.createdOn)
        }
    }
}
