import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Set Up IAM Sign-In… (Connection menu, and the cluster view): what it takes for someone to sign in to an Aurora
/// cluster with an IAM token rather than a password, in three parts:
/// 1. **The database user:** `CREATE USER … IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'` (the administration
///    layer's `MySQLAccounts` writer) with the grants chosen, shown as SQL to copy, or applied here on this connection
///    (which needs to be allowed to create users, as the master user is; a production connection asks again first),
///    then read back from the server, the window's Users read again;
/// 2. **The IAM policy:** `rds-db:connect` for that user on the cluster's resource ID, as JSON to copy into IAM for the
///    user or role whose keys will sign in;
/// 3. **The cluster's setting:** whether IAM database authentication is turned on, from Amazon RDS (with the
///    connection's AWS keys).
///
/// On a MySQL connection whose server is Aurora, which has no AWS keys and signs in only with a password, the SQL and
/// the policy are there all the same; the sheet says it's a MySQL connection where the cluster's setting would be, and
/// offers to make it an Amazon Aurora MySQL connection (`makeAurora`).
@Observable
final class AuroraIAMSetupModel {
    /// What the new user may do in the database chosen.
    enum Access: String, CaseIterable, Identifiable {
        case readOnly, readWrite, everything

        var id: Self { self }

        var title: String {
            switch self {
            case .readOnly: "Read only"
            case .readWrite: "Read and change rows"
            case .everything: "Everything"
            }
        }

        var privileges: [String] {
            switch self {
            case .readOnly: ["SELECT", "SHOW VIEW"]
            case .readWrite: ["SELECT", "INSERT", "UPDATE", "DELETE", "EXECUTE", "SHOW VIEW", "CREATE TEMPORARY TABLES", "LOCK TABLES"]
            case .everything: ["ALL PRIVILEGES"]
            }
        }
    }

    let connection: RelationalOpenConnection
    /// The databases to choose from (the system's left out).
    let databases: [String]
    var userName: String
    /// The database the grants are on; empty for every database.
    var database: String {
        get { chosenDatabase.text }
        set { chosenDatabase = ScalarName(newValue) }
    }
    /// `database` by its name's scalars, for its picker: MySQL keeps `é` and `e` with U+0301 as two, and choosing the
    /// other of two such names is a change.
    var chosenDatabase: ScalarName
    var access: Access = .readWrite
    /// The user may sign in only over TLS (`REQUIRE SSL`), as IAM tokens go only over TLS anyway.
    var requiresTLS = true

    /// The cluster as Amazon RDS describes it, for its resource ID and IAM setting.
    private(set) var cluster: AuroraCluster?
    private(set) var clusterProblem: String?
    private(set) var isReadingCluster = false
    private(set) var isApplying = false
    /// What applying did, and what the server says about the user now.
    private(set) var applied: String?
    private(set) var applyError: String?
    /// Applies the statements as the administration's changes are applied: a production connection asks again first, and
    /// a refusal keeps what was applied before it (`runner.applied`).
    let runner = MySQLServerChangeRunner()
    @ObservationIgnored var close: () -> Void = {}
    /// Make It an Aurora Connection…, for a MySQL connection: the window closes the sheet, then makes it one.
    @ObservationIgnored var makeAurora: () -> Void = {}
    /// The sheet showing it now, for the self-test.
    static weak var shown: AuroraIAMSetupModel?

    /// What the sheet says for a MySQL connection, which can't check the cluster's IAM setting or sign in with IAM; nil
    /// for an Amazon Aurora MySQL connection.
    var mySQLConnectionNote: String? {
        connection.isSavedAsMySQL ? AuroraConnectionSettings.noIAMSentence(connection.name) : nil
    }

    init(connection: RelationalOpenConnection, userName: String? = nil) {
        self.connection = connection
        databases = (connection.databases ?? []).filter { !$0.isSystem }.map(\.name)
        let own = connection.initialDatabase
        chosenDatabase = ScalarName(databases.containsByScalars(own) ? own : (databases.first ?? ""))
        if let userName {
            self.userName = userName
        } else if case .awsIAM(let user)? = connection.mySQLProfile?.authentication {
            self.userName = user
        } else {
            self.userName = ""
        }
    }

