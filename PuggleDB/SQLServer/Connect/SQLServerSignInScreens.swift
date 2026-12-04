import AppKit
import PuggleDBKit
import SwiftUI

/// The screens a Microsoft Entra ID sign-in shows while a SQL Server connection connects, through the client's
/// `SQLServerSignInHooks` (see `SQLServerEntraSignIn`): the question before PuggleDB opens Microsoft's sign-in page in
/// the browser, with the directory (tenant) and the application (client) the sign-in is for; and the device code sheet,
/// which shows the code with Copy Code and Open Page while the sign-in waits, and closes itself once nothing is
/// connecting any more.
///
/// Each shows as a sheet over the window in front (over its topmost sheet, such as Test Connection's), or in a window
/// of its own when PuggleDB has none.
enum SQLServerSignInScreens {
    /// Opens a page in the browser. Self-tests replace it, so that they never open one.
    static var openURL: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// Whether a sign-in may still be waiting: a connection editor is testing a connection, or a SQL Server window is
    /// connecting one. The device code sheet closes itself once it isn't. Self-tests replace it.
    static var isSigningIn: @MainActor () -> Bool = { testsRunning > 0 || windowsAreConnecting() }
    /// How many connection editors are testing a connection now.
    static var testsRunning = 0

    /// The question showing now, if one is.
    private(set) static var question: SQLServerBrowserQuestion?
    /// The device code sheet showing now, if one is.
    private(set) static var deviceCode: SQLServerDeviceCodeModel?
    /// Sign-ins waiting to ask until the question showing is answered.
    private static var waitingQuestions: [CheckedContinuation<Void, Never>] = []
    private static var deviceCodeWindow: NSWindow?

    // MARK: The browser

    /// Asks before Microsoft's sign-in page opens in the browser, showing where it is, the directory (tenant), PuggleDB's
    /// application (client) ID, the account and the resource; true when the person chooses Open Browser. One question
    /// shows at a time: another sign-in's waits for this one's answer. It shows over `window`, else over the window in
    /// front as it is when the question shows.
    static func askToOpen(_ url: URL, over window: NSWindow? = nil) async -> Bool {
        while question != nil {
            await withCheckedContinuation { waitingQuestions.append($0) }
        }
        let model = SQLServerBrowserQuestion(request: SQLServerEntraSignInRequest(url: url))
        question = model
        var panel: NSWindow?
        let opens = await withCheckedContinuation { continuation in
            model.decided = { continuation.resume(returning: $0) }
            panel = present(SQLServerBrowserQuestionView(model: model), title: "Sign In with Microsoft Entra ID",
                            over: window ?? DatabaseWindowController.frontmost?.presentingWindow)
        }
        if let panel { dismiss(panel) }
        question = nil
        if !waitingQuestions.isEmpty { waitingQuestions.removeFirst().resume() }
        return opens
    }

    // MARK: The device code

