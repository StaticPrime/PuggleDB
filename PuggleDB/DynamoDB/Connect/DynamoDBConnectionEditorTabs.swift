import AppKit
import PuggleDBKit
import SwiftUI

// The Amazon DynamoDB connection editor's own tabs: Connection, AWS, TLS and Advanced. SSH and Proxy are the shared
// forms (ConnectionEditorParts.swift).

// MARK: - Connection

/// Where requests go: an AWS Region (with its FIPS, dual-stack and account-based endpoints), DynamoDB local, a custom
/// endpoint (a VPC endpoint, a stand-in), or a DAX cluster with its region's DynamoDB endpoint for the rest.
struct DynamoDBConnectionTab: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    private var profile: DynamoDBProfile { editor.draft.profile }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Connect to:") {
                Picker("Connect to", selection: editor.deployment) {
                    ForEach(DynamoDBDeployment.allCases, id: \.self) { deployment in Text(deployment.displayName).tag(deployment) }
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
            }
            switch profile.deployment {
            case .aws:
                regionRow(required: true)
                endpointToggles
                accountRows
            case .local:
                FormRow(label: "Endpoint:") {
                    TextField(DynamoDBProfile.defaultLocalEndpoint, text: editor.endpoint)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                        .accessibilityLabel("Endpoint")
                }
                FormRow(label: "Region:") {
                    TextField(DynamoDBProfile.defaultLocalRegion, text: $editor.draft.profile.region)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 140)
                        .accessibilityLabel("Region")
                }
                Note(text: "DynamoDB local’s address. It keeps a separate set of tables for each access key ID and region unless it was started with "
                     + "-sharedDb, so use the ones your programs use to see their tables.")
            case .customEndpoint:
                FormRow(label: "Endpoint:") {
                    TextField("https://vpce-0123456789abcdef0-abcdefgh.dynamodb.us-east-1.vpce.amazonaws.com", text: editor.endpoint)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 440)
                        .accessibilityLabel("Endpoint")
                }
                FormRow(label: "Streams endpoint:") {
                    TextField("The region’s own", text: $editor.draft.profile.streamsEndpointURL)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 440)
                        .accessibilityLabel("DynamoDB Streams endpoint")
                }
                FormRow(label: "Region:") {
                    TextField(DynamoDBEndpoints.region(inHost: profile.effectiveEndpointURL?.host ?? "").map { $0 + ", from the endpoint" } ?? "us-east-1",
                              text: $editor.draft.profile.region)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                        .accessibilityLabel("Region")
                }
                Note(text: "An interface VPC endpoint for Amazon DynamoDB, a gateway that forwards to it, or a local DynamoDB stand-in. Requests are "
                     + "signed for the region, which an endpoint of AWS’s names.")
            case .dax:
                FormRow(label: "Cluster endpoint:") {
                    TextField("daxs://my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com", text: editor.clusterEndpoint)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 440)
                        .accessibilityLabel("DAX cluster endpoint")
                }
                FormRow(label: "") {
                    Toggle("Use TLS (the cluster encrypts in transit)", isOn: $editor.draft.dax.usesTLS).toggleStyle(.checkbox)
                    Button("Choose Cluster…") { editor.chooseCluster() }
                        .help("List the DAX clusters the AWS keys may see in the AWS Region, and fill in the endpoint from one")
                }
                FormRow(label: "Cluster name:") {
                    TextField("From the endpoint", text: $editor.draft.dax.clusterName)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                        .accessibilityLabel("DAX cluster name")
                }
                Note(text: "The cluster’s endpoint, from its page in the DynamoDB console: daxs:// when it encrypts in transit, dax:// when not. "
                     + "Items are read and written through the cluster; tables, indexes, backups and the rest go to DynamoDB in its region.")
                regionRow(required: true)
                endpointToggles
            }
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("Paste or Copy…") { editor.showsConnectionString = true }
                    .help("Fill in the settings from a connection string, or copy the one they make")
            }
        }
        .padding(.top, 4)
    }

    private func regionRow(required: Bool) -> some View {
        FormRow(label: "AWS Region:") {
            Picker("AWS Region", selection: $editor.draft.profile.region) {
                if profile.region.isEmpty { Text("Choose a Region").tag("") }
                ForEach(regionChoices) { region in Text(region.title).tag(region.code) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    /// FIPS and dual-stack endpoints, for a Region and a DAX cluster's DynamoDB.
    @ViewBuilder private var endpointToggles: some View {
        FormRow(label: "") {
            Toggle("FIPS endpoints", isOn: $editor.draft.profile.usesFIPS).toggleStyle(.checkbox)
            Toggle("Dual-stack endpoints (IPv6)", isOn: $editor.draft.profile.usesDualStack).toggleStyle(.checkbox)
        }
        Note(text: "FIPS endpoints use FIPS 140-validated cryptography (dynamodb-fips.\(regionForNote).amazonaws.com). Dual-stack endpoints take "
             + "IPv6 as well as IPv4 (dynamodb.\(regionForNote).api.aws).")
    }

    /// Account-based endpoints, which AWS routes by the account ID.
    @ViewBuilder private var accountRows: some View {
        FormRow(label: "Account endpoint:") {
            Picker("Account endpoint", selection: $editor.draft.profile.accountIDEndpointMode) {
                ForEach(DynamoDBAccountIDEndpointMode.allCases, id: \.self) { mode in Text(mode.displayName).tag(mode) }
            }
            .labelsHidden()
            .fixedSize()
            Text("Account ID:").font(.db(12.5)).fixedSize()
            TextField("From the keys", text: editor.digits(\.profile.accountID))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 130)
                .accessibilityLabel("AWS account ID")
        }
        Note(text: "Account-based endpoints (123456789012.ddb.\(regionForNote).amazonaws.com) route requests by the AWS account. Its ID comes from "
             + "the keys when their source says it, or type it.")
    }

    private var regionForNote: String { profile.region.isEmpty ? "us-east-1" : profile.region }

    /// The commercial Regions, with the settings' own first when it isn't one of them.
    private var regionChoices: [AWSRegion] {
        let current = profile.region
        guard !current.isEmpty, !AWSRegion.commercial.contains(where: { $0.code == current }) else { return AWSRegion.commercial }
        return [AWSRegion.named(current)] + AWSRegion.commercial
    }
}

// MARK: - AWS

/// Where the AWS keys come from (an access key, the environment's, an AWS profile, IAM Identity Center, SAML or OpenID
/// Connect single sign-on, or DynamoDB local's placeholder key), and the IAM role taken on with them.
struct DynamoDBAWSTab: View {
    @Bindable var editor: DynamoDBConnectionEditorState
    @State private var showsSecret = false

    private var isLocal: Bool { editor.draft.profile.deployment == .local }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "AWS keys:") {
                Picker("AWS keys", selection: $editor.draft.keys) {
                    ForEach(editor.awsKeyChoices) { choice in Text(choice.title).tag(choice) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            switch editor.draft.keys {
            case .accessKey: accessKeyRows
            case .environment:
                Note(text: editor.environmentHasKeys
                     ? "PuggleDB reads AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN from its environment each time it signs in. They’re "
                       + "there only while PuggleDB is opened from Terminal with them set."
                     : "PuggleDB wasn’t opened with AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set, so it has no keys from its environment now.",
                     color: editor.environmentHasKeys ? Theme.textSecondary : Theme.warning)
            case .profile: DynamoDBAWSProfileRows(editor: editor)
            case .identityCenter: DynamoDBIdentityCenterRows(editor: editor)
            case .saml: DynamoDBSAMLRows(editor: editor)
            case .webIdentity: DynamoDBWebIdentityRows(editor: editor)
            case .localPlaceholder:
                FormRow(label: "Access key ID:") {
                    TextField(AWSKeySource.defaultLocalAccessKeyID, text: $editor.draft.localAccessKeyID)
                        .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                        .accessibilityLabel("Placeholder access key ID")
                }
                Note(text: "DynamoDB local takes any keys and keeps a separate set of tables for each access key ID, so this one names the set. "
                     + "There’s no secret to keep.")
            }
            if isLocal {
                if editor.draft.keys != .localPlaceholder {
                    Note(text: "DynamoDB local checks no keys: these sign the requests as they would for AWS.")
                }
            } else {
                Divider().padding(.vertical, 4)
                DynamoDBRoleRows(editor: editor)
            }
        }
        .padding(.top, 4)
    }

    private var accessKeyRows: some View {
        Group {
            FormRow(label: "Access key ID:") {
                TextField("AKIA…", text: editor.accessKeyID)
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
            if let expiration = editor.draft.pastedExpiration {
                Note(text: expiration > .now
                     ? "These temporary keys expire \(expiration.formatted(date: .abbreviated, time: .shortened))."
                     : "These temporary keys expired \(expiration.formatted(date: .abbreviated, time: .shortened)): paste new ones.",
                     color: expiration > .now ? Theme.textSecondary : Theme.warning)
            }
            Note(text: "The secret access key and session token are kept in your keychain. Paste the export AWS_ACCESS_KEY_ID=… lines AWS’s tools "
                 + "print into the access key ID to fill in all three.")
        }
    }
}

/// An AWS profile, from the AWS folder once PuggleDB may read it.
private struct DynamoDBAWSProfileRows: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    var body: some View {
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
        .onAppear { editor.refreshAWSFolderAccess() }
        .onChange(of: editor.draft.awsProfileName) { _, _ in editor.checkAWSProfile() }
        if let problem = editor.awsProfileNamesProblem ?? editor.awsProfileProblem {
            Note(text: problem, color: Theme.warning)
        }
        switch editor.awsFolderAccess {
        case .given(let folder):
            Note(text: "PuggleDB reads the profile from \(RedshiftConnectionAWSFolder.shortPath(folder)): its config and credentials files. A profile "
                 + "may take on a role (asking for an MFA code when it names a device), run a command for its keys, or sign in through IAM Identity "
                 + "Center, whose sign-in PuggleDB uses while the cache in sso/cache says it lasts. After that, PuggleDB signs in in your browser "
                 + "itself, and never changes the cache.")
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

    /// The profile chosen, with `default` for an empty name.
    private var profileChoice: Binding<String> {
        Binding(get: { editor.draft.effectiveAWSProfileName }, set: { name in
            editor.draft.awsProfileName = name == "default" && editor.draft.awsProfileName.isEmpty ? "" : name
        })
    }
}

/// IAM Identity Center: the AWS access portal, and the account and role whose keys PuggleDB takes.
private struct DynamoDBIdentityCenterRows: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    var body: some View {
        field("Start URL:", \.startURL, "https://my-company.awsapps.com/start", name: "AWS access portal start URL", width: 352)
        field("Region:", \.region, "us-east-1", name: "IAM Identity Center Region", width: 140)
        field("Account ID:", \.accountID, "Choose when signing in", name: "AWS account ID", width: 220)
        field("Role:", \.roleName, "Choose when signing in", name: "Permission set role", width: 220)
        field("App name:", \.clientDisplayName, "PuggleDB", name: "App name in IAM Identity Center", width: 220)
        Note(text: "Your AWS access portal’s start URL and IAM Identity Center’s Region, from its settings. PuggleDB registers itself there, opens your "
             + "browser to sign in, and takes the keys of the account’s role. Leave the account or the role empty to choose when signing in. "
             + "The refresh token is kept in your keychain.")
        Divider().padding(.vertical, 2)
        DynamoDBBrowserRows(editor: editor, comesBackTo: "http://127.0.0.1:\(port)", registers: false)
    }

    private var port: Int { Int(editor.draft.listenPort) ?? AWSBrowserSignInDefaults.listenPort }

    private func field(_ label: String, _ keyPath: WritableKeyPath<AWSIdentityCenterSettings, String>, _ placeholder: String, name: String,
                       width: CGFloat) -> some View {
        FormRow(label: label) {
            TextField(placeholder, text: $editor.draft.identityCenter[dynamicMember: keyPath])
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: width)
                .accessibilityLabel(name)
        }
    }
}

/// SAML single sign-on: the identity provider's sign-in page for AWS, and the role its response offers.
private struct DynamoDBSAMLRows: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    var body: some View {
        FormRow(label: "Sign-in URL:") {
            TextField("https://idp.example.com/app/amazon_aws/sso/saml", text: $editor.draft.saml.loginURL)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel("Identity provider sign-in URL")
        }
        FormRow(label: "IAM role:") {
            TextField("Chosen when there are several", text: $editor.draft.saml.preferredRole)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel("IAM role ARN")
        }
        FormRow(label: "Path:") {
            TextField(AWSSAMLFederationSettings.defaultListenPath, text: $editor.draft.saml.listenPath)
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 140)
                .accessibilityLabel("Path the SAML response is posted to")
            Text("Lasts (s):").font(.db(12.5)).fixedSize()
            TextField("3600", text: editor.digits(\.federationDuration))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                .accessibilityLabel("Role session lasts, in seconds")
        }
        Note(text: "Your identity provider’s app for AWS. PuggleDB opens its sign-in URL in your browser, and AWS STS turns the SAML response that comes "
             + "back into the IAM role’s keys (AssumeRoleWithSAML). Type the role’s ARN to skip choosing one when the identity provider offers several.")
        Divider().padding(.vertical, 2)
        DynamoDBBrowserRows(editor: editor, comesBackTo: "http://127.0.0.1:\(port)\(path)", registers: true)
    }

    private var port: Int { Int(editor.draft.listenPort) ?? AWSBrowserSignInDefaults.listenPort }

    private var path: String {
        let typed = DynamoDBConnectionDraft.trimmed(editor.draft.saml.listenPath)
        if typed.isEmpty { return AWSSAMLFederationSettings.defaultListenPath }
        return typed.hasPrefix("/") ? typed : "/" + typed
    }
}

