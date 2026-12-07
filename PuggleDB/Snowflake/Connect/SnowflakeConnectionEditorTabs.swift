import AppKit
import PuggleDBKit
import SwiftUI

// The Snowflake connection editor's own tabs: Account, Authentication, Session and Advanced. SSH and Proxy are the
// shared forms (ConnectionEditorParts.swift).

// MARK: - Account

struct SnowflakeAccountTab: View {
    @Bindable var editor: SnowflakeConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Account identifier:") {
                TextField("myorg-myaccount", text: editor.account)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                    .accessibilityLabel("Account identifier")
            }
            Note(text: "Your account’s identifier, orgname-accountname (myorg-myaccount), or its account locator (xy12345.us-east-2.aws). "
                 + "Find it in Snowflake’s web interface: open the account menu at the bottom left, then View account details. Or paste the account’s URL or a connection string here.")
            FormRow(label: "Host:") {
                TextField(editor.draft.accountHost, text: $editor.draft.profile.host)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                    .accessibilityLabel("Host")
                Text("Port:").font(.db(12.5)).fixedSize()
                TextField(String(SnowflakeProfile.defaultPort), text: editor.port)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 56)
                    .accessibilityLabel("Port")
            }
            Note(text: "Leave the host empty for the account’s own. Type one for a private link’s host, or for a local Snowflake stand-in on this Mac.")
            FormRow(label: "") {
                Toggle("Use HTTPS", isOn: $editor.draft.profile.usesTLS).toggleStyle(.checkbox)
            }
            Note(text: "Snowflake takes only HTTPS. Plain HTTP goes only to a stand-in on this Mac (localhost, 127.0.0.1 or ::1).")
            Divider().padding(.vertical, 4)
            FormRow(label: "Connection string:") {
                Button("Paste or Copy…") { editor.showsConnectionString = true }
                    .help("Fill in the settings from a connection string, or copy the one they make")
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - Authentication

struct SnowflakeAuthenticationTab: View {
    @Bindable var editor: SnowflakeConnectionEditorState
    @State private var showsPassword = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Sign in with:") {
                Picker("Sign in with", selection: $editor.draft.signIn) {
                    ForEach(SnowflakeSignInMethod.allCases) { method in Text(method.title).tag(method) }
                }
                .labelsHidden()
                .fixedSize()
            }
            if editor.draft.signIn.needsUser {
                FormRow(label: "User:") {
                    TextField("JANE", text: $editor.draft.profile.user).textFieldStyle(.roundedBorder).frame(width: 260)
                        .accessibilityLabel("User")
                }
                Note(text: "The user’s login name.")
            }
            switch editor.draft.signIn {
            case .password:
                passwordRow
            case .mfaPush:
                passwordRow
                Note(text: "Snowflake sends a notification to your phone each time PuggleDB signs in: PuggleDB asks you to approve the sign-in on your phone, and waits. "
                     + "Where the account allows it (ALLOW_CLIENT_MFA_CACHING), Snowflake gives a token that skips this for a while, kept in your keychain.")
            case .mfaPasscode:
                passwordRow
                Note(text: "PuggleDB asks for the passcode from your authenticator app each time it signs in.")
            case .keyPair:
                SnowflakeKeyPairRows(editor: editor)
            case .programmaticAccessToken:
                FormRow(label: "Token:") {
                    SecureField("", text: $editor.draft.programmaticAccessToken).textFieldStyle(.roundedBorder).frame(width: 352)
                        .accessibilityLabel("Programmatic access token")
                }
                Note(text: "A programmatic access token made for the user, in Snowflake’s web interface or with ALTER USER … ADD PROGRAMMATIC ACCESS TOKEN. It’s kept in your keychain.")
            case .browserSSO:
                Note(text: "PuggleDB opens your browser to sign in with your identity provider, and waits until you have. "
                     + "Where the account allows it (ALLOW_ID_TOKEN), Snowflake gives a token that skips the browser for a while, kept in your keychain.")
            case .snowflakeOAuth, .externalOAuth:
                SnowflakeOAuthRows(editor: editor)
            case .oauthAccessToken:
                FormRow(label: "Access token:") {
                    SecureField(editor.hasPastedToken ? "Pasted this time PuggleDB is open" : "", text: $editor.draft.accessToken)
                        .textFieldStyle(.roundedBorder).frame(width: 352)
                        .accessibilityLabel("OAuth access token")
                }
                Note(text: "An OAuth access token from your identity provider. PuggleDB keeps it only until it quits, never on disk or in the keychain: paste a new one when it runs out.")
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

/// Key pair sign-in: the private key file, whose bytes go to the keychain, and its passphrase when it's encrypted.
private struct SnowflakeKeyPairRows: View {
    @Bindable var editor: SnowflakeConnectionEditorState

    var body: some View {
        FormRow(label: "Private key:") {
            if editor.draft.privateKey != nil {
                Text(editor.draft.keyFileName ?? "Saved key").font(.code(12))
                Button("Remove") {
                    editor.draft.privateKey = nil
                    editor.draft.keyFileName = nil
                    editor.draft.privateKeyPassphrase = ""
                }
                .accessibilityLabel("Remove the private key")
            }
            Button("Choose…", action: chooseKey)
                .accessibilityLabel("Choose the private key file")
        }
        if editor.draft.privateKey != nil {
            FormRow(label: "Passphrase:") {
                SecureField("Only for an encrypted key", text: $editor.draft.privateKeyPassphrase).textFieldStyle(.roundedBorder).frame(width: 260)
                    .accessibilityLabel("Private key passphrase")
            }
        }
        Note(text: "The private key (a .p8 or .pem file) whose public key is set on the user with ALTER USER … SET RSA_PUBLIC_KEY. "
             + "The key and its passphrase are kept in your keychain.")
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.message = "Choose the private key whose public key is set on the Snowflake user."
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        editor.draft.privateKey = data
        editor.draft.keyFileName = url.lastPathComponent
    }
}

/// OAuth sign-in: the client, and for External OAuth the identity provider's endpoints; the browser opens to sign in.
private struct SnowflakeOAuthRows: View {
    @Bindable var editor: SnowflakeConnectionEditorState

    private var isExternal: Bool { editor.draft.signIn == .externalOAuth }

    var body: some View {
        FormRow(label: "Client ID:") {
            TextField(isExternal ? "" : "Snowflake’s built-in client for local applications", text: editor.oauth(\.clientID))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel("Client ID")
        }
        FormRow(label: "Client secret:") {
            SecureField("Only when the client has one", text: $editor.draft.clientSecret).textFieldStyle(.roundedBorder).frame(width: 352)
                .accessibilityLabel("Client secret")
        }
        if isExternal {
            FormRow(label: "Authorization URL:") {
                TextField("https://login.example.com/oauth2/authorize", text: editor.oauth(\.authorizationURL))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                    .accessibilityLabel("Authorization URL")
            }
            FormRow(label: "Token URL:") {
                TextField("https://login.example.com/oauth2/token", text: editor.oauth(\.tokenURL))
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                    .accessibilityLabel("Token URL")
            }
        }
        FormRow(label: "Scope:") {
            TextField(isExternal ? "session:role-any" : "session:role:<the role> refresh_token", text: editor.oauth(\.scope))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel("Scope")
        }
        FormRow(label: "Redirect URI:") {
            TextField("http://127.0.0.1 on a port PuggleDB picks", text: editor.oauth(\.redirectURI))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 352)
                .accessibilityLabel("Redirect URI")
        }
        Note(text: isExternal
             ? "Your identity provider’s OAuth client for Snowflake, and its endpoints. PuggleDB opens your browser to sign in there, and keeps the refresh token it gives in your keychain."
             : "Leave the client ID empty for Snowflake’s built-in client for local applications (SNOWFLAKE$LOCAL_APPLICATION), or type a security integration’s "
                + "client ID and secret. PuggleDB opens your browser to sign in to Snowflake, and keeps the refresh token Snowflake gives in your keychain. "
                + "Leave the redirect URI empty unless the client is registered with one.")
    }
}

// MARK: - Session

struct SnowflakeSessionTab: View {
    @Bindable var editor: SnowflakeConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            row("Role:", \.role, placeholder: "The user’s default")
            row("Warehouse:", \.warehouse, placeholder: "The user’s default")
            Note(text: "The warehouse runs statements, and uses credits while it runs. Browsing the explorer reads with SHOW and DESCRIBE, which need none; "
                 + "PuggleDB never starts a warehouse on its own. Each window’s toolbar changes the warehouse, the role, the database and the schema.")
            row("Database:", \.database, placeholder: "The user’s default")
            row("Schema:", \.schema, placeholder: "The user’s default")
            Note(text: "What every session starts with: the explorer’s, and each console’s own. Leave a field empty for the user’s default.")
        }
        .padding(.top, 4)
    }

    private func row(_ label: String, _ keyPath: WritableKeyPath<SnowflakeProfile, String>, placeholder: String) -> some View {
        FormRow(label: label) {
            TextField(placeholder, text: Binding(get: { editor.draft.profile[keyPath: keyPath] }, set: { editor.draft.profile[keyPath: keyPath] = $0 }))
                .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 270)
                .accessibilityLabel(String(label.dropLast()))
        }
    }
}

