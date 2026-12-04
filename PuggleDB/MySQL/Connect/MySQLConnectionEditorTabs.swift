import AppKit
import PuggleDBKit
import SwiftUI

// The MySQL and Amazon Aurora MySQL connection editor's own tabs: Server (MySQL's) or Cluster (Aurora's),
// Authentication, TLS and Advanced, each in its kind's words. SSH and Proxy are the shared forms
// (ConnectionEditorParts.swift).

// MARK: - Server

/// What a MySQL connection is to: the server's host and port, the database it opens, what the explorer shows, and the
/// connection string.
struct MySQLServerTab: View {
    @Bindable var editor: MySQLConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MySQLStringReviewPanel(editor: editor)
            FormRow(label: "Host:") {
                TextField("localhost", text: editor.host)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                    .onSubmit { editor.draft.tidyHost() }
                    .accessibilityLabel("Host")
                Text("Port:").font(.db(12.5)).fixedSize()
                TextField(String(MySQLProfile.defaultPort), text: Binding(get: { editor.draft.port }, set: { editor.draft.port = $0.filter(\.isNumber) }))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 56)
                    .accessibilityLabel("Port")
            }
            Note(text: "The \(editor.draft.isMariaDB ? "MariaDB" : "MySQL") server’s host name or IP address, or a connection string pasted there. Leave the port empty for 3306.")
            MySQLDatabaseRows(editor: editor)
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("Paste or Copy…") { editor.showsConnectionString = true }
                    .help("Fill in the settings from a connection string, or copy the one they make")
            }
        }
        .padding(.top, 4)
    }
}

/// The database a connection opens, and what the explorer lists: the Server and Cluster tabs' rows.
private struct MySQLDatabaseRows: View {
    @Bindable var editor: MySQLConnectionEditorState

    var body: some View {
        FormRow(label: "Database:") {
            TextField("None", text: $editor.draft.profile.database)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 270)
                .accessibilityLabel("Database")
        }
        Note(text: "The database PuggleDB opens first (USE). Leave it empty to open none.")
        FormRow(label: "") {
            Toggle("Show all databases", isOn: $editor.draft.profile.showsAllDatabases)
                .toggleStyle(.checkbox)
        }
        Note(text: "The explorer lists every database the account can see, not just this one.")
        FormRow(label: "") {
            Toggle("Hide system databases", isOn: Binding(get: { !editor.draft.profile.showsSystemDatabases }, set: { editor.draft.profile.showsSystemDatabases = !$0 }))
                .toggleStyle(.checkbox)
        }
        Note(text: "mysql, sys, performance_schema and information_schema stay out of the explorer. SQL still reaches them.")
    }
}

// MARK: - Cluster

/// What the connection is to: the endpoint's host and port (typed, or filled in by Choose Cluster…), the cluster and
/// endpoint it came from, the database it opens, what the explorer shows; then AWS's region and keys, which Choose
/// Cluster…, IAM and Secrets Manager sign-ins and the cluster's own actions use. A host typed in needs no keys.
struct MySQLClusterTab: View {
    @Bindable var editor: MySQLConnectionEditorState