/// OpenID Connect single sign-on: the identity provider's client, and the IAM role its ID token is traded for.
private struct DynamoDBWebIdentityRows: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    var body: some View {
        field("Issuer:", \.issuerURL, "https://login.example.com", name: "Issuer")
        field("Client ID:", \.clientID, "", name: "Client ID")
        FormRow(label: "Client secret:") {
            SecureField("Only when the client has one", text: $editor.draft.clientSecret).textFieldStyle(.roundedBorder).frame(width: 352)
                .accessibilityLabel("Client secret")
        }
        field("Scope:", \.scope, "openid", name: "Scope")
        field("IAM role ARN:", \.roleARN, "arn:aws:iam::123456789012:role/DynamoDBUsers", name: "IAM role ARN")
        field("Session name:", \.roleSessionName, "Made by PuggleDB", name: "Role session name")
        field("Authorization URL:", \.authorizationURL, "From the issuer", name: "Authorization URL")
        field("Token URL:", \.tokenURL, "From the issuer", name: "Token URL")
        FormRow(label: "Lasts (s):") {
            TextField("3600", text: editor.digits(\.federationDuration))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                .accessibilityLabel("Role session lasts, in seconds")
        }
        Note(text: "Your identity provider’s OpenID Connect client for PuggleDB. PuggleDB opens your browser to sign in there, and AWS STS turns the ID "
             + "token into the IAM role’s keys (AssumeRoleWithWebIdentity). Leave the authorization and token URLs empty when the issuer publishes "
             + "them. The client secret, and the refresh token the identity provider gives, are kept in your keychain.")
        Divider().padding(.vertical, 2)
        DynamoDBBrowserRows(editor: editor, comesBackTo: "http://localhost:\(port)/dynamodb/", registers: true)
    }

    private var port: Int { Int(editor.draft.listenPort) ?? AWSBrowserSignInDefaults.listenPort }

    private func field(_ label: String, _ keyPath: WritableKeyPath<AWSWebIdentitySettings, String>, _ placeholder: String, name: String) -> some View {
        FormRow(label: label) {
            TextField(placeholder, text: $editor.draft.webIdentity[dynamicMember: keyPath])
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel(name)
        }
    }
}

