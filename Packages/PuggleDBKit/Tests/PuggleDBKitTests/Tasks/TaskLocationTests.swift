import Foundation
import Testing
@testable import PuggleDBKit

/// Locations of temporary files and folders: kept by bookmarks, found again after a move, and gone with a sentence
/// that says what to do.
@Suite("Task locations")
struct TaskLocationTests {
    /// The URL `withAccess` hands over, with symbolic links resolved (the temporary folder is reached through one).
    private func reached(_ location: TaskLocation) async throws -> String {
        try await location.withAccess { real($0) }
    }

    /// The path with its folder's symbolic links resolved, for an item that may not be there yet too.
    private func real(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }

    @Test("A folder and a file are kept and reached again, with access for as long as the body runs")
    func folderAndFile() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("customers.csv")
        try Data("a,b\n".utf8).write(to: file)

        let folderLocation = try TaskTest.location(folder, isFolder: true)
        #expect(folderLocation.path == folder.path && folderLocation.isFolder && folderLocation.fileName == nil)
        #expect(folderLocation.name == folder.lastPathComponent)
        #expect(try await reached(folderLocation) == real(folder))

        let fileLocation = try TaskTest.location(file)
        #expect(fileLocation.fileName == nil && fileLocation.name == "customers.csv")
        #expect(try await reached(fileLocation) == real(file))
        let contents = try await fileLocation.withAccess { try String(contentsOf: $0, encoding: .utf8) }
        #expect(contents == "a,b\n")
    }

    @Test("A moved file is found where it went: catches a task that loses its file to a rename")
    func movedFile() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("customers.csv")
        try Data("a\n".utf8).write(to: file)
        let location = try TaskTest.location(file)
        let inner = folder.appendingPathComponent("Imported", isDirectory: true)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let moved = inner.appendingPathComponent("customers 2026.csv")
        try FileManager.default.moveItem(at: file, to: moved)
        #expect(try await reached(location) == real(moved))
    }

    @Test("A deleted file or folder is a sentence saying to choose it again: catches a raw system error in the run history")
    func gone() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("customers.csv")
        try Data("a\n".utf8).write(to: file)
        let exports = folder.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let fileLocation = try TaskTest.location(file)
        let folderLocation = try TaskTest.location(exports, isFolder: true)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.removeItem(at: exports)

        await #expect(throws: TransferError("The file “customers.csv” can’t be found. Choose it again in the task.")) {
            try await fileLocation.withAccess { _ in true }
        }
        await #expect(throws: TransferError("The folder “Exports” can’t be found. Choose it again in the task.")) {
            try await folderLocation.withAccess { _ in true }
        }
    }

    @Test("A file found only in a Trash counts as deleted: catches an import reading what the person threw away")
    func trashed() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("customers.csv")
        try Data("a\n".utf8).write(to: file)
        let location = try TaskTest.location(file)
        // A Trash of its own, so the person's isn't touched.
        let trash = folder.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: file, to: trash.appendingPathComponent("customers.csv"))
        await #expect(throws: TransferError("The file “customers.csv” can’t be found. Choose it again in the task.")) {
            try await location.withAccess { _ in true }
        }
    }

    @Test("A file that isn't there yet is kept by its folder and name, and found after the folder moves")
    func newFile() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let exports = folder.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let location = try TaskTest.location(exports.appendingPathComponent("orders.json"))
        #expect(location.fileName == "orders.json" && location.name == "orders.json" && !location.isFolder)
        #expect(try await reached(location) == real(exports) + "/orders.json")

        let renamed = folder.appendingPathComponent("Old Exports", isDirectory: true)
        try FileManager.default.moveItem(at: exports, to: renamed)
        #expect(try await reached(location) == real(renamed) + "/orders.json")

        try FileManager.default.removeItem(at: renamed)
        await #expect(throws: TransferError("The folder “Exports” can’t be found. Choose it again in the task.")) {
            try await location.withAccess { _ in true }
        }
    }

    @Test("An export's file kept by its folder still runs after the file is deleted: catches an export that can't write its file again")
    func fileKeptByFolder() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.json")
        try Data("[]".utf8).write(to: file)
        let byFolder = try TaskTest.location(file, bookmarksFolder: true)
        let byFile = try TaskTest.location(file)
        #expect(byFolder.fileName == "orders.json" && byFile.fileName == nil)
        try FileManager.default.removeItem(at: file)
        #expect(try await reached(byFolder) == real(file))
        await #expect(throws: TransferError("The file “orders.json” can’t be found. Choose it again in the task.")) {
            try await byFile.withAccess { _ in true }
        }
    }

    @Test("A location is refused for what isn't there or isn't what was asked for")
    func refused() throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("orders.json")
        try Data("[]".utf8).write(to: file)
        #expect(throws: TransferError("The folder “Missing” can’t be found.")) {
            try TaskLocation(url: folder.appendingPathComponent("Missing", isDirectory: true), isFolder: true)
        }
        #expect(throws: TransferError("The folder “Missing” can’t be found.")) {
            try TaskLocation(url: folder.appendingPathComponent("Missing/orders.json"), isFolder: false)
        }
        #expect(throws: TransferError("“orders.json” is a file, not a folder.")) {
            try TaskLocation(url: file, isFolder: true)
        }
        #expect(throws: TransferError("“\(folder.lastPathComponent)” is a folder, not a file.")) {
            try TaskLocation(url: folder, isFolder: false)
        }
    }

    @Test("A location read back from JSON reaches the same item")
    func coding() async throws {
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let location = try TaskTest.location(folder.appendingPathComponent("orders.json"))
        let decoded = try JSONDecoder().decode(TaskLocation.self, from: JSONEncoder().encode(location))
        #expect(decoded == location)
        #expect(try await reached(decoded) == real(folder) + "/orders.json")
    }
}