    private var aws: MySQLAWSSettings? { editor.draft.profile.aws }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MySQLStringReviewPanel(editor: editor)
            FormRow(label: "Host:") {
                TextField("shop.cluster-abc.us-east-1.rds.amazonaws.com", text: editor.host)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                    .onSubmit { editor.draft.tidyHost() }
                    .accessibilityLabel("Host")
                Text("Port:").font(.db(12.5)).fixedSize()
                TextField(String(MySQLProfile.defaultPort), text: Binding(get: { editor.draft.port }, set: { editor.draft.port = $0.filter(\.isNumber) }))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 56)
                    .accessibilityLabel("Port")
            }
            Note(text: "The endpoint’s host name, as the cluster’s page in AWS shows it: its writer (cluster) endpoint, its reader endpoint, a custom endpoint or an instance’s own. Leave the port empty for 3306.")
            FormRow(label: "Cluster:") {
                Text(clusterSummary)
                    .font(.db(12.5))
                    .foregroundStyle(aws?.clusterIdentifier == nil ? Theme.textSecondary : Theme.textPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: 330, alignment: .leading)
                Button("Choose Cluster…") { editor.chooseCluster() }
                    .help("List the region’s Aurora MySQL clusters with the AWS keys below, and fill in the host from one of its endpoints")
            }
            if let cluster = editor.draft.currentCluster, endpointChoices(cluster).count > 1 {
                FormRow(label: "Endpoint:") {
                    Picker("Endpoint", selection: endpoint(of: cluster)) {
                        ForEach(endpointChoices(cluster)) { row in Text(row.title).tag(row.choice) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            MySQLDatabaseRows(editor: editor)
            Divider().padding(.vertical, 4)
            MySQLAWSKeyRows(editor: editor, note: MySQLAWSKeyRows.auroraNote)
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("Paste or Copy…") { editor.showsConnectionString = true }
                    .help("Fill in the settings from a connection string, or copy the one they make")
            }
        }
        .padding(.top, 4)
    }

    /// The cluster the settings were made from, and which of its endpoints the host is.
    private var clusterSummary: String {
        guard let aws, let cluster = aws.clusterIdentifier, !cluster.isEmpty else { return "None: the host as typed" }
        return cluster + " — " + aws.endpoint.displayName
    }

    private func endpointChoices(_ cluster: AuroraCluster) -> [AuroraClusterChooserModel.EndpointRow] {
        AuroraClusterChooserModel.endpoints(of: cluster)
    }

    /// The chosen cluster's endpoint: another fills in its host.
    private func endpoint(of cluster: AuroraCluster) -> Binding<AuroraEndpointChoice> {
        Binding(get: { editor.draft.profile.aws?.endpoint ?? .manual }, set: { editor.draft.adopt(cluster: cluster, endpoint: $0) })
    }
}

// MARK: - AWS keys

/// AWS's region and keys: on Aurora's Cluster tab, for Choose Cluster…, IAM and Secrets Manager sign-ins and the
/// cluster's own actions; on a MariaDB connection's Authentication tab, for an Amazon RDS for MariaDB instance's IAM
/// sign-in. `note` says what they're for.
struct MySQLAWSKeyRows: View {
    @Bindable var editor: MySQLConnectionEditorState
    let note: String
    @State private var showsSecret = false

    /// What the keys are for on Aurora's Cluster tab.
    static let auroraNote = "Only for choosing the cluster, signing in with IAM or AWS Secrets Manager, and the cluster’s own actions such as a failover: a host typed in with a password needs no keys. The secret access key and session token are kept in your keychain, and PuggleDB talks to AWS only when you start one of these."

    private var aws: MySQLAWSSettings? { editor.draft.profile.aws }

