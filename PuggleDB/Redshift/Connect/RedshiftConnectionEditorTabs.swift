import AppKit
import PuggleDBKit
import SwiftUI

// The Amazon Redshift connection editor's own tabs: Connection, Authentication, AWS, TLS and Advanced. SSH and Proxy are
// the shared forms (ConnectionEditorParts.swift).

// MARK: - Connection

struct RedshiftConnectionTab: View {
    @Bindable var editor: RedshiftConnectionEditorState

    private var profile: RedshiftProfile { editor.draft.profile }
    private var isServerless: Bool { profile.deployment == .serverless }
    /// What the host says, when it's one of Amazon Redshift's endpoints.
    private var endpoint: RedshiftEndpoint? { RedshiftEndpoint(host: RedshiftConnectionDraft.trimmed(profile.host)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Deployment:") {
                Picker("Deployment", selection: $editor.draft.profile.deployment) {
                    ForEach(RedshiftDeployment.allCases, id: \.self) { deployment in Text(deployment.displayName).tag(deployment) }
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
            }
            FormRow(label: "Host:") {
                TextField(isServerless ? "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com"
                                       : "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com", text: editor.host)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                    .accessibilityLabel("Host")
                Text("Port:").font(.db(12.5)).fixedSize()
                TextField(String(RedshiftProfile.defaultPort), text: editor.digits(\.port))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 56)
                    .accessibilityLabel("Port")
            }
            Note(text: isServerless
                 ? "The workgroup’s endpoint, from its page in the Amazon Redshift console. Paste it with its port and database (…amazonaws.com:5439/dev) to fill in those too, or paste a connection string."
                 : "The cluster’s endpoint, from its page in the Amazon Redshift console. Paste it with its port and database (…amazonaws.com:5439/dev) to fill in those too, or paste a connection string.")
            FormRow(label: "") {
                Button("Choose Cluster…") { editor.chooseCluster() }
                    .help("List the clusters and workgroups the AWS keys may see in the AWS Region, and fill in the endpoint from one")
            }
            FormRow(label: "Database:") {
                TextField(RedshiftProfile.defaultDatabase, text: $editor.draft.profile.database)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("Database")
            }
            if isServerless {
                FormRow(label: "Workgroup:") {
                    TextField(endpoint?.workgroupName.map { $0 + ", from the host" } ?? "Read from the host", text: $editor.draft.profile.workgroupName)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                        .accessibilityLabel("Workgroup")
                }
            } else {
                FormRow(label: "Cluster identifier:") {
                    TextField(endpoint?.clusterIdentifier.map { $0 + ", from the host" } ?? "Read from the host", text: $editor.draft.profile.clusterIdentifier)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                        .accessibilityLabel("Cluster identifier")
                }
            }
            FormRow(label: "AWS Region:") {
                Picker("AWS Region", selection: $editor.draft.profile.region) {
                    Text(endpoint.map { "From the host: " + $0.region } ?? (editor.draft.regionMayComeFromAWSProfile ? "From the AWS profile" : "None")).tag("")
                    ForEach(regionChoices) { region in Text(region.title).tag(region.code) }
                }
                .labelsHidden()
                .fixedSize()
            }
            FormRow(label: "Account ID:") {
                TextField(endpoint?.accountID.map { $0 + ", from the host" } ?? "Optional", text: editor.digits(\.profile.accountID))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("AWS account ID")
            }
            Note(text: "Leave these empty when the host is the \(isServerless ? "workgroup" : "cluster")’s endpoint, which names them. IAM credentials, AWS Secrets "
                 + "Manager and the \(isServerless ? "workgroup" : "cluster")’s tools find it in AWS by them: type them for a custom domain name or an IP address. "
                 + "With them, a connection that signs in through AWS can leave the host empty.")
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("Paste or Copy…") { editor.showsConnectionString = true }
                    .help("Fill in the settings from a connection string, or copy the one they make")
            }
        }
        .padding(.top, 4)
    }

    /// The commercial Regions, with the settings' own first when it isn't one of them.
    private var regionChoices: [AWSRegion] {
        let current = profile.region
        guard !current.isEmpty, !AWSRegion.commercial.contains(where: { $0.code == current }) else { return AWSRegion.commercial }
        return [AWSRegion.named(current)] + AWSRegion.commercial
    }
}

