import AppKit
import PuggleDBKit

/// What a DynamoDB window asks before it closes, and before one of its connections disconnects: the tabs with something
/// to lose (`DynamoDBTabModel.pendingWork`: an item's edits not saved, a transaction not sent, a console's script not
/// saved) are named in one question. Closing or disconnecting anyway lets them go (`discardPendingWork`). The class's
/// overrides of `asksBeforeClosing` and `askBeforeDisconnecting` call these.
extension DynamoDBWindowController {
    /// Whether the window may close now: yes when no tab has something to lose; otherwise it asks, and closes the window
    /// itself if the answer is Close.
    func closesWithPendingWork(_ sender: NSWindow) -> Bool {
        let pending = workspace.tabsWithPendingWork()
        guard !pending.isEmpty else { return true }
        #if DEBUG
        if DebugLaunchOptions.isAutomated && !DynamoDBWorkspaceModel.asksInAutomatedRuns {
            for tab in pending { tab.model.discardPendingWork() }
            return true
        }
        #endif
        let alert = Self.pendingWorkAlert(pending, title: pending.count == 1 ? "Close the window with “\(pending[0].title)” not saved?"
                                              : "Close the window with \(pending.count) tabs not saved?",
                                          action: "Close", losing: "when the window closes")
        alert.beginSheetModal(for: sender) { response in
            guard response == .alertFirstButtonReturn else { return }
            for tab in pending { tab.model.discardPendingWork() }
            sender.performClose(nil)
        }
        return false
    }

    /// Disconnects at once when none of the connection's tabs has something to lose; otherwise asks first.
    func disconnectsWithPendingWork(_ id: ConnectionProfile.ID, then disconnect: @escaping () -> Void) {
        guard let connection = workspace.connection(id) else { return disconnect() }
        let pending = workspace.tabsWithPendingWork(on: connection)
        guard !pending.isEmpty, let window = presentingWindow else { return disconnect() }
        #if DEBUG
        if DebugLaunchOptions.isAutomated && !DynamoDBWorkspaceModel.asksInAutomatedRuns {
            for tab in pending { tab.model.discardPendingWork() }
            return disconnect()
        }
        #endif
        let alert = Self.pendingWorkAlert(pending, title: "Disconnect “\(connection.name)” with \(pending.count == 1 ? "a tab" : "\(pending.count) tabs") not saved?",
                                          action: "Disconnect", losing: "when it disconnects")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            for tab in pending { tab.model.discardPendingWork() }
            disconnect()
        }
    }

    /// One question about the tabs with something to lose: each tab and what it has, then `action` and Cancel.
    static func pendingWorkAlert(_ tabs: [DynamoDBTab], title: String, action: String, losing when: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        let lines = tabs.prefix(6).compactMap { tab in tab.model.pendingWork.map { "“\(tab.title)” has \($0)." } }
        let more = tabs.count > 6 ? ["And \(tabs.count - 6) more."] : []
        alert.informativeText = (lines + more + ["They’re lost \(when)."]).joined(separator: "\n")
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancel")
        return alert
    }
}