    private var server: MySQLServerInfo? {
        #if DEBUG
        if let sampleServer { return sampleServer }
        #endif
        return connection.mySQLServerInfo
    }

    #if DEBUG
    /// Made-up values for a screenshot: the server the SQL is written for, and the cluster (nothing is read).
    @ObservationIgnored private var sampleServer: MySQLServerInfo?

    func showSample(server: MySQLServerInfo, cluster: AuroraCluster) {
        sampleServer = server
        self.cluster = cluster
    }
    #endif

    var account: MySQLAccountName { MySQLAccountName(user: userName.trimmingCharacters(in: .whitespaces), host: "%") }

    var draft: MySQLAccountDraft {
        MySQLAccountDraft(name: account, authentication: .awsIAM, tls: requiresTLS ? .ssl : .none,
                          comment: "Signs in with an IAM token (rds-db:connect)")
    }

    var grants: [MySQLGrant] {
        let level: MySQLPrivilegeLevel = database.isEmpty ? .global : .database(exactly: database, partialRevokes: false)
        return [MySQLGrant(grantee: account, level: level, privileges: access.privileges)]
    }

    /// What's wrong with the choices, as sentences; Apply is off while there are any.
    var problems: [String] {
        guard !account.user.isEmpty else { return ["Type the database user’s name."] }
        guard let server else { return ["“\(connection.name)” isn’t connected."] }
        return MySQLAccounts.problems(draft, server: server) + MySQLAccounts.grantProblems(for: account, from: [], to: grants, server: server)
    }

    /// The statements: the user, then its grants.
    var change: MySQLServerAdminChange? {
        guard let server, !account.user.isEmpty else { return nil }
        return MySQLAccounts.create(draft, server: server).appending(MySQLAccounts.grantChanges(for: account, from: [], to: grants, server: server))
    }

    /// The SQL shown (and copied: an IAM user has no password to hide).
    var sql: String { change?.redactedScript ?? "" }

    /// The AWS account the cluster is in, when something PuggleDB read names it (the managed secret's ARN).
    var accountID: String? {
        let arn = cluster?.masterUserSecretARN ?? connection.awsSettings?.managedSecretARN
        let parts = arn?.split(separator: ":", omittingEmptySubsequences: false) ?? []
        guard parts.count > 4, parts[4].count == 12, parts[4].allSatisfy(\.isNumber) else { return nil }
        return String(parts[4])
    }

    var region: String { connection.awsSettings?.region ?? MySQLAWSSettings.defaultRegion }

    /// The resource the policy names: `arn:aws:rds-db:<region>:<account>:dbuser:<cluster resource ID>/<user>`.
    var resourceARN: String {
        let partition = region.hasPrefix("cn-") ? "aws-cn" : (region.hasPrefix("us-gov-") ? "aws-us-gov" : "aws")
        let resource = cluster?.resourceID.isEmpty == false ? cluster!.resourceID : (connection.awsSettings?.clusterResourceID ?? "*")
        return "arn:\(partition):rds-db:\(region):\(accountID ?? "*"):dbuser:\(resource.isEmpty ? "*" : resource)/\(account.user.isEmpty ? "*" : account.user)"
    }

    /// The IAM policy to copy.
    var policyJSON: String {
        """
        {
          "Version": "2012-10-17",
          "Statement": [{
            "Sid": "PuggleDBSignIn",
            "Effect": "Allow",
            "Action": "rds-db:connect",
            "Resource": "\(resourceARN)"
          }]
        }
        """
    }

    /// What the policy's resource leaves open, in a sentence; nil when it names everything exactly.
    var policyNote: String? {
        var open: [String] = []
        if accountID == nil { open.append("the AWS account (*)") }
        if cluster == nil && (connection.awsSettings?.clusterResourceID ?? "").isEmpty { open.append("the cluster’s resource ID (*)") }
        guard !open.isEmpty else { return nil }
        return "PuggleDB doesn’t know " + open.joined(separator: " or ") + ", so the policy allows any; replace * with the right value to narrow it."
    }

