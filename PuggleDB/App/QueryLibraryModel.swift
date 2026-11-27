import AppKit
import Observation
import PuggleDBKit

/// The saved queries and the query history, kept in their files in PuggleDB's folder. Sample runs (the self-test,
/// screenshots) have no files: what they save stays in memory.
@Observable
final class QueryLibraryModel {
    private(set) var library: QueryLibrary
    private(set) var history: QueryHistory
    /// Why a file couldn't be read as PuggleDB opened (it was kept aside), to say once.
    private(set) var loadProblems: [String] = []

    @ObservationIgnored private let libraryStore: LibraryFileStore<QueryLibrary>?
    @ObservationIgnored private let historyStore: LibraryFileStore<QueryHistory>?
    @ObservationIgnored private var historySave: Task<Void, Never>?

    init(libraryStore: LibraryFileStore<QueryLibrary>?, historyStore: LibraryFileStore<QueryHistory>?) {
        self.libraryStore = libraryStore
        self.historyStore = historyStore
        let savedLibrary = libraryStore?.load()
        let savedHistory = historyStore?.load()
        library = savedLibrary?.contents ?? QueryLibrary()
        history = savedHistory?.contents ?? QueryHistory()
        loadProblems = [savedLibrary?.problem, savedHistory?.problem].compactMap { $0 }
    }

    /// The real files, in Application Support/PuggleDB.
    static func onDisk() -> QueryLibraryModel {
        QueryLibraryModel(libraryStore: .savedQueries(), historyStore: .history())
    }

    // MARK: Saved queries

    /// Changes the library and saves it.
    func edit(_ change: (inout QueryLibrary) -> Void) {
        change(&library)
        guard let libraryStore else { return }
        do {
            try libraryStore.save(library)
        } catch {
            Self.report("Your saved queries couldn’t be saved.", error)
        }
    }

    func save(_ query: SavedQuery) {
        edit { $0.save(query) }
    }

    // MARK: History

    /// Records a query that ran. The file is written a moment later, so a burst of runs is one write.
    func record(_ body: QueryBody, target: QueryTarget) {
        history.record(body, target: target)
        saveHistorySoon()
    }

    func editHistory(_ change: (inout QueryHistory) -> Void) {
        change(&history)
        saveHistorySoon()
    }

    private func saveHistorySoon() {
        guard let historyStore else { return }
        historySave?.cancel()
        historySave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            do {
                try historyStore.save(history)
            } catch {
                Self.report("The query history couldn’t be saved.", error)
            }
        }
    }

    /// Writes the history now, as PuggleDB quits.
    func flush() {
        historySave?.cancel()
        try? historyStore?.save(history)
    }

    private static func report(_ message: String, _ error: any Error) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}
