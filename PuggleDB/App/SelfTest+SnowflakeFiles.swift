#if DEBUG
import AppKit
import PuggleDBKit

/// sf-files' Snowflake checks, in the Snowflake window against the made-up account (its PUT and GET answers in
/// `SampleSnowflake+Files`): Upload Files… with files dropped on the stage browser (a folder's files in folders of its
/// name) and with files chosen in a panel, a file the stage has skipped, Download… of chosen files and folders into a
/// folder chosen in a panel, Operations' reports, the browser read again after an upload, and the panels a console's PUT
/// and GET ask with. The panels answer from `SnowflakeFilePanels.testAnswer`. Check names start "snowflake files".
extension SelfTest {
    static func checkSnowflakeFiles(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SelfTest-SnowflakeFiles-\(UUID().uuidString)")
        defer {
            SnowflakeFilePanels.testAnswer = nil
            try? FileManager.default.removeItem(at: folder)
        }
        let orders = folder.appendingPathComponent("orders.csv")
        let photos = folder.appendingPathComponent("photos")
        let downloads = folder.appendingPathComponent("downloads")
        do {
            try FileManager.default.createDirectory(at: photos.appendingPathComponent("2024"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
            try Data(repeating: 65, count: 300).write(to: orders)
            try Data("{}".utf8).write(to: photos.appendingPathComponent("b.json"))
            try Data("c".utf8).write(to: photos.appendingPathComponent("2024/c.txt"))
            try Data("hidden".utf8).write(to: photos.appendingPathComponent(".DS_Store"))
        } catch {
            check("snowflake files: the self-test’s files are made", false, error.localizedDescription)
            return
        }
        await checkSnowflakeUploads(controller, open: open, orders: orders, photos: photos)
        await checkSnowflakeDownloads(controller, open: open, into: downloads)
        await checkSnowflakeStatementPanels()
    }

    /// The sheet shown after `previous`, once it's there.
    private static func nextFileSheet(after previous: SnowflakeFileTransferState?) async -> SnowflakeFileTransferState? {
        _ = await waitFor(5) { SnowflakeFileTransferSheet.shown != nil && SnowflakeFileTransferSheet.shown !== previous }
        let state = SnowflakeFileTransferSheet.shown
        return state === previous ? nil : state
    }

    /// Waits for a sheet's files to finish moving.
    private static func finish(_ state: SnowflakeFileTransferState) async {
        _ = await waitFor(15) { state.phase != .setup && state.phase != .running }
    }

    private static func checkSnowflakeUploads(_ controller: SnowflakeWindowController, open: RelationalOpenConnection, orders: URL, photos: URL) async {
        let browser = controller.openSnowflakeStageBrowser(.user, folder: "in/", on: open)
        check("snowflake files: the stage browser offers Upload Files… and Download…, which the Files area adds", browser.transfers != nil)

        // Files dropped on the browser: a file, and a folder whose files go in folders of its name.
        SampleSnowflake.recorder.clear()
        let before = SnowflakeFileTransferSheet.shown
        controller.uploadFiles([orders, photos], to: browser.fileTarget([]))
        guard let state = await nextFileSheet(after: before) else {
            check("snowflake files: Upload Files… opens its sheet", false)
            return
        }
        let names = state.uploads.map(\.name)
        let places = state.uploads.map(\.upload.folder.path)
        check("snowflake files: Upload Files… takes a dropped file and a folder’s files, each going in a folder of the folder’s name, hidden files left out",
              state.direction == .upload && names == ["orders.csv", "photos/2024/c.txt", "photos/b.json"] && places == ["in/", "in/photos/2024/", "in/photos/"],
              names.joined(separator: ", ") + " | " + places.joined(separator: ", "))
        check("snowflake files: the sheet shows the PUT it sends for each file, with its options",
              state.statements.first == "PUT 'file://\(orders.path)' @~/in/ PARALLEL = 4 AUTO_COMPRESS = TRUE SOURCE_COMPRESSION = AUTO_DETECT OVERWRITE = FALSE"
                  && state.statements.count == 3,
              state.statements.first ?? "none")
        await state.start()
        await finish(state)
        let puts = SampleSnowflake.recorder.sentSQL.filter { $0.hasPrefix("PUT ") }
        let report = state.operation?.report
        check("snowflake files: Upload Files… sends each file’s PUT, shows each file’s result and where it went, and reports the files in Operations",
              state.phase == .finished && puts == state.statements && state.count(SnowflakeFileResults.uploaded) == 3
                  && state.items.first?.detail == "→ orders.csv.gz, 100 bytes, gzip" && report?.documents == 3 && report?.parts.count == 3
                  && state.headline == "Uploaded 3 files to @~/in/.",
              "\(state.phase) \(puts.count) PUTs, \(state.items.map { $0.status ?? "-" }) \(state.items.first?.detail ?? "") · \(state.headline)")
        let refreshed = await waitFor(5) {
            let sent = SampleSnowflake.recorder.sentSQL
            return (sent.lastIndex { $0.hasPrefix("LIST ") } ?? -1) > (sent.lastIndex { $0.hasPrefix("PUT ") } ?? Int.max)
        }
        check("snowflake files: the stage browser lists its folder again after an upload", refreshed)
        state.closer.close()

        // The same file again, without OVERWRITE: the stage has it, so it's skipped.
        controller.uploadFiles([orders], to: browser.fileTarget([]))
        if let again = await nextFileSheet(after: state) {
            await again.start()
            await finish(again)
            check("snowflake files: a file the stage already has is skipped without OVERWRITE, saying so",
                  again.count(SnowflakeFileResults.skipped) == 1 && again.items.first?.message?.hasPrefix("Skipped: the stage already has") == true
                      && again.operation?.report?.skipped == 1,
                  again.items.first?.message ?? "\(again.phase)")
            again.closer.close()
        } else {
            check("snowflake files: Upload Files… opens again for a file dropped again", false)
        }

        // Files chosen in the panel, which opens for the browser's folder; Cancel opens nothing.
        var asked: [SnowflakeFilePanels.Request] = []
        SnowflakeFilePanels.testAnswer = { request in
            asked.append(request)
            return [orders]
        }
        let last = SnowflakeFileTransferSheet.shown
        controller.uploadFiles(nil, to: browser.fileTarget([]))
        let chosen = await nextFileSheet(after: last)
        check("snowflake files: Upload Files… without dropped files asks for them in a panel for the stage’s folder",
              asked == [.upload(into: "@~/in/")] && chosen?.uploads.map(\.name) == ["orders.csv"], "\(asked)")
        chosen?.closer.close()
        SnowflakeFilePanels.testAnswer = { _ in nil }
        let shown = SnowflakeFileTransferSheet.shown
        controller.uploadFiles(nil, to: browser.fileTarget([]))
        try? await Task.sleep(for: .milliseconds(300))
        check("snowflake files: cancelling the panel uploads nothing", SnowflakeFileTransferSheet.shown === shown)
    }

    private static func checkSnowflakeDownloads(_ controller: SnowflakeWindowController, open: RelationalOpenConnection, into downloads: URL) async {
        var asked: [SnowflakeFilePanels.Request] = []
        SnowflakeFilePanels.testAnswer = { request in
            asked.append(request)
            return [downloads]
        }
        let raw = SnowflakeStageLocation.named(RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "RAW"))
        let file = SnowflakeStageFile(path: "readme.txt", listedName: "raw/readme.txt", size: 120)
        let target = SnowflakeStageFileTarget(connection: open, folder: raw, files: [file], folders: ["2024/"], browser: nil)
        SampleSnowflake.recorder.clear()
        let before = SnowflakeFileTransferSheet.shown
        controller.downloadFiles(target)
        guard let state = await nextFileSheet(after: before) else {
            check("snowflake files: Download… opens its sheet once the folder is chosen", false, "\(asked)")
            return
        }
        await finish(state)
        let gets = SampleSnowflake.recorder.sentSQL.filter { $0.hasPrefix("GET ") }
        let expected = SnowflakeFileStatements.gets(files: [file], folders: ["2024/"], in: raw, into: downloads)
        let names = state.items.map(\.name).sorted()
        check("snowflake files: Download… asks for a folder, then gets a chosen folder whole and chosen files by their names, keeping the folders below the stage’s",
              asked == [.downloadFolder(for: "1 file and 1 folder from @RAW")] && gets == expected && gets.count == 2
                  && gets[0] == "GET @SHOP.PUBLIC.RAW/2024/ 'file://\(downloads.path)/' PARALLEL = 10"
                  && names == ["2024/orders_1.csv", "2024/orders_2.csv", "readme.txt"],
              "\(asked) | \(gets.joined(separator: " | ")) | \(names)")
        check("snowflake files: Download… shows each file downloaded, and Operations’ report has the folder for Show in Finder",
              state.phase == .finished && state.count(SnowflakeFileResults.downloaded) == 3 && state.operation?.report?.output == downloads
                  && state.headline == "Downloaded 3 files into “downloads”.",
              "\(state.phase) · \(state.headline)")
        state.closer.close()
    }

    private static func checkSnowflakeStatementPanels() async {
        var asked: [SnowflakeFilePanels.Request] = []
        let picked = URL(fileURLWithPath: "/tmp/picked.csv")
        SnowflakeFilePanels.testAnswer = { request in
            asked.append(request)
            if case .statementFolder = request { return [URL(fileURLWithPath: "/tmp/", isDirectory: true)] }
            return [picked]
        }
        let access = SnowflakeFilePanelAccess()
        let context = SnowflakeSignInContext(connectionID: SnowflakeProfile.ID(UUID()), connectionName: "Self-Test", account: "PUGGLE-SHOP", user: "PUGGLE")
        let files = try? await access.filesToUpload("/Users/someone/data/*.csv", for: context)
        let folder = try? await access.folderToDownload("/Users/someone/Downloads/", for: context)
        SnowflakeFilePanels.testAnswer = { _ in nil }
        var cancelled = false
        do {
            _ = try await access.filesToUpload("/Users/someone/data/a.csv", for: context)
        } catch is CancellationError {
            cancelled = true
        } catch {}
        check("snowflake files: a console’s PUT and GET ask for files and a folder in panels with the statement’s paths, and Cancel cancels the statement",
              files == [picked] && folder?.path == "/tmp" && cancelled
                  && asked == [.statementFiles(path: "/Users/someone/data/*.csv"), .statementFolder(path: "/Users/someone/Downloads/")],
              "\(asked)")
        check("snowflake files: a statement’s panel opens at the file it names, or the folder of a pattern",
              SnowflakeFilePanels.startingPlace("/Users/someone/data/*.csv")?.path == "/Users/someone/data"
                  && SnowflakeFilePanels.startingPlace("/Users/someone/data/a.csv")?.path == "/Users/someone/data/a.csv"
                  && SnowflakeFilePanels.startingPlace("data/a.csv") == nil)
    }
}
#endif