// MARK: - Authentication

/// How the connection signs in: a database user's password, the user name and password in an AWS Secrets Manager secret,
/// a temporary password from IAM, a single sign-on in the browser, or an identity provider's token.
struct RedshiftAuthenticationTab: View {
    @Bindable var editor: RedshiftConnectionEditorState
    @State private var showsPassword = false

    private var what: String { editor.draft.profile.deployment == .serverless ? "workgroup" : "cluster" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Sign in with:") {
                Picker("Sign in with", selection: editor.signIn) {
                    ForEach(RedshiftConnectionSignIn.allCases) { method in Text(method.title).tag(method) }
                }
                .labelsHidden()
                .fixedSize()
            }
            switch editor.draft.signIn {
            case .password:
                FormRow(label: "User:") {
                    TextField("awsuser", text: $editor.draft.profile.user).textFieldStyle(.roundedBorder).frame(width: 260)
                        .accessibilityLabel("User")
                }
                passwordRow
                Note(text: "The database user’s name and password. The password is kept in your keychain.")
            case .secretsManager:
                FormRow(label: "Secret:") {
                    TextField("Its name or ARN", text: $editor.draft.secretsManager.secretID)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                        .accessibilityLabel("Secret name or ARN")
                }
                Note(text: "The AWS Secrets Manager secret that holds the user name and password, such as the one Amazon Redshift manages for the admin user. "
                     + "PuggleDB reads it each time it connects, in the \(what)’s Region, with the AWS keys on the AWS tab.")
            case .iam:
                RedshiftIAMRows(editor: editor)
            case .browserSSO:
                RedshiftSSORows(editor: editor)
            case .identityProviderToken:
                RedshiftTokenRows(editor: editor)
            }
        }
        .padding(.top, 4)
    }

    private var passwordRow: some View {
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
    }
}

/// IAM credentials: as a database user (GetClusterCredentials), or as the IAM identity itself, and how long the temporary
/// password lasts.
private struct RedshiftIAMRows: View {
    @Bindable var editor: RedshiftConnectionEditorState

