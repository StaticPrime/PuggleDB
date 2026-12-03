import PuggleDBKit
import SwiftUI

/// Something a connection string (or a link) set that runs SQL on the server, or has PuggleDB trust it further than it
/// did: shown on the editor's first tab, to keep or remove, before anything is tested, saved or connected with it.
enum MySQLStringCaution: Hashable {
    /// SQL run on every connection.
    case statements
    /// The session's `sql_mode`, which decides what the server checks.
    case sqlMode
    /// A TLS mode that checks less than the one there was.
    case tls(insteadOf: MySQLTLSMode)
    /// PuggleDB's imports may send files from this Mac, which they couldn't.
    case localFiles
    /// A sign-in without TLS may take the server's public key, which it couldn't.
    case publicKey

    /// What settings hold to look at, against those there were before the string.
    static func cautions(in profile: MySQLProfile, since before: MySQLProfile) -> [MySQLStringCaution] {
        func trimmed(_ text: String?) -> String { text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        var cautions: [MySQLStringCaution] = []
        if !trimmed(profile.initStatements).isEmpty, trimmed(profile.initStatements) != trimmed(before.initStatements) { cautions.append(.statements) }
        if !trimmed(profile.sqlMode).isEmpty, trimmed(profile.sqlMode) != trimmed(before.sqlMode) { cautions.append(.sqlMode) }
        if profile.tlsMode < before.tlsMode { cautions.append(.tls(insteadOf: before.tlsMode)) }
        if profile.allowsLocalFiles, !before.allowsLocalFiles { cautions.append(.localFiles) }
        if profile.allowsPublicKeyRetrieval == true, before.allowsPublicKeyRetrieval != true { cautions.append(.publicKey) }
        return cautions
    }

    /// What it is, in a sentence.
    func sentence(in profile: MySQLProfile) -> String {
        switch self {
        case .statements:
            "It runs this SQL on every connection PuggleDB opens:"
        case .sqlMode:
            "It sets sql_mode to “\(Self.visible(profile.sqlMode ?? ""))” on every connection, in place of the server’s."
        case .tls(let before):
            switch profile.tlsMode {
            case .disabled: "It turns TLS off: nothing PuggleDB and the server send each other is encrypted."
            case .preferred: "It uses TLS only when the server offers it, without checking that it’s the real server (Preferred, instead of \(before.displayName))."
            case .required: "It doesn’t check that it’s the real server (Required, instead of \(before.displayName))."
            case .verifyCA: "It doesn’t check that the server’s certificate is for its host name (Verify CA, instead of \(before.displayName))."
            case .verifyIdentity: ""
            }
        case .localFiles:
            "It lets PuggleDB’s imports send files from this Mac to the server (LOAD DATA LOCAL INFILE)."
        case .publicKey:
            "It lets PuggleDB send the password without TLS, encrypted with whichever public key answers: someone able to change the traffic could read it."
        }
    }

    /// Text as it's shown to be looked at: without blank lines, and with the characters that don't show, or turn the text
    /// around, by their codes, so that none of it can be hidden.
    static func visible(_ text: String) -> String {
        var shown = ""
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control where scalar == "\n" || scalar == "\t": shown.unicodeScalars.append(scalar)
            case .control, .format, .lineSeparator, .paragraphSeparator: shown += "⟨U+" + String(format: "%04X", scalar.value) + "⟩"
            default: shown.unicodeScalars.append(scalar)
            }
        }
        return shown.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }.joined(separator: "\n")
    }
}

/// At the top of the editor's first tab, while a connection string (or a link) has set things to look at: each one, the
/// SQL it runs in full, then Keep These Settings and Remove Them, which come after all of it. Until one of them is
/// chosen, nothing is tested, saved or connected (`MySQLConnectionEditorState.validation`).
struct MySQLStringReviewPanel: View {
    @Bindable var editor: MySQLConnectionEditorState

    var body: some View {
        let cautions = editor.draft.stringCautions
        if !cautions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Label("Look at what the connection string sets before you connect", systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12.5, .semibold))
                    .foregroundStyle(Theme.warning)
                ForEach(cautions, id: \.self) { caution in
                    Text(caution.sentence(in: editor.draft.profile))
                        .font(.db(12))
                        .fixedSize(horizontal: false, vertical: true)
                    if caution == .statements {
                        Text(MySQLStringCaution.visible(editor.draft.profile.initStatements))
                            .font(.code(12))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
                            .accessibilityLabel("SQL run on every connection: " + MySQLStringCaution.visible(editor.draft.profile.initStatements))
                    }
                }
                HStack(spacing: 8) {
                    Button("Keep These Settings") { editor.keepStringSettings() }
                        .help("Use what the connection string sets, as shown here")
                    Button("Remove Them") { editor.removeStringSettings() }
                        .help("Leave out what’s shown here, and keep the string’s other settings")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.warning.opacity(0.09)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.warning.opacity(0.5)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("What the connection string sets")
        }
    }
}