    /// Shows a device code sign-in's code while the sign-in waits, with Microsoft Entra ID's own instructions, and returns
    /// at once. It replaces a code still showing, and closes itself once nothing is signing in (`isSigningIn`), or after
    /// 20 minutes, when the code has long expired. It shows over `window`, else over the window in front.
    static func showDeviceCode(message: String, url: URL, code: String, over window: NSWindow? = nil) {
        closeDeviceCode()
        let model = SQLServerDeviceCodeModel(message: message, url: url, code: code)
        model.close = { closeDeviceCode() }
        deviceCode = model
        deviceCodeWindow = present(SQLServerDeviceCodeView(model: model), title: "Sign In with a Code", over: window ?? DatabaseWindowController.frontmost?.presentingWindow)
        model.watch = Task { @MainActor [weak model] in
            let started = Date()
            var quietChecks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let model, deviceCode === model else { return }
                quietChecks = isSigningIn() ? 0 : quietChecks + 1
                if quietChecks >= 2 || Date().timeIntervalSince(started) > 20 * 60 {
                    closeDeviceCode()
                    return
                }
            }
        }
    }

    /// Closes the device code sheet, if one is showing.
    static func closeDeviceCode() {
        deviceCode?.watch?.cancel()
        deviceCode = nil
        if let deviceCodeWindow { dismiss(deviceCodeWindow) }
        deviceCodeWindow = nil
    }

    // MARK: Showing

    /// Shows a view as a sheet over a window, or in a window of its own without one, titled `title` (what VoiceOver calls
    /// the sheet, and what a window of its own shows in its title bar), and returns its window. PuggleDB asks for
    /// attention when it isn't in front, since a sign-in is waiting.
    static func present(_ view: some View, title: String, over window: NSWindow?) -> NSWindow {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = .preferredContentSize
        let panel = NSWindow(contentViewController: host)
        panel.title = title
        panel.styleMask = [.titled]
        if let window {
            window.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        return panel
    }

    static func dismiss(_ panel: NSWindow) {
        if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.close() }
    }

    /// Whether a SQL Server window is connecting one of its connections.
    private static func windowsAreConnecting() -> Bool {
        guard let app = (NSApp.delegate as? AppDelegate)?.app else { return false }
        return app.sqlServerWindows.contains { window in
            window.workspace.connections.contains { if case .connecting = $0.state { true } else { false } }
        }
    }
}

// MARK: - The browser question

/// What the question before a browser sign-in shows, read from the sign-in page's address: Microsoft's site, the
/// directory (tenant), PuggleDB's application (client) ID, the account the sign-in starts with, and the resource it's
/// for.
nonisolated struct SQLServerEntraSignInRequest: Equatable, Sendable {
    /// The sign-in page's site ("login.microsoftonline.com").
    var site: String
    /// The directory, as the address names it: a tenant ID, a domain, or `organizations`, `common` or `consumers`.
    var tenant: String
    var clientID: String?
    /// The account the sign-in starts with (`login_hint`).
    var account: String?
    /// The resource the sign-in is for, from its scope ("https://database.windows.net/").
    var resource: String?

    init(url: URL) {
        site = url.host ?? url.absoluteString
        tenant = url.path.split(separator: "/").first.map(String.init) ?? ""
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ name: String) -> String? {
            let value = items.first { $0.name == name }?.value?.trimmingCharacters(in: .whitespaces) ?? ""
            return value.isEmpty ? nil : value
        }
        clientID = item("client_id")
        account = item("login_hint")
        resource = item("scope").flatMap { scope in
            scope.split(separator: " ").map(String.init).first { $0.lowercased().hasPrefix("https://") }.map { scope in
                var resource = scope
                if resource.hasSuffix("/.default") { resource.removeLast("/.default".count) }
                if !resource.hasSuffix("/") { resource += "/" }
                return resource
            }
        }
    }

    /// The directory as the question names it: "Any work or school account", or the tenant as given.
    var tenantDescription: String {
        switch tenant.lowercased() {
        case "organizations": "Any work or school account"
        case "common": "Any work, school or personal account"
        case "consumers": "Personal accounts only"
        case "": "Not given"
        default: tenant
        }
    }

    /// The resource as the question names it: "Azure SQL Database (https://database.windows.net/)".
    var resourceDescription: String? {
        guard let resource else { return nil }
        let lowered = resource.lowercased()
        let isAzureSQL = ["//database.windows.net", "database.usgovcloudapi.net", "database.chinacloudapi.cn"].contains { lowered.contains($0) }
        return isAzureSQL ? "Azure SQL Database (\(resource))" : resource
    }
}

/// The browser question while it shows: the request, and the person's answer once given.
@Observable
final class SQLServerBrowserQuestion {
    let request: SQLServerEntraSignInRequest
    /// True for Open Browser, false for Cancel; nil until answered.
    private(set) var decision: Bool?
    /// Hears the answer, once.
    @ObservationIgnored var decided: ((Bool) -> Void)?