    var body: some View {
        FormRow(label: "Sign in as:") {
            Picker("Sign in as", selection: editor.iam(\.usesIAMIdentity)) {
                Text("A database user").tag(false)
                Text("The IAM identity itself").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
        if !editor.draft.iam.usesIAMIdentity {
            FormRow(label: "Database user:") {
                TextField("awsuser", text: $editor.draft.profile.user).textFieldStyle(.roundedBorder).frame(width: 260)
                    .accessibilityLabel("Database user")
            }
            FormRow(label: "") {
                Toggle("Create the user when it doesn’t exist", isOn: editor.iam(\.autoCreate)).toggleStyle(.checkbox)
            }
            FormRow(label: "Database groups:") {
                TextField("None", text: $editor.draft.databaseGroups).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                    .accessibilityLabel("Database groups")
            }
        }
        FormRow(label: "Lasts (s):") {
            TextField(String(RedshiftSSOSettings.defaultDurationSeconds), text: editor.digits(\.duration))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                .accessibilityLabel("Temporary password lasts, in seconds")
        }
        Note(text: editor.draft.iam.usesIAMIdentity
             ? "Amazon Redshift signs you in as the database user your IAM identity maps to (GetClusterCredentialsWithIAM, or a Serverless workgroup’s "
                + "GetCredentials). PuggleDB asks for a temporary password each time it connects, with the AWS keys on the AWS tab."
             : "PuggleDB asks IAM for the user’s temporary password each time it connects (GetClusterCredentials), with the AWS keys on the AWS tab, "
                + "whose policy must allow it. The groups, separated by commas, are the ones the user joins for the session.")
    }
}

/// Single sign-on in the browser: SAML or OpenID Connect through IAM, with the database user they ask for, or IAM
/// Identity Center; and the browser's port and wait.
private struct RedshiftSSORows: View {
    @Bindable var editor: RedshiftConnectionEditorState

    private var kind: RedshiftSSOSettings.Kind { editor.draft.sso.kind }
    private var what: String { editor.draft.profile.deployment == .serverless ? "workgroup" : "cluster" }

    var body: some View {
        FormRow(label: "Single sign-on:") {
            Picker("Single sign-on", selection: editor.sso(\.kind)) {
                ForEach(RedshiftSSOSettings.Kind.allCases, id: \.self) { kind in Text(kind.displayName).tag(kind) }
            }
            .labelsHidden()
            .fixedSize()
        }
        switch kind {
        case .saml:
            field("Sign-in URL:", \.loginURL, "https://idp.example.com/app/amazon_aws/sso/saml", name: "Sign-in URL")
            field("IAM role:", \.preferredRole, "Asked when there are several", name: "IAM role")
            Note(text: "Your identity provider’s app for AWS. PuggleDB opens its sign-in URL in your browser, and AWS STS turns the SAML response that comes "
                 + "back into the IAM role’s temporary credentials. Type the role’s ARN to skip choosing one when the identity provider offers several.")
        case .oidc:
            field("Issuer:", \.issuerURL, "https://login.example.com", name: "Issuer")
            field("Client ID:", \.clientID, "", name: "Client ID")
            FormRow(label: "Client secret:") {
                SecureField("Only when the client has one", text: $editor.draft.clientSecret).textFieldStyle(.roundedBorder).frame(width: 352)
                    .accessibilityLabel("Client secret")
            }
            field("Scope:", \.scope, "openid email profile offline_access", name: "Scope")
            field("IAM role ARN:", \.roleARN, "arn:aws:iam::123456789012:role/RedshiftUsers", name: "IAM role ARN")
            field("Session name:", \.roleSessionName, "Your email address", name: "Role session name")
            field("Authorization URL:", \.authorizationURL, "From the issuer", name: "Authorization URL")
            field("Token URL:", \.tokenURL, "From the issuer", name: "Token URL")
            Note(text: "Your identity provider’s OpenID Connect client for PuggleDB. PuggleDB opens your browser to sign in there, and AWS STS turns the ID "
                 + "token into the IAM role’s temporary credentials. Leave the authorization and token URLs empty when the issuer publishes them. "
                 + "The client secret, and the refresh token the identity provider gives, are kept in your keychain.")
        case .identityCenter:
            field("Issuer URL:", \.issuerURL, "https://identitycenter.amazonaws.com/ssoins-…", name: "Issuer URL")
            field("Region:", \.region, "The \(what)’s", name: "IAM Identity Center Region")
            field("Namespace:", \.identityNamespace, "Amazon Redshift’s", name: "Identity namespace")
            field("App name:", \.clientDisplayName, RedshiftSSOSettings.defaultClientDisplayName, name: "App name in IAM Identity Center")
            Note(text: "Your IAM Identity Center instance, from its settings. PuggleDB registers itself there, opens your browser to sign in, and Amazon "
                 + "Redshift takes the token IAM Identity Center gives. The refresh token is kept in your keychain.")
        }
        if kind != .identityCenter {
            Divider().padding(.vertical, 2)
            FormRow(label: "Database user:") {
                TextField("The identity provider’s", text: $editor.draft.profile.user).textFieldStyle(.roundedBorder).frame(width: 260)
                    .accessibilityLabel("Database user")
            }
            FormRow(label: "") {
                Toggle("Use the identity provider’s user instead", isOn: editor.sso(\.prefersIdentityProviderUser)).toggleStyle(.checkbox)
            }
            FormRow(label: "Database groups:") {
                TextField("The identity provider’s", text: $editor.draft.databaseGroups).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                    .accessibilityLabel("Database groups")
            }
            FormRow(label: "") {
                Toggle("Lowercase the groups", isOn: editor.sso(\.forceLowercase)).toggleStyle(.checkbox)
            }
            FormRow(label: "Create the user:") {
                Picker("Create the user", selection: editor.sso(\.autoCreate)) {
                    Text("As the identity provider says").tag(Bool?.none)
                    Text("When it doesn’t exist").tag(Bool?.some(true))
                    Text("Never").tag(Bool?.some(false))
                }
                .labelsHidden()
                .fixedSize()
            }
            FormRow(label: "Lasts (s):") {
                TextField(String(RedshiftSSOSettings.defaultDurationSeconds), text: editor.digits(\.duration))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                    .accessibilityLabel("Temporary password lasts, in seconds")
            }
            Note(text: "The database user and groups the temporary password is for, unless the identity provider names them.")
        }
        Divider().padding(.vertical, 2)
        RedshiftBrowserRows(editor: editor)
    }

    private func field(_ label: String, _ keyPath: WritableKeyPath<RedshiftSSOSettings, String>, _ placeholder: String, name: String) -> some View {
        FormRow(label: label) {
            TextField(placeholder, text: editor.sso(keyPath)).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel(name)
        }
    }
}

/// An identity provider's token: from a sign-in to Microsoft Entra ID in the browser, or pasted.
private struct RedshiftTokenRows: View {
    @Bindable var editor: RedshiftConnectionEditorState

    var body: some View {
        FormRow(label: "Token from:") {
            Picker("Token from", selection: editor.token(\.source)) {
                ForEach(RedshiftTokenSource.allCases, id: \.self) { source in Text(source.displayName).tag(source) }
            }
            .labelsHidden()
            .fixedSize()
        }
        switch editor.draft.token.source {
        case .browser:
            field("Tenant ID:", \.tenantID, "", name: "Tenant ID")
            field("Client ID:", \.clientID, "", name: "Client ID")
            FormRow(label: "Client secret:") {
                SecureField("Only when the app has one", text: $editor.draft.clientSecret).textFieldStyle(.roundedBorder).frame(width: 352)
                    .accessibilityLabel("Client secret")
            }
            field("Scope:", \.scope, "api://<client ID>/jwt_token", name: "Scope")
            field("Provider name:", \.providerName, "As CREATE IDENTITY PROVIDER named it", name: "Identity provider name in Amazon Redshift")
            field("Sign-in address:", \.authority, RedshiftTokenSettings.defaultAuthority, name: "Microsoft Entra ID sign-in address")
            Note(text: "The app registered in Microsoft Entra ID for Amazon Redshift, and the identity provider Amazon Redshift knows it as. PuggleDB opens "
                 + "your browser to sign in to Microsoft Entra ID, and Amazon Redshift takes the token it gives. The client secret, and the refresh token, "
                 + "are kept in your keychain.")
            Divider().padding(.vertical, 2)
            RedshiftBrowserRows(editor: editor)
        case .pasted:
            FormRow(label: "Token kind:") {
                Picker("Token kind", selection: editor.token(\.pastedKind)) {
                    ForEach(RedshiftPastedTokenKind.allCases, id: \.self) { kind in Text(kind.displayName).tag(kind) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if editor.draft.token.pastedKind.isIdentityCenter {
                field("Namespace:", \.identityNamespace, "Amazon Redshift’s", name: "Identity namespace")
            } else {
                field("Provider name:", \.providerName, "As CREATE IDENTITY PROVIDER named it", name: "Identity provider name in Amazon Redshift")
            }
            FormRow(label: "Token:") {
                SecureField(editor.hasPastedToken ? "Pasted this time PuggleDB is open" : "", text: $editor.draft.pastedToken)
                    .textFieldStyle(.roundedBorder).frame(width: 352)
                    .accessibilityLabel("Token")
            }
            Note(text: "A token from your identity provider, or from IAM Identity Center. PuggleDB keeps it only until it quits, never on disk or in the "
                 + "keychain. Without one, PuggleDB asks for it when it connects.")
        }
    }

    private func field(_ label: String, _ keyPath: WritableKeyPath<RedshiftTokenSettings, String>, _ placeholder: String, name: String) -> some View {
        FormRow(label: label) {
            TextField(placeholder, text: editor.token(keyPath)).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel(name)
        }
    }
}

/// The port of this Mac the browser comes back to after signing in, and how long PuggleDB waits for it.
private struct RedshiftBrowserRows: View {
    @Bindable var editor: RedshiftConnectionEditorState

    var body: some View {
        FormRow(label: "Browser port:") {
            TextField(String(RedshiftSSOSettings.defaultListenPort), text: editor.digits(\.listenPort))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                .accessibilityLabel("Browser port")
            Text("Wait (s):").font(.db(12.5)).fixedSize()
            TextField(String(RedshiftSSOSettings.defaultResponseTimeoutSeconds), text: editor.digits(\.responseTimeout))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                .accessibilityLabel("Wait for the browser, in seconds")
        }
        Note(text: editor.draft.browserNote)
    }
}

extension RedshiftConnectionDraft {
    /// Where the browser comes back to on this Mac after signing in, where PuggleDB listens on 127.0.0.1 and ::1: for IAM
    /// Identity Center, the address PuggleDB registers itself as a client with (RegisterClient); for the others, the
    /// address the identity provider sends the browser back to, as AWS's guides set it up (SAML's AWS app posts there),
    /// which the person registers with it.
    var browserRedirect: String {
        let port = Int(listenPort) ?? RedshiftSSOSettings.defaultListenPort
        return signsInThroughIdentityCenter ? "http://127.0.0.1:\(port)" : "http://localhost:\(port)/redshift/"
    }

    /// What the browser rows say about that address: who registers it.
    var browserNote: String {
        if signsInThroughIdentityCenter {
            return "After you sign in, your browser comes back to \(browserRedirect) on this Mac, which PuggleDB registers with IAM Identity Center "
                + "itself. PuggleDB waits this long for you to finish there."
        }
        return "After you sign in, your browser comes back to \(browserRedirect) on this Mac: register that address with your identity provider. "
            + "PuggleDB waits this long for you to finish there."
    }

    private var signsInThroughIdentityCenter: Bool { signIn == .browserSSO && sso.kind == .identityCenter }
}

// MARK: - AWS

/// Where the AWS keys come from: for IAM credentials and AWS Secrets Manager, for asking AWS why the cluster or
/// workgroup can't be reached, and for its tools. An access key's secret and session token are kept in the keychain; a
/// profile is read from the AWS folder, which PuggleDB may read once the person allows it.
struct RedshiftAWSTab: View {
    @Bindable var editor: RedshiftConnectionEditorState
    @State private var showsSecret = false

    private var what: String { editor.draft.profile.deployment == .serverless ? "workgroup" : "cluster" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "AWS keys:") {
                Picker("AWS keys", selection: $editor.draft.awsKeys) {
                    ForEach(editor.awsKeyChoices) { choice in Text(Self.title(choice)).tag(choice) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            switch editor.draft.awsKeys {
            case .none:
                Note(text: editor.draft.signIn.usesAWSKeys
                     ? "\(editor.draft.signIn.title) signs its requests to AWS with AWS keys: choose where they come from."
                     : "Without AWS keys the connection signs in all the same, but PuggleDB can’t say why the \(what) can’t be reached, or offer its tools.",
                     color: editor.draft.signIn.usesAWSKeys ? Theme.warning : Theme.textSecondary)
            case .accessKey:
                accessKeyRows
            case .environment:
                Note(text: editor.environmentHasKeys
                     ? "PuggleDB reads AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN from its environment each time it needs them. They’re "
                       + "there only while PuggleDB is opened from Terminal with them set."
                     : "PuggleDB wasn’t opened with AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set, so it has no keys from its environment now.",
                     color: editor.environmentHasKeys ? Theme.textSecondary : Theme.warning)
            case .profile:
                profileRows
            }
            Note(text: "PuggleDB talks to AWS only to sign in with IAM or AWS Secrets Manager, to ask why the \(what) can’t be reached when connecting fails, "
                 + "and when you use the \(what)’s tools: its status, pausing and resuming, resizing, snapshots. It asks in the \(what)’s Region, on the Connection tab.")
        }
        .padding(.top, 4)
    }

    private var accessKeyRows: some View {
        Group {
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
            Note(text: "The secret access key and session token are kept in your keychain.")
        }
    }

    /// The profile (chosen from the AWS folder's once PuggleDB may read them, typed until then), why it can't be used when
    /// it can't, and PuggleDB's access to the folder.
    private var profileRows: some View {
        Group {
            FormRow(label: "Profile:") {
                if editor.awsProfileNames.isEmpty {
                    TextField("default", text: $editor.draft.awsProfileName)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                        .accessibilityLabel("AWS profile")
                } else {
                    Picker("AWS profile", selection: profileChoice) {
                        ForEach(editor.awsProfileChoices, id: \.self) { name in Text(name).tag(name) }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }
            }
            if let problem = editor.awsProfileNamesProblem ?? editor.awsProfileProblem {
                Note(text: problem, color: Theme.warning)
            }
            switch editor.awsFolderAccess {
            case .given(let folder):
                Note(text: "PuggleDB reads the profile from \(RedshiftConnectionAWSFolder.shortPath(folder)): its config and credentials files, and IAM "
                     + "Identity Center’s sign-in cache. A profile may take on a role, sign in through IAM Identity Center, and name the Region.")
            case .notGiven:
                Note(text: "PuggleDB reads the profile from your AWS folder (~/.aws), which the sandbox lets it read only once you allow it.")
            case .lost:
                Note(text: "PuggleDB’s access to the AWS folder no longer works: the folder was removed, or made again. Allow access to it again.",
                     color: Theme.warning)
            }
            FormRow(label: "") {
                Button("Allow Access to the AWS Folder…") { editor.allowAWSFolderAccess() }
                    .help("Choose the .aws folder in your home folder, so PuggleDB can read your AWS profiles")
            }
            if let problem = editor.awsFolderProblem {
                Note(text: problem, color: Theme.danger)
            }
        }
        .onAppear { editor.refreshAWSFolderAccess() }
        .onChange(of: editor.draft.awsProfileName) { _, _ in editor.checkAWSProfile() }
    }

    /// The profile chosen, with `default` for an empty name.
    private var profileChoice: Binding<String> {
        Binding(get: { editor.draft.effectiveAWSProfileName }, set: { name in
            editor.draft.awsProfileName = name == "default" && editor.draft.awsProfileName.isEmpty ? "" : name
        })
    }

    /// A choice's name on the tab: the Kit's names for where AWS keys come from.
    static func title(_ choice: RedshiftConnectionAWSKeys) -> String {
        switch choice {
        case .none: "None"
        case .accessKey: RedshiftAWSCredentialSource.accessKey(accessKeyID: "").displayName
        case .environment: RedshiftAWSCredentialSource.environment.displayName
        case .profile: RedshiftAWSCredentialSource.profile(name: "").displayName
        }
    }
}

// MARK: - TLS

/// TLS: the SSL mode, and the certificate authority a verified server certificate must come from. Redshift takes no
/// client certificate.
struct RedshiftTLSTab: View {
    @Bindable var editor: RedshiftConnectionEditorState

    private var what: String { editor.draft.profile.deployment == .serverless ? "workgroup" : "cluster" }
    private var verifies: Bool { [.verifyCA, .verifyFull].contains(editor.draft.profile.sslMode) }

    /// Whether the server's certificate must be signed by the connection's own certificate authority, rather than one
    /// macOS trusts.
    private var usesOwnAuthority: Binding<Bool> {
        Binding(get: { editor.draft.profile.tls.caCertificate != nil }, set: { own in
            if !own { editor.draft.profile.tls.caCertificate = nil }
            if own, editor.draft.profile.tls.caCertificate == nil { chooseCA() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "SSL mode:") {
                Picker("SSL mode", selection: $editor.draft.profile.sslMode) {
                    ForEach(PostgresSSLMode.allCases, id: \.self) { mode in
                        HStack(spacing: 10) {
                            Text(mode.rawValue).font(.code(12)).frame(width: 82, alignment: .leading)
                            Text(PostgresTLSTab.explanation(mode)).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                        .tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            Note(text: "Only verify-ca and verify-full make sure it’s the real \(what): with the others, someone between you and it could pose as it. "
                 + "Choose verify-ca when the host isn’t the name on the certificate, such as an IP address.")
            if verifies {
                FormRow(label: "Server certificate:") {
                    Picker("Server certificate", selection: usesOwnAuthority) {
                        Text("Trusted by macOS").tag(false)
                        Text("Signed by my own certificate authority").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
                if let ca = editor.draft.profile.tls.caCertificate {
                    FormRow(label: "Certificate authority:") {
                        Text(ca.fileName).font(.code(12))
                        Button("Choose…", action: chooseCA)
                            .accessibilityLabel("Choose the certificate authority’s certificate")
                    }
                }
                Note(text: "Amazon Redshift’s endpoints have certificates from Amazon’s own certificate authorities, which macOS trusts. Choose your own for a "
                     + "custom domain name whose certificate it signed, or for a local stand-in’s.")
            }
        }
        .padding(.top, 4)
    }

    /// Choose…: a certificate authority's PEM file from an open panel; a file that isn't one is refused, saying why.
    func chooseCA() {
        guard let ca = CertificateChooser.certificateAuthority(refuse: { editor.problem = $0 }) else { return }
        editor.draft.profile.tls.caCertificate = ca
        editor.problem = nil
    }
}

// MARK: - Advanced

/// What sessions start with (the application name, the query group, the statement timeout), the sign-in timeout, TCP
/// keepalives, read-only, and the settings PuggleDB has no field for.
struct RedshiftAdvancedTab: View {
    @Bindable var editor: RedshiftConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Application name:") {
                TextField("PuggleDB", text: $editor.draft.applicationName)
                    .textFieldStyle(.roundedBorder).frame(width: 220)
                    .accessibilityLabel("Application name")
            }
            Note(text: "How Amazon Redshift’s system tables and logs name this connection’s sessions.")
            FormRow(label: "Query group:") {
                TextField("None", text: $editor.draft.profile.queryGroup)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("Query group")
            }
            Note(text: "The workload management query group statements run in (SET query_group), for a queue of their own.")
            FormRow(label: "Statement timeout (s):") {
                TextField("No limit", text: editor.digits(\.statementTimeout))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 110)
                    .accessibilityLabel("Statement timeout in seconds")
            }
            FormRow(label: "Sign-in timeout (s):") {
                TextField(String(RedshiftProfile.defaultLoginTimeoutSeconds), text: editor.digits(\.loginTimeout))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 110)
                    .accessibilityLabel("Sign-in timeout in seconds")
            }
            Note(text: "Leave a field empty for the default shown in gray. A statement still running when its timeout is up is stopped. "
                 + "The sign-in timeout doesn’t count the time you take in the browser.")
            FormRow(label: "") {
                Toggle("Send TCP keepalives", isOn: $editor.draft.profile.usesKeepalives).toggleStyle(.checkbox)
            }
            if editor.draft.profile.usesKeepalives {
                FormRow(label: "First after idle (s):") {
                    TextField("PuggleDB’s", text: editor.digits(\.keepaliveIdle))
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 110)
                        .accessibilityLabel("Seconds idle before the first keepalive")
                }
            }
            Note(text: "Keepalives keep an idle connection open through firewalls and NAT gateways. They send no SQL, so a Serverless workgroup doesn’t bill for them.")
            Divider().padding(.vertical, 4)
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly).toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: statements that write are refused before they’re sent, and editing is off. "
                 + "The user’s own privileges aren’t changed.")
            Divider().padding(.vertical, 4)
            FormRow(label: "Other settings:") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(editor.draft.parameters.enumerated()), id: \.element.id) { index, _ in
                        HStack(spacing: 6) {
                            TextField("name", text: keyBinding(index))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                                .accessibilityLabel("Other setting \(index + 1), its name")
                            Text("=").foregroundStyle(Theme.textSecondary)
                            TextField("value", text: valueBinding(index))
                                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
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
                        Label("Add Setting", systemImage: "plus")
                    }
                    .buttonStyle(.link)
                }
            }
            Note(text: "Connection string settings PuggleDB has no field for, kept as written.")
        }
        .padding(.top, 4)
    }

    private func keyBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.parameters.indices.contains(index) ? editor.draft.parameters[index].key : "" },
                set: { if editor.draft.parameters.indices.contains(index) { editor.draft.parameters[index].key = $0 } })
    }

    private func valueBinding(_ index: Int) -> Binding<String> {
        Binding(get: { editor.draft.parameters.indices.contains(index) ? editor.draft.parameters[index].value : "" },
                set: { if editor.draft.parameters.indices.contains(index) { editor.draft.parameters[index].value = $0 } })
    }
}
