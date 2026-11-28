import AppKit
import PuggleDBKit

/// The main window's commands for understanding data and saving work: Analyze Schema, Compare, the Query Profiler and
/// Tasks.
extension MainWindowController {
    func canPerformAnalysisCommand(_ action: Selector) -> Bool? {
        let connected = target.map { $0.connection.session != nil } ?? false
        switch action {
        case #selector(analyzeSchema(_:)), #selector(compareCollection(_:)):
            return connected && target?.namespace != nil
        case #selector(showQueryProfiler(_:)):
            return connected && target?.database != nil
        case #selector(showTasks(_:)):
            return true
        default:
            return nil
        }
    }

    @objc func analyzeSchema(_ sender: Any?) {
        guard let target, let namespace = target.namespace else { return }
        app.workspace.openSchema(namespace, in: target.connection)?.run()
    }

    /// Compare with the collection as the source; the target is chosen in the tab.
    @objc func compareCollection(_ sender: Any?) {
        guard let target, let namespace = target.namespace else { return }
        app.workspace.openCompare(CompareModel.Side(connectionID: target.connection.id, namespace: namespace))
    }

    @objc func showQueryProfiler(_ sender: Any?) {
        guard let target, let database = target.database else { return }
        app.workspace.openProfiler(database, in: target.connection, collection: target.namespace?.collection)
    }

    @objc func showTasks(_ sender: Any?) {
        TasksWindowController.show(app.tasks)
    }
}