    init(request: SQLServerEntraSignInRequest) {
        self.request = request
    }

    /// Answers the question (only the first answer counts).
    func decide(_ opens: Bool) {
        guard decision == nil else { return }
        decision = opens
        decided?(opens)
        decided = nil
    }
}

/// The question before Microsoft's sign-in page opens in the browser: where it is, the directory and application the
/// sign-in is for, the account and the resource; Cancel or Open Browser.
struct SQLServerBrowserQuestionView: View {
    let model: SQLServerBrowserQuestion

    var body: some View {
        let request = model.request
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sign in with Microsoft Entra ID?").font(.db(14, .bold))
                    Text("PuggleDB opens Microsoft’s sign-in page in your browser, where you sign in. The connection goes on once you have.")
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            SQLServerSignInFacts(rows: [
                ("Sign-in page:", request.site),
                ("Directory (tenant):", request.tenantDescription),
                ("Application (client) ID:", request.clientID ?? "Not given"),
            ] + (request.account.map { [("Account:", $0)] } ?? []) + (request.resourceDescription.map { [("For:", $0)] } ?? []))
            HStack {
                Spacer()
                Button("Cancel") { model.decide(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Open Browser") { model.decide(true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
    }
}

/// A sign-in's facts, a label and a value a row, in a box.
private struct SQLServerSignInFacts: View {
    let rows: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(row.0).font(.db(11.5)).foregroundStyle(Theme.textSecondary).frame(width: 150, alignment: .trailing)
                    Text(row.1).font(.code(11.5)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
    }
}

// MARK: - The device code

/// A device code sign-in while it waits: the code, the page to enter it on, Microsoft Entra ID's instructions, and
/// whether the code was copied.
@Observable
final class SQLServerDeviceCodeModel {
    /// Microsoft Entra ID's own instructions.
    let message: String
    /// The page to enter the code on.
    let url: URL
    let code: String
    private(set) var copied = false
    /// Closes the sheet.
    @ObservationIgnored var close: () -> Void = {}
    /// Watches for the sign-in to end, to close the sheet.
    @ObservationIgnored var watch: Task<Void, Never>?

    init(message: String, url: URL, code: String) {
        self.message = message
        self.url = url
        self.code = code
    }

    /// The page as the sheet names it: "microsoft.com/devicelogin".
    var pageName: String {
        var name = (url.host ?? url.absoluteString) + (url.path == "/" ? "" : url.path)
        if name.hasPrefix("www.") { name.removeFirst(4) }
        return name
    }

    /// Copy Code: the code on the clipboard (`pasteboard`; the self-test gives one of its own).
    func copyCode(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(code, forType: .string)
        copied = true
    }

    /// Opens the page in the browser (the sign-in the person started).
    func openPage() {
        _ = SQLServerSignInScreens.openURL(url)
    }
}

/// The device code sheet: the code, big enough to read across a room, with Copy Code, Open Page and Close, and a note
/// that the connection goes on by itself once the person has signed in.
struct SQLServerDeviceCodeView: View {
    @Bindable var model: SQLServerDeviceCodeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sign in with a code").font(.db(14, .bold))
                    Text("Open \(model.pageName) on this Mac or on another device, such as your phone, enter this code, and sign in. The connection goes on by itself once you have.")
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(model.code)
                .font(.code(28, .semibold))
                .kerning(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
                .accessibilityLabel("The code is \(model.code.map(String.init).joined(separator: " "))")
            if !model.message.isEmpty {
                Text(model.message)
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Waiting for you to sign in…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button(model.copied ? "Copied" : "Copy Code") { model.copyCode() }
                    .help("Copy the code, to paste it on the sign-in page")
                Button("Open Page") { model.openPage() }
                    .keyboardShortcut(.defaultAction)
                    .help("Open \(model.pageName) in your browser")
                Button("Close") { model.close() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close this; the sign-in still waits for the code until it expires")
            }
        }
        .padding(20)
        .frame(width: 600)
    }
}