    var body: some View {
        FormRow(label: "AWS region:") {
            Picker("AWS region", selection: editor.region) {
                ForEach(regionChoices) { region in Text(region.title).tag(region.code) }
            }
            .labelsHidden()
            .fixedSize()
        }
        if editor.offersEnvironmentKeys {
            FormRow(label: "AWS keys:") {
                Picker("AWS keys", selection: $editor.draft.usesEnvironmentKeys) {
                    Text("An access key").tag(false)
                    Text("The AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY variables").tag(true)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            if editor.draft.usesEnvironmentKeys {
                Note(text: editor.environmentHasKeys
                     ? "PuggleDB reads the keys from its environment each time it needs them. They’re there only while PuggleDB is opened from Terminal with them set."
                     : "PuggleDB wasn’t opened with AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set, so it has no keys from its environment now.",
                     color: editor.environmentHasKeys ? Theme.textSecondary : Theme.warning)
            }
        }
        if let problem = editor.awsKeyProblem {
            Note(text: problem, color: Theme.warning)
        }
        if !editor.draft.usesEnvironmentKeys {
            FormRow(label: "Access key ID:") {
                TextField("AKIA…", text: $editor.draft.accessKeyID)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                    .accessibilityLabel("Access key ID")
            }
            FormRow(label: "Secret access key:") {
                Group {
                    if showsSecret {
                        TextField("", text: $editor.draft.awsSecretAccessKey)
                    } else {
                        SecureField("", text: $editor.draft.awsSecretAccessKey)
                    }
                }
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 300)
                .accessibilityLabel("Secret access key")
                Button {
                    showsSecret.toggle()
                } label: {
                    Image(systemName: showsSecret ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .help(showsSecret ? "Hide the secret access key" : "Show the secret access key")
                .accessibilityLabel(showsSecret ? "Hide the secret access key" : "Show the secret access key")
            }
            FormRow(label: "Session token:") {
                SecureField("Only for temporary keys", text: $editor.draft.awsSessionToken)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 300)
                    .accessibilityLabel("Session token")
            }
        }
        Note(text: note)
    }

    /// The commercial regions, with the settings' own first when it isn't one of them.
    private var regionChoices: [AWSRegion] {
        let current = AWSRegion.named(aws?.region ?? MySQLAWSSettings.defaultRegion)
        return AWSRegion.commercial.contains(current) ? AWSRegion.commercial : [current] + AWSRegion.commercial
    }
}

// MARK: - Authentication

/// How the connection signs in: a MySQL account's password; for Aurora also an IAM token made from the AWS keys, or the
/// user name and password in an AWS Secrets Manager secret (the cluster's managed secret, offered when it has one); for
/// MariaDB a MariaDB account's password, or an IAM token for an Amazon RDS for MariaDB instance, with its AWS keys here.
struct MySQLAuthenticationTab: View {
    @Bindable var editor: MySQLConnectionEditorState
    @State private var showsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if editor.draft.isAurora || editor.draft.isMariaDB {
                FormRow(label: "Sign in with:") {
                    Picker("Sign in with", selection: Binding(get: { editor.draft.signIn }, set: { editor.draft.chooseSignIn($0) })) {
                        ForEach(MySQLSignInMethod.choices(for: editor.draft.profile.kind)) { method in Text(method.title).tag(method) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                switch editor.draft.signIn {
                case .password: password
                case .awsIAM: iam
                case .secretsManager: secretsManager
                }
            } else {
                password
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder private var password: some View {
        FormRow(label: "User:") {
            TextField(editor.draft.isAurora ? "admin" : "root", text: $editor.draft.user).textFieldStyle(.roundedBorder).frame(width: 260)
                .accessibilityLabel("User")
        }
        FormRow(label: "Password:") {
            Group {
                if showsPassword {
                    TextField("", text: $editor.draft.password)
                } else {
                    SecureField("", text: $editor.draft.password)
                }
            }
            .textFieldStyle(.roundedBorder).frame(width: 260)
            .accessibilityLabel("Password")
            Button {
                showsPassword.toggle()
            } label: {
                Image(systemName: showsPassword ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(showsPassword ? "Hide the password" : "Show the password")
            .accessibilityLabel(showsPassword ? "Hide the password" : "Show the password")
        }
        if editor.draft.isAurora {
            Note(text: "A MySQL account and its password, such as the cluster’s master user. The password is kept in your keychain, never in PuggleDB’s files.")
            if editor.draft.managedSecretARN != nil {
                useClusterSecret
            }
        } else if editor.draft.isMariaDB {
            Note(text: "A MariaDB account and its password. The password is kept in your keychain, never in PuggleDB’s files.")
            Note(text: Self.mariaDBPasswordNote)
        } else {
            Note(text: "A MySQL account and its password. The password is kept in your keychain, never in PuggleDB’s files.")
            Note(text: "PuggleDB signs in with whichever plug-in the account uses: caching_sha2_password (MySQL’s default), sha256_password or mysql_native_password.")
        }
    }

    @ViewBuilder private var iam: some View {
        FormRow(label: "Database user:") {
            TextField("jane_iam", text: $editor.draft.iamUser).textFieldStyle(.roundedBorder).frame(width: 260)
                .accessibilityLabel("Database user")
        }
        if editor.draft.isMariaDB {
            Note(text: Self.mariaDBIAMNote)
            Divider().padding(.vertical, 4)
            MySQLAWSKeyRows(editor: editor, note: Self.mariaDBKeysNote)
        } else {
            Note(text: "PuggleDB makes a sign-in token from the AWS keys on the Cluster tab for each connection (a token lasts 15 minutes), and sends it only over TLS. The user must be made IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS', and the keys need rds-db:connect for it.")
            if editor.draft.currentCluster?.iamAuthenticationEnabled == false {
                Note(text: "The chosen cluster doesn’t take IAM sign-ins. Turn IAM database authentication on for the cluster, or sign in another way.",
                     color: Theme.warning)
            }
        }
    }

    /// How PuggleDB signs in to a MariaDB account with its password.
    static let mariaDBPasswordNote = "PuggleDB signs in the way the account does: with mysql_native_password (MariaDB’s default), ed25519 or parsec, or for an account that signs in through PAM with the password itself, sent only over TLS (the server’s pam_use_cleartext_plugin must be on). Accounts that sign in with GSSAPI can’t sign in from PuggleDB."

    /// What a MariaDB connection's IAM sign-in needs.
    static let mariaDBIAMNote = "For an Amazon RDS for MariaDB instance with IAM database authentication on. PuggleDB makes a sign-in token from the AWS keys below for each connection (a token lasts 15 minutes), and sends it only over TLS. The user must be made IDENTIFIED VIA AWSAuthenticationPlugin AS 'RDS', and the keys need rds-db:connect for it."

    /// What a MariaDB connection's AWS keys are for.
    static let mariaDBKeysNote = "Only for making the IAM sign-in tokens, which PuggleDB signs on this Mac. The secret access key and session token are kept in your keychain."

    @ViewBuilder private var secretsManager: some View {
        FormRow(label: "Secret:") {
            TextField("Its name or ARN", text: $editor.draft.secretID).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 380)
                .accessibilityLabel("Secret")
        }
        if editor.draft.managedSecretARN != nil, editor.draft.secretID != editor.draft.managedSecretARN {
            useClusterSecret
        }
        Note(text: "PuggleDB reads the user name and password from the secret each time it connects, with the AWS keys on the Cluster tab. The keys need secretsmanager:GetSecretValue for the secret, and kms:Decrypt for the key that encrypts it. Nothing read from the secret is kept.")
    }

    private var useClusterSecret: some View {
        FormRow(label: "") {
            Button("Use the Cluster’s Secret") { editor.useManagedSecret() }
                .help("Sign in with the user name and password in the secret AWS keeps for the cluster’s master user")
        }
    }
}

// MARK: - TLS

/// TLS: the mode (for Aurora Verify Identity, for MySQL Preferred, unless chosen otherwise), which certificate
/// authorities the server's certificate is checked against (the Mac's or a file; for Aurora also Amazon RDS's, built
/// in), and a client certificate. A MariaDB connection's also says how a certificate MariaDB made for itself is checked,
/// offers Amazon RDS's authorities for an Amazon RDS for MariaDB instance, and has no public key to fetch without TLS.
struct MySQLTLSTab: View {
    @Bindable var editor: MySQLConnectionEditorState

    private var isAurora: Bool { editor.draft.isAurora }
    private var isMariaDB: Bool { editor.draft.isMariaDB }
    /// A MariaDB connection signing in with IAM, or to an Amazon RDS host: Amazon RDS's authorities are offered.
    private var isRDSForMariaDB: Bool {
        isMariaDB && (editor.draft.signIn == .awsIAM || MySQLConnectionDraft.isRDSHost(editor.draft.serverParts().host))
    }

    private enum Authorities: Hashable {
        case amazonRDS, system, custom
    }

    private var authorities: Binding<Authorities> {
        Binding(get: {
            switch editor.draft.profile.certificateAuthorities {
            case .amazonRDS: .amazonRDS
            case .system: .system
            case .custom: .custom
            }
        }, set: { choice in
            switch choice {
            case .amazonRDS: editor.draft.profile.certificateAuthorities = .amazonRDS
            case .system: editor.draft.profile.certificateAuthorities = .system
            case .custom: chooseCA()
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "TLS:") {
                Picker("TLS", selection: $editor.draft.profile.tlsMode) {
                    ForEach(MySQLTLSMode.allCases, id: \.self) { mode in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(mode.displayName).frame(width: 100, alignment: .leading)
                            Text(Self.explanation(mode)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            Note(text: "Only Verify CA and Verify Identity make sure it’s the real server: with the others, someone between you and the server could pose as it."
                 + (isAurora || (isMariaDB && editor.draft.signIn == .awsIAM) ? " An IAM sign-in needs TLS." : ""))
            if isAurora || isMariaDB, editor.draft.signIn == .awsIAM, !editor.draft.profile.tlsMode.requiresTLS {
                Note(text: "An IAM sign-in token is sent only over TLS: choose Required, Verify CA or Verify Identity.", color: Theme.danger)
            }
            // MariaDB's sign-ins never fetch the server's public key.
            if !editor.draft.profile.tlsMode.requiresTLS, !isMariaDB {
                FormRow(label: "Without TLS:") {
                    Picker("The server’s public key", selection: Binding(
                        get: { MySQLPublicKeyChoice(editor.draft.profile.allowsPublicKeyRetrieval) },
                        set: { editor.draft.profile.allowsPublicKeyRetrieval = $0.allows }
                    )) {
                        ForEach(MySQLPublicKeyChoice.allCases) { choice in Text(choice.title).tag(choice) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Note(text: "Without TLS, an account on caching_sha2_password or sha256_password may need its password encrypted with a public key the server sends. Someone able to change the traffic could send a key of their own and read the password, so unless you choose otherwise PuggleDB asks for it only when the server is on this Mac (or is the SSH server itself).")
            }
            if editor.draft.profile.tlsMode.verifiesCertificate {
                FormRow(label: "Trust certificates from:") {
                    Picker("Trust certificates from", selection: authorities) {
                        // A MySQL connection is offered Amazon RDS's only while it has them.
                        if isAurora || isRDSForMariaDB || editor.draft.profile.certificateAuthorities == .amazonRDS {
                            Text("Amazon RDS (built in)").tag(Authorities.amazonRDS)
                        }
                        Text("The authorities this Mac trusts").tag(Authorities.system)
                        Text(customTitle).tag(Authorities.custom)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
                if case .custom = editor.draft.profile.certificateAuthorities {
                    FormRow(label: "") {
                        Button("Choose Another…", action: chooseCA)
                            .accessibilityLabel("Choose another certificate authority’s certificate")
                    }
                }
                if isMariaDB {
                    Note(text: isRDSForMariaDB
                         ? "An Amazon RDS for MariaDB instance’s certificate comes from Amazon RDS’s certificate authorities, which PuggleDB has built in. Choose a file for a private authority, such as the one that signed the server’s certificate (its ssl_ca)."
                         : "Choose a file for a private certificate authority, such as the one that signed the server’s certificate (its ssl_ca).")
                    Note(text: Self.mariaDBOwnCertificateNote)
                } else {
                    Note(text: isAurora
                         ? "Aurora’s certificates come from Amazon RDS’s certificate authorities, which PuggleDB has built in. Choose a file for a private authority, or for one region’s Amazon RDS bundle."
                         : "Choose a file for a private certificate authority, such as the ca.pem a new MySQL server makes in its data directory. The server certificate made with it names no host, so check it with Verify CA.")
                }
            }
            Divider().padding(.vertical, 4)
            FormRow(label: "Client certificate:") {
                if let name = editor.draft.clientCertificateName ?? (editor.draft.clientCertificate != nil ? "Saved certificate" : nil) {
                    Text(name).font(.code(12))
                    Button("Remove") {
                        editor.draft.clientCertificate = nil
                        editor.draft.clientCertificateName = nil
                        editor.draft.clientCertificatePassword = ""
                    }
                    .accessibilityLabel("Remove the client certificate")
                }
                Button("Choose…", action: chooseClientCertificate)
                    .accessibilityLabel("Choose your client certificate")
            }
            if editor.draft.clientCertificate != nil {
                FormRow(label: "Certificate password:") {
                    SecureField("If it has one", text: $editor.draft.clientCertificatePassword)
                        .textFieldStyle(.roundedBorder).frame(width: 240)
                        .accessibilityLabel("Certificate password")
                }
            }
            Note(text: isAurora
                 ? "A .p12 file holding your certificate and its private key, for a server that asks for one (REQUIRE X509). Aurora doesn’t. PuggleDB keeps it in your keychain."
                 : "A .p12 file holding your certificate and its private key, for an account that must show one (REQUIRE X509). PuggleDB keeps it in your keychain.")
        }
        .padding(.top, 4)
    }

    private var customTitle: String {
        if case .custom(let certificate) = editor.draft.profile.certificateAuthorities { return "A file: " + certificate.fileName }
        return "A file…"
    }

    private func chooseCA() {
        guard let ca = CertificateChooser.certificateAuthority(refuse: { editor.problem = $0 }) else { return }
        editor.draft.profile.certificateAuthorities = .custom(ca)
        editor.problem = nil
    }

    private func chooseClientCertificate() {
        guard let certificate = CertificateChooser.clientCertificate() else { return }
        editor.draft.clientCertificate = certificate.data
        editor.draft.clientCertificateName = certificate.fileName
    }

    /// How a MariaDB connection checks a certificate MariaDB 11.4 and later make for themselves when none is set up.
    static let mariaDBOwnCertificateNote = "MariaDB 11.4 and later make a certificate of their own when none is set up. With the authorities this Mac trusts, PuggleDB checks that one with the password instead: the server must prove it knows the account’s password before anything else is sent. That works for mysql_native_password, ed25519 and parsec accounts, not for PAM or IAM sign-ins."

    /// What a mode does, in a line.
    static func explanation(_ mode: MySQLTLSMode) -> String {
        switch mode {
        case .disabled: "Never uses TLS."
        case .preferred: "Uses TLS when the server offers it, else connects without."
        case .required: "Always uses TLS, without checking the server’s certificate."
        case .verifyCA: "Always uses TLS, with a certificate from an authority you trust."
        case .verifyIdentity: "Always uses TLS, with a trusted certificate for this host name."
        }
    }
}

// MARK: - Advanced

/// Timeouts (for Aurora with a paused serverless instance's wake-up in mind), the session's time zone and `sql_mode`,
/// statements run on every new connection, local files for PuggleDB's imports, how the server names the connection, how
/// carefully PuggleDB treats it (environment, color, read-only), and the connection string's other settings.
struct MySQLAdvancedTab: View {
    @Bindable var editor: MySQLConnectionEditorState

    private var applicationName: Binding<String> {
        Binding(get: { editor.draft.profile.applicationName == "PuggleDB" ? "" : editor.draft.profile.applicationName },
                set: { editor.draft.profile.applicationName = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Connect timeout (s):") {
                number(\.connectTimeoutSeconds, placeholder: String(MySQLProfile.defaultConnectTimeoutSeconds)).accessibilityLabel("Connect timeout in seconds")
            }
            FormRow(label: "Command timeout (s):") {
                number(\.commandTimeoutSeconds, placeholder: "No limit").accessibilityLabel("Command timeout in seconds")
            }
            Note(text: editor.draft.isAurora
                 ? "Leave a field empty for the default shown in gray. A paused serverless Aurora instance takes 15 to 45 seconds to wake up, longer after a day asleep: PuggleDB waits for it and says so, for up to 90 seconds, or the connect timeout when that’s longer. A statement still running when the command timeout is up is stopped."
                 : "Leave a field empty for the default shown in gray. A statement still running when the command timeout is up is stopped.")
            FormRow(label: "Time zone:") {
                TextField("The server’s", text: editor.text(\.sessionTimeZone))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                    .accessibilityLabel("Time zone")
            }
            FormRow(label: "SQL mode:") {
                TextField("The server’s", text: editor.text(\.sqlMode))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 380)
                    .accessibilityLabel("SQL mode")
            }
            Note(text: "The session’s time_zone (such as +00:00 or UTC) and sql_mode, set on every connection PuggleDB opens.")
            FormRow(label: "Run on connecting:") {
                TextEditor(text: $editor.draft.profile.initStatements)
                    .font(.code(12))
                    .frame(width: 380, height: 54)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
                    .accessibilityLabel("Statements to run on connecting")
            }
            Note(text: "SQL run on every new connection, after the session’s settings: SET statements, say.")
            FormRow(label: "") {
                Toggle("Let PuggleDB’s imports send local files", isOn: $editor.draft.profile.allowsLocalFiles).toggleStyle(.checkbox)
            }
            Note(text: "Imports load rows fastest with LOAD DATA LOCAL INFILE. PuggleDB sends only the file it chose for its own statement, and refuses any other file the server asks for. "
                 + (editor.draft.isAurora ? "The server must allow it too (local_infile)."
                    : editor.draft.isMariaDB ? "The server must allow it too: its local_infile setting is on unless an administrator turns it off."
                    : "The server must allow it too: its local_infile setting is off unless an administrator turns it on."))
            FormRow(label: "Application name:") {
                TextField("PuggleDB", text: applicationName)
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                    .accessibilityLabel("Application name")
            }
            Note(text: "How the server names this connection, in performance_schema’s connection attributes (program_name).")
            Divider().padding(.vertical, 4)
            FormRow(label: "Environment:") {
                Picker("Environment", selection: $editor.draft.profile.environment) {
                    ForEach(MySQLEnvironment.allCases, id: \.self) { environment in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(environment.displayName).frame(width: 82, alignment: .leading)
                            Text(Self.explanation(environment)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(environment)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            FormRow(label: "Color:") {
                ColorSwatches(color: $editor.draft.profile.color)
            }
            Note(text: "Shown beside the connection in the explorer and on its tabs: red for production, say.")
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly).toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: statements that write are refused before they’re sent, and editing is off. The server’s own privileges aren’t changed.")
            Divider().padding(.vertical, 4)
            parameters
        }
        .padding(.top, 4)
    }

    private func number(_ keyPath: WritableKeyPath<MySQLProfile, Int?>, placeholder: String) -> some View {
        TextField(placeholder, text: editor.number(keyPath))
            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 90)
    }

    @ViewBuilder private var parameters: some View {
        FormRow(label: "Other settings:") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(editor.draft.parameters.enumerated()), id: \.element.id) { index, _ in
                    HStack(spacing: 6) {
                        TextField("setting", text: keyBinding(index))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 170)
                            .accessibilityLabel("Other setting \(index + 1), its name")
                        Text("=").foregroundStyle(Theme.textSecondary)
                        TextField("value", text: valueBinding(index))
                            .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 210)
                            .accessibilityLabel("Other setting \(index + 1), its value")
                        Button {
                            editor.draft.parameters.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove this setting")
                        .accessibilityLabel("Remove other setting \(index + 1)")
                    }
                }
                Button {
                    editor.draft.parameters.append(ParameterRow(key: "", value: ""))
                } label: {
                    Label("Add Setting", systemImage: "plus.circle")
                }
                .buttonStyle(.borderless)
            }
        }
        Note(text: "Connection string settings PuggleDB has no field for, kept as written and copied into the connection string.")
    }

    private func keyBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.parameters.indices.contains(index) ? editor.draft.parameters[index].key : "" },
                set: { if editor.draft.parameters.indices.contains(index) { editor.draft.parameters[index].key = $0 } })
    }

    private func valueBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.parameters.indices.contains(index) ? editor.draft.parameters[index].value : "" },
                set: { if editor.draft.parameters.indices.contains(index) { editor.draft.parameters[index].value = $0 } })
    }

    /// What each environment means, in a line.
    static func explanation(_ environment: MySQLEnvironment) -> String {
        switch environment {
        case .unspecified: "Asks as Settings says before deleting."
        case .development: "Asks only before bulk changes."
        case .production: "Asks before every change, and bulk changes are typed to confirm."
        }
    }
}

/// Whether a sign-in without TLS may fetch the server's public key, as the TLS tab offers it
/// (`MySQLProfile.allowsPublicKeyRetrieval`).
nonisolated enum MySQLPublicKeyChoice: CaseIterable, Identifiable {
    /// Only where nobody in between can change it: the server on this Mac, or the SSH server itself.
    case whenLocal
    case allowed
    case never

    init(_ allows: Bool?) {
        self = switch allows {
        case true?: .allowed
        case false?: .never
        case nil: .whenLocal
        }
    }

    var id: Self { self }

    /// The profile's setting.
    var allows: Bool? {
        switch self {
        case .whenLocal: nil
        case .allowed: true
        case .never: false
        }
    }

    var title: String {
        switch self {
        case .whenLocal: "Fetch the server’s public key only from this Mac"
        case .allowed: "Allow fetching the server’s public key"
        case .never: "Never fetch the server’s public key"
        }
    }
}