// MARK: - Advanced

struct SnowflakeAdvancedTab: View {
    @Bindable var editor: SnowflakeConnectionEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Query tag:") {
                TextField("None", text: $editor.draft.profile.queryTag)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 270)
                    .accessibilityLabel("Query tag")
            }
            Note(text: "Every statement carries it (QUERY_TAG), so the account’s query history can tell PuggleDB’s apart.")
            FormRow(label: "Sign-in timeout (s):") {
                TextField(String(SnowflakeProfile.defaultLoginTimeoutSeconds), text: editor.loginTimeout)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 70)
                    .accessibilityLabel("Sign-in timeout in seconds")
            }
            Note(text: "How long a sign-in may take, besides the time you take to approve it or finish in the browser.")
            FormRow(label: "") {
                Toggle("Keep sessions signed in", isOn: $editor.draft.profile.keepsSessionAlive).toggleStyle(.checkbox)
            }
            Note(text: "Sessions stay signed in while a window sits idle (CLIENT_SESSION_KEEP_ALIVE), so it doesn’t sign in again. This wakes no warehouse.")
            FormRow(label: "") {
                Toggle("Read-only", isOn: $editor.draft.profile.isReadOnly).toggleStyle(.checkbox)
            }
            Note(text: "PuggleDB won’t change anything on this connection: statements that write are refused before they’re sent, and editing is off. "
                 + "The role’s own privileges aren’t changed.")
        }
        .padding(.top, 4)
    }
}