    /// Reads the cluster from Amazon RDS, for its resource ID and whether IAM sign-in is on; a MySQL connection has no
    /// AWS keys to read it with, and asks nothing.
    func readCluster() async {
        #if DEBUG
        if sampleServer != nil { return }
        #endif
        guard mySQLConnectionNote == nil else { return }
        isReadingCluster = true
        defer { isReadingCluster = false }
        do {
            let keys = try await connection.awsCredentials()
            let identifier = connection.awsSettings?.clusterIdentifier.flatMap { $0.isEmpty ? nil : $0 }
                ?? AuroraText.clusterIdentifier(inEndpoint: connection.mySQLProfile?.host.lowercased() ?? "")
            guard let identifier else {
                clusterProblem = "PuggleDB doesn’t know which cluster the connection is to. Choose it in the connection’s settings (Choose Cluster…)."
                return
            }
            cluster = try await AuroraClusterDirectory().cluster(identifier, region: keys.region, credentials: keys.credentials)
            clusterProblem = nil
        } catch is CancellationError {
            return
        } catch {
            clusterProblem = AuroraText.awsWords(error).text
        }
    }

    /// Creates the user and its grants on this connection, after asking again on a production connection, and stopping at
    /// the first refusal (with what was applied before it); then reads the user back from the server. The window's Users
    /// (the explorer's folder, and Accounts and Roles when it's open) are read again once it ran, all of it or part.
    func apply() async {
        guard let change, problems.isEmpty, !isApplying else { return }
        isApplying = true
        applyError = nil
        applied = nil
        defer { isApplying = false }
        // What's said after it is about this try, not one before (Cancel, when asked again, leaves it as it was).
        runner.problem = nil
        let ran = await runner.run(change, on: connection, area: .accounts, risk: .edit, title: "Create \(account)?", action: "Create User", window: nil)
        if ran || runner.problem != nil { accountsChanged() }
        guard ran else {
            applyError = runner.problem.map { Self.words($0) }
            return
        }
        guard let session = connection.mySQLSession else { return }
        do {
            let users = try await MySQLAccounts.users(session: session)
            let made = users.first { $0.name == account }
            let granted = (try? await MySQLAccounts.showGrants(for: account, session: session)) ?? []
            if let made {
                applied = "The server now has \(made.name) signing in with "
                    + (made.usesIAM ? "an IAM token (AWSAuthenticationPlugin)" : "a password")
                    + (made.tls == .none ? "" : ", over TLS only") + "."
                    + (granted.isEmpty ? "" : " Its grants: " + granted.joined(separator: "; ") + ".")
            } else {
                applied = "The statements ran, but the server doesn’t list \(account) yet."
            }
        } catch {
            connection.noteFailure(error)
            applied = "The statements ran, but PuggleDB couldn’t read \(account) back: " + OpenConnection.message(error)
        }
    }

    /// The window's Users are read again: the explorer's Users and Roles folders, and Accounts and Roles when it's open on
    /// the connection, with the new user selected.
    private func accountsChanged() {
        guard let controller = connection.workspace?.hostWindow?.windowController as? MySQLWindowController else { return }
        if let accounts = controller.mySQL.toolTab(.accounts, in: connection)?.model as? MySQLAccountsModel {
            accounts.changed(select: account, notice: nil)
        } else {
            controller.noteAccountsChanged(on: connection)
        }
    }

    /// A refusal, in a sentence that says what to do (Aurora's own when IAM sign-in is off on the cluster).
    static func words(_ error: any Error) -> String {
        words(OpenConnection.message(error))
    }

    /// A refusal's text, in a sentence that says what to do (Aurora's own when IAM sign-in is off on the cluster).
    static func words(_ text: String) -> String {
        if text.contains("AWSAuthenticationPlugin") && (text.contains("not loaded") || text.contains("1524")) {
            return "The server doesn’t have IAM sign-in turned on (“Plugin 'AWSAuthenticationPlugin' is not loaded”), so it can’t make a user for it. "
                + "Turn on IAM database authentication for the cluster in Amazon RDS (Modify, then apply it), then try again."
        }
        return text
    }
}

