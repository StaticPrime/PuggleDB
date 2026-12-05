import Foundation

/// A temporary folder of a test's own for SQLite's tests, with real files in it; `remove()` takes it away with everything
/// in it.
struct SQLiteTestFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBSQLiteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// A file's place in the folder (the file isn't made).
    func file(_ name: String) -> URL {
        url.appendingPathComponent(name, isDirectory: false)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
