import AppKit
import PuggleDBKit

/// The SSH servers' host keys PuggleDB has trusted, kept in `KnownHosts.json` in its folder. A server seen before must
/// show the same key; a new one, or one whose key changed, is shown to the person to decide.
final class KnownHosts: SSHHostKeyVerifier, @unchecked Sendable {
    static let shared = KnownHosts()

    // Unchecked: every access to `keys` goes through `lock`.
    private let lock = NSLock()
    private var keys: [String: SSHHostKey]
    private let fileURL: URL?

    init(fileURL: URL? = KnownHosts.defaultFileURL()) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL), let stored = try? JSONDecoder().decode([String: SSHHostKey].self, from: data) {
            keys = stored
        } else {
            keys = [:]
        }
    }

    static func defaultFileURL() -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return support.appendingPathComponent("PuggleDB", isDirectory: true).appendingPathComponent("KnownHosts.json")
    }

    private static func name(_ host: String, _ port: Int) -> String {
        port == SSHSettings.defaultPort ? host.lowercased() : "[\(host.lowercased())]:\(port)"
    }

    func verify(_ key: SSHHostKey, host: String, port: Int) async -> Bool {
        let name = Self.name(host, port)
        let known = lock.withLock { keys[name] }
        // The key itself, not the algorithm it signed with: an RSA key can sign with rsa-sha2-512 one time and
        // rsa-sha2-256 the next.
        if let known, known.data == key.data { return true }
        let prompt = await HostKeyPrompt(key: key, known: known, host: host, port: port)
        // A connection that stops waiting (Test Connection cancelled) takes its question away.
        let trusted = await withTaskCancellationHandler {
            await prompt.answer()
        } onCancel: {
            Task { @MainActor in prompt.dismiss() }
        }
        guard trusted, !Task.isCancelled else { return false }
        remember(key, for: name)
        return true
    }

    /// Forgets every host's key (Settings), so each is shown again the next time.
    func forgetAll() {
        lock.withLock { keys = [:] }
        save()
    }

    private func remember(_ key: SSHHostKey, for name: String) {
        lock.withLock { keys[name] = key }
        save()
    }

    private func save() {
        guard let fileURL else { return }
        let snapshot = lock.withLock { keys }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: fileURL, options: .atomic) }
    }
}

/// The question about an SSH server's key: a sheet on PuggleDB's main window (on the Connection Manager when it's
/// open), or a dialog when that window isn't showing (a scheduled task's connection).
private final class HostKeyPrompt {
    private let alert = NSAlert()
    private let trustResponse: NSApplication.ModalResponse
    private weak var parent: NSWindow?
    private var isRunningModal = false
    private var isDismissed = false

    init(key: SSHHostKey, known: SSHHostKey?, host: String, port: Int) {
        let place = port == SSHSettings.defaultPort ? host : "\(host) port \(port)"
        if let known {
            alert.alertStyle = .critical
            alert.messageText = "The SSH server \(place) has a different key."
            alert.informativeText = """
                Its key isn’t the one PuggleDB trusted before. The server may have been rebuilt, or someone may be posing as it to read your data. \
                Connect only if its administrator says the key changed.

                Before: \(known.typeDescription) \(known.fingerprint)
                Now: \(key.typeDescription) \(key.fingerprint)
                """
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Trust the New Key").hasDestructiveAction = true
            trustResponse = .alertSecondButtonReturn
        } else {
            alert.messageText = "Connect to the SSH server \(place)?"
            alert.informativeText = """
                PuggleDB hasn’t connected to this server before. Check that its key’s fingerprint is the one you expect, then connect: \
                PuggleDB remembers the key and checks it every time.

                \(key.typeDescription) \(key.fingerprint)
                """
            alert.addButton(withTitle: "Connect")
            alert.addButton(withTitle: "Cancel")
            trustResponse = .alertFirstButtonReturn
        }
    }

    /// Whether the person trusts the key: false when they cancel or the question is taken away.
    func answer() async -> Bool {
        guard !isDismissed else { return false }
        var window = NSApp.windows.first { $0.windowController is MainWindowController }
        while let sheet = window?.attachedSheet { window = sheet }
        if let window, window.isVisible, !window.isMiniaturized {
            parent = window
            let response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
            return response == trustResponse
        }
        if !NSApp.isActive { NSApp.requestUserAttention(.criticalRequest) }
        isRunningModal = true
        defer { isRunningModal = false }
        return alert.runModal() == trustResponse
    }

    /// Takes the question away, as a cancel.
    func dismiss() {
        isDismissed = true
        if let parent, alert.window.sheetParent === parent {
            parent.endSheet(alert.window, returnCode: .cancel)
        } else if isRunningModal {
            NSApp.abortModal()
        }
    }
}

/// Signs people in with their deployment's identity provider, for OpenID Connect: asks first, then opens the browser.
struct BrowserSignIn: OIDCSignIn {
    func open(_ url: URL) async {
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
    }

    func confirm(_ provider: OIDCProviderInfo, connectionName: String) async -> Bool {
        await MainActor.run { () -> Task<Bool, Never> in
            Task { @MainActor in
                let alert = NSAlert()
                alert.messageText = "Sign in to “\(connectionName)” in your browser?"
                let client = provider.clientID.map { "\nClient ID: \($0)" } ?? ""
                alert.informativeText = "The server asks you to sign in with its identity provider. PuggleDB opens your browser to the provider’s sign-in page, and comes back here once you’ve signed in.\n\nProvider: \(provider.issuer.absoluteString)\(client)"
                alert.addButton(withTitle: "Open the Browser")
                alert.addButton(withTitle: "Cancel")
                return alert.runModal() == .alertFirstButtonReturn
            }
        }.value
    }
}
