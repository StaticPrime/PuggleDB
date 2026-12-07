import AppKit
import PuggleDBKit

/// Where Upload Files… and Download… work: a stage's folder, and the files chosen in it.
///
/// From the stage browser it's the folder it shows and the rows selected there (folders among them, whose files go
/// along); from the explorer's row of a stage, the stage's top with nothing chosen.
struct SnowflakeStageFileTarget {
    /// The connection the stage is on.
    let connection: RelationalOpenConnection
    /// The folder: its stage and path (`SnowflakeStageLocation.sql` is how PUT and GET name it).
    let folder: SnowflakeStageLocation
    /// The files chosen in it; empty for the whole folder.
    let files: [SnowflakeStageFile]
    /// The folders chosen in it (their paths, ending with "/").
    let folders: [String]
    /// The stage browser showing the folder, to read it again once files are uploaded; nil from the explorer.
    weak var browser: SnowflakeStageBrowserModel?

    /// Nothing is chosen: the whole folder.
    var isWholeFolder: Bool { files.isEmpty && folders.isEmpty }
}

/// Uploading files to a stage and downloading them (PUT and GET), which the area that sends files adds by making the
/// Snowflake window conform (SnowflakeFileTransferCommands.swift). Upload Files… and Download… are wherever the stage
/// commands are: the Tools menu, the explorer's menu for a stage, and the stage browser's menus (with files dropped on
/// the browser); a window that didn't conform would keep them disabled.
@MainActor
protocol SnowflakeStageFileTransferring: AnyObject {
    /// Upload Files…: files from this Mac into `target.folder`: `files` when they were dropped on the browser, or nil
    /// to choose them.
    func uploadFiles(_ files: [URL]?, to target: SnowflakeStageFileTarget)

    /// Download…: `target.files` and the files in `target.folders` (or, with nothing chosen, everything in
    /// `target.folder`) to a folder on this Mac.
    func downloadFiles(_ target: SnowflakeStageFileTarget)
}
