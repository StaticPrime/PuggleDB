import AppKit
import PuggleDBKit

/// The Files area of a Snowflake window: Upload Files… and Download… for a stage's files (the Stages area offers them in
/// the Tools menu, the explorer's menu for a stage and the stage browser), and the panels a console's PUT and GET ask
/// with (`SnowflakeFilePanelAccess`). Files come only from an open panel or a drop, and downloads go only into a folder
/// chosen in a panel.
extension SnowflakeWindowController: SnowflakeStageFileTransferring {
    /// Upload Files…: `files` dropped on the stage browser, or files chosen in a panel, into `target.folder`.
    func uploadFiles(_ files: [URL]?, to target: SnowflakeStageFileTarget) {
        guard Self.isWritable(target.connection) else { return }
        if let files {
            SnowflakeFileTransferSheet.showUpload(files, to: target, over: presentingWindow)
            return
        }
        Task {
            guard let chosen = await SnowflakeFilePanels.chooseUploads(into: target.folder, over: presentingWindow), !chosen.isEmpty else { return }
            SnowflakeFileTransferSheet.showUpload(chosen, to: target, over: presentingWindow)
        }
    }

    /// Download…: what `target` chose (or all of its folder) into a folder chosen in a panel.
    func downloadFiles(_ target: SnowflakeStageFileTarget) {
        guard target.connection.session != nil else { return }
        Task {
            let what = SnowflakeFileTransferSheet.downloadDescription(target)
            guard let folder = await SnowflakeFilePanels.chooseDownloadFolder(for: what, over: presentingWindow) else { return }
            SnowflakeFileTransferSheet.showDownload(target, into: folder, over: presentingWindow)
        }
    }
}