/// The Set Up IAM Sign-In… sheet.
struct AuroraIAMSetupSheet: View {
    @Bindable var model: AuroraIAMSetupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "person.badge.key").foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text("Set Up IAM Sign-In").font(.db(15, .bold))
            }
            Text("Someone signs in with IAM using their AWS keys, which make a token that lasts 15 minutes, rather than a password. It takes a "
                 + "database user made for IAM, and an IAM policy that lets their keys connect as that user.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            clusterLine
            Divider()
            Text("1. The database user").font(.db(13, .semibold))
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("User:").foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
                    TextField("jane", text: $model.userName).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                }
                GridRow {
                    Text("Database:").foregroundStyle(Theme.textSecondary)
                    Picker("Database", selection: $model.chosenDatabase) {
                        Text("Every database").tag(ScalarName(""))
                        ForEach(databaseChoices, id: \.scalarName) { Text($0).tag($0.scalarName) }
                    }
                    .labelsHidden().fixedSize()
                }
                GridRow {
                    Text("May:").foregroundStyle(Theme.textSecondary)
                    Picker("May", selection: $model.access) {
                        ForEach(AuroraIAMSetupModel.Access.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                GridRow {
                    Text("")
                    Toggle("Only over TLS (REQUIRE SSL)", isOn: $model.requiresTLS).toggleStyle(.checkbox)
                }
            }
            .font(.db(12))
            codeBox(model.sql.isEmpty ? "-- Type the user’s name." : model.sql, copyTitle: "Copy SQL", label: "the SQL", height: 76)
            ForEach(model.problems, id: \.self) { problem in
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            if let applied = model.applied {
                Label(applied, systemImage: "checkmark.circle.fill").font(.db(12)).foregroundStyle(Theme.success).fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.applyError {
                Label(error, systemImage: "xmark.octagon.fill").font(.db(12)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if !model.runner.applied.isEmpty { RelationalAppliedList(statements: model.runner.applied) }
            }
            Divider()
            Text("2. The IAM policy").font(.db(13, .semibold))
            Text("Add it in IAM to the user or role whose AWS keys will sign in.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            codeBox(model.policyJSON, copyTitle: "Copy Policy", label: "the IAM policy", height: 150)
            if let note = model.policyNote {
                Text(note).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(model.mySQLConnectionNote == nil ? "3. In PuggleDB, choose IAM in the connection’s Authentication tab, with that user and those AWS keys."
                 : "3. In PuggleDB, make the connection an Amazon Aurora MySQL one (above), then choose IAM in its Authentication tab, with that user and those AWS keys.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { model.close() }
                    .keyboardShortcut(.cancelAction)
                Button(model.isApplying ? "Applying…" : "Apply") { Task { await model.apply() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.problems.isEmpty || model.isApplying || model.connection.isReadOnly || model.applied != nil)
                    .help(model.connection.isReadOnly ? "The connection is read-only: copy the SQL and run it on another connection." : "Make the user on this connection")
            }
        }
        .padding(18)
        .frame(width: 600)
        .task { await model.readCluster() }
    }

    @ViewBuilder private var clusterLine: some View {
        if let note = model.mySQLConnectionNote {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(note, systemImage: "info.circle")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(AuroraConnectionSettings.makeAuroraTitle) { model.makeAurora() }
                    .controlSize(.small)
                    .help("Make “\(model.connection.name)” an Amazon Aurora MySQL connection, with AWS settings in its host’s region, and open its settings at the AWS keys")
            }
        } else if let cluster = model.cluster {
            Label(cluster.iamAuthenticationEnabled ? "IAM database authentication is on for “\(cluster.identifier)” (from Amazon RDS)."
                  : "IAM database authentication is off for “\(cluster.identifier)” (from Amazon RDS): turn it on in Amazon RDS (Modify the cluster) before anyone can sign in with IAM.",
                  systemImage: cluster.iamAuthenticationEnabled ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.db(12))
                .foregroundStyle(cluster.iamAuthenticationEnabled ? Theme.success : Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
        } else if model.isReadingCluster {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Asking Amazon RDS whether IAM sign-in is on for the cluster…").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
        } else if let problem = model.clusterProblem {
            Text("PuggleDB couldn’t ask Amazon RDS whether IAM sign-in is on: \(problem)")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The databases to choose from, with the one chosen even when the connection doesn't list it.
    private var databaseChoices: [String] {
        model.database.isEmpty || model.databases.containsByScalars(model.database) ? model.databases : [model.database] + model.databases
    }

    private func codeBox(_ text: String, copyTitle: String, label: String, height: CGFloat) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            ScrollView {
                Text(text)
                    .font(.code(11.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
            Button(copyTitle) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            .controlSize(.small)
            .accessibilityLabel("Copy \(label)")
        }
    }
}
