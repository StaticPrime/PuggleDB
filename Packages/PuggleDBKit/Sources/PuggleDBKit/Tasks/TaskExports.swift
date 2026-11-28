import Foundation

/// An export task made into its job: what it reads, and where this run writes.
enum TaskExports {
    /// The source as an export reads it. A query is the query bar's text as a query with no time limit, so an export
    /// is never cut short; an aggregation keeps its own options, its time limit too (none unless it set one).
    static func source(_ source: ExportTask.Source) throws -> ExportSource {
        switch source {
        case .collection(let namespace):
            return .collection(namespace)
        case .query(let namespace, let text):
            switch text.querySpec(base: QuerySpec(maxTimeMS: 0)) {
            case .success(let spec):
                return .query(namespace, spec)
            case .failure(let error):
                throw TransferError("The task’s query can’t be read. " + (error.fields.first?.summary ?? ""))
            }
        case .aggregation(let namespace, let aggregation):
            do {
                return .aggregation(namespace, pipeline: try aggregation.pipeline(), options: aggregation.options)
            } catch {
                let number = (aggregation.stages.firstIndex { $0.id == error.stageID } ?? 0) + 1
                // A syntax error's message has no final period (it may end with a quoted one); the others are sentences.
                let message = error.utf16Offset == nil && error.message.hasSuffix(".") ? error.message : error.message + "."
                throw TransferError("Stage \(number) of the task’s aggregation can’t be read: \(message)")
            }
        case .collections(let namespaces):
            return .collections(namespaces)
        }
    }

    /// Where a run writes: the location itself, or with dated names, a name of its own beside it.
    struct Destination {
        var destination: ExportDestination
        /// For a folder of JSON or CSV files: what each file's name gets before its extension.
        var fileNameSuffix = ""
    }

    /// With `datesFileNames`, each run writes files of its own, their names ending with `stamp`: the file
    /// ("orders 2026-11-28 03.00.json"), each file in the folder, or for a dump, a folder of its own in the folder
    /// ("shop 2026-11-28 03.00"), since the dump's files must keep their collections' names to be restored. A name
    /// already taken (a run in the same minute) gets " 2", " 3"… after the date, so no run replaces another's.
    static func destination(_ task: ExportTask, at url: URL, stamp: String) -> Destination {
        guard task.datesFileNames else { return Destination(destination: task.destination.isFolder ? .folder(url) : .file(url)) }
        let manager = FileManager.default
        guard task.destination.isFolder else {
            let folder = url.deletingLastPathComponent()
            let base = url.deletingPathExtension().lastPathComponent
            let pathExtension = url.pathExtension.isEmpty ? task.format.fileExtension : url.pathExtension
            let name = unused { base + " " + stamp + $0 + "." + pathExtension } taken: { manager.fileExists(atPath: folder.appendingPathComponent($0).path) }
            return Destination(destination: .file(folder.appendingPathComponent(name, isDirectory: false)))
        }
        if case .bsonDump = task.format {
            let base = dumpName(task.source)
            let name = unused { base + " " + stamp + $0 } taken: { manager.fileExists(atPath: url.appendingPathComponent($0).path) }
            return Destination(destination: .folder(url.appendingPathComponent(name, isDirectory: true)))
        }
        let names = (try? manager.contentsOfDirectory(atPath: url.path)) ?? []
        let ending = "." + task.format.fileExtension
        let suffix = unused { " " + stamp + $0 } taken: { suffix in names.contains { $0.hasSuffix(suffix + ending) } }
        return Destination(destination: .folder(url), fileNameSuffix: suffix)
    }

    /// "2026-11-28 03.00": the run's start in the calendar's time zone, with no character a file name can't hold.
    static func stamp(_ date: Date, calendar: Calendar) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d-%02d-%02d %02d.%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0)
    }

    /// A dated dump's folder is named for its database, or "dump" when it holds several.
    private static func dumpName(_ source: ExportTask.Source) -> String {
        let databases: Set<String> = switch source {
        case .collection(let namespace), .query(let namespace, _), .aggregation(let namespace, _): [namespace.database]
        case .collections(let namespaces): Set(namespaces.map(\.database))
        }
        guard databases.count == 1, let database = databases.first, !database.isEmpty else { return "dump" }
        return TransferFileNames.plainName(database)
    }

    /// The first name `make` gives that isn't `taken`: with "", then " 2", " 3"…
    private static func unused(_ make: (String) -> String, taken: (String) -> Bool) -> String {
        var number = 1
        while true {
            let name = make(number == 1 ? "" : " \(number)")
            if !taken(name) || number >= 1000 { return name }
            number += 1
        }
    }
}
