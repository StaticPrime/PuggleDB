#if DEBUG
import Foundation
import PuggleDBKit

/// The Structure area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): tables with every kind of column, key and index, their scripts, and the answers to the SQL its sheets run. Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var structure: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
