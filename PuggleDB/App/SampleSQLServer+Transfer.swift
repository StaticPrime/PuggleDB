#if DEBUG
import Foundation
import PuggleDBKit

/// The Transfer area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): tables and rows to export, and the answers to the SQL its imports, copies and scripts run. Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var transfer: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