/// The port of this Mac the browser comes back to after signing in, and how long PuggleDB waits for it.
private struct DynamoDBBrowserRows: View {
    @Bindable var editor: DynamoDBConnectionEditorState
    /// Where the browser comes back to on this Mac.
    let comesBackTo: String
    /// Whether the person registers that address with the identity provider (IAM Identity Center is told by PuggleDB).
    let registers: Bool

    var body: some View {
        FormRow(label: "Browser port:") {
            TextField(String(AWSBrowserSignInDefaults.listenPort), text: editor.digits(\.listenPort))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                .accessibilityLabel("Browser port")
            Text("Wait (s):").font(.db(12.5)).fixedSize()
            TextField(String(AWSBrowserSignInDefaults.responseTimeoutSeconds), text: editor.digits(\.responseTimeout))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                .accessibilityLabel("Wait for the browser, in seconds")
        }
        Note(text: registers
             ? "After you sign in, your browser comes back to \(comesBackTo) on this Mac: register that address with your identity provider. "
               + "PuggleDB waits this long for you to finish there."
             : "After you sign in, your browser comes back to \(comesBackTo) on this Mac, which PuggleDB registers with IAM Identity Center "
               + "itself. PuggleDB waits this long for you to finish there.")
    }
}

/// The IAM role taken on with the keys: its ARN, external ID, MFA device and session.
private struct DynamoDBRoleRows: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    var body: some View {
        FormRow(label: "") {
            Toggle("Take on an IAM role with these keys", isOn: $editor.draft.takesRole).toggleStyle(.checkbox)
        }
        if editor.draft.takesRole {
            field("Role ARN:", \.roleARN, "arn:aws:iam::123456789012:role/DynamoDBAdmin", name: "IAM role ARN", width: 352)
            field("External ID:", \.externalID, "Only when the role asks for one", name: "External ID", width: 352)
            field("MFA device:", \.mfaSerial, "arn:aws:iam::123456789012:mfa/you", name: "MFA device serial number or ARN", width: 352)
            FormRow(label: "Session name:") {
                TextField("Made by PuggleDB", text: $editor.draft.role.roleSessionName)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
                    .accessibilityLabel("Role session name")
                Text("Lasts (s):").font(.db(12.5)).fixedSize()
                TextField("3600", text: editor.digits(\.roleDuration))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                    .accessibilityLabel("Role session lasts, in seconds")
            }
            Note(text: "AWS STS gives the role’s keys for the keys above (AssumeRole), in another account too when the role trusts yours. With an MFA "
                 + "device, PuggleDB asks for its code each time it signs in, and never keeps it. A role taken on from another role’s keys lasts "
                 + "an hour at most.")
        } else {
            Note(text: "To use DynamoDB as an IAM role, in this account or another, take it on with these keys.")
        }
    }

    private func field(_ label: String, _ keyPath: WritableKeyPath<AWSAssumeRoleSettings, String>, _ placeholder: String, name: String,
                       width: CGFloat) -> some View {
        FormRow(label: label) {
            TextField(placeholder, text: $editor.draft.role[dynamicMember: keyPath])
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: width)
                .accessibilityLabel(name)
        }
    }
}

// MARK: - TLS

/// TLS: the certificate authority the endpoint's certificate must come from, or none checked, for an endpoint that isn't
/// AWS's own. DynamoDB local over http:// takes no TLS.
struct DynamoDBTLSTab: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    private enum Trust: String, CaseIterable {
        case system, customCA, any
    }

    private var trust: Binding<Trust> {
        Binding(get: {
            if editor.draft.profile.tls.allowsInvalidCertificates { return .any }
            return editor.draft.profile.tls.caCertificate != nil ? .customCA : .system
        }, set: { trust in
            editor.draft.profile.tls.allowsInvalidCertificates = trust == .any
            if trust != .customCA { editor.draft.profile.tls.caCertificate = nil }
            if trust == .customCA, editor.draft.profile.tls.caCertificate == nil { chooseCA() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Server certificate:") {
                Picker("Server certificate", selection: trust) {
                    Text("Trusted by macOS").tag(Trust.system)
                    Text("Signed by my own certificate authority").tag(Trust.customCA)
                    Text("Accept any certificate (not secure)").tag(Trust.any)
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
            if editor.draft.profile.tls.allowsInvalidCertificates {
                Note(text: "Any certificate is accepted, so someone between you and the endpoint could pose as it and read your keys’ requests. Use this "
                     + "only for a local stand-in.", color: Theme.danger)
            }
            FormRow(label: "") {
                Toggle("Allow host names that don’t match the certificate", isOn: $editor.draft.profile.tls.allowsInvalidHostnames)
                    .toggleStyle(.checkbox)
            }
            Note(text: "Amazon DynamoDB’s and DAX’s endpoints have certificates from Amazon’s own certificate authorities, which macOS trusts. Choose your "
                 + "own for a VPC endpoint behind a proxy that inspects TLS, or for a local stand-in’s. It applies to AWS STS and IAM Identity Center "
                 + "too. DynamoDB local over http:// takes no TLS.")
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

/// How long a request's try waits, how many tries it gets, read-only, and the settings PuggleDB has no field for.
struct DynamoDBAdvancedTab: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Request timeout (s):") {
                TextField(String(DynamoDBProfile.defaultRequestTimeoutSeconds), text: editor.digits(\.requestTimeout))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 110)
                    .accessibilityLabel("Request timeout in seconds")
            }
            FormRow(label: "Tries:") {
                TextField(String(DynamoDBProfile.defaultMaxAttempts), text: editor.digits(\.maxAttempts))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 110)
                    .accessibilityLabel("Tries per request")
            }
            Note(text: "Leave a field empty for the default shown in gray. A request AWS throttles, or that fails on the way, is tried again after a "
                 + "short wait, up to this many tries in all (at most 10).")
            Divider().padding(.vertical, 4)
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly).toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: requests that write are refused before they’re sent, and editing is off. "
                 + "The keys’ own permissions aren’t changed.")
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
