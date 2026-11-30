#if DEBUG
import Foundation
import PuggleDBKit

/// The Explorer area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): explorer nodes, objects and the answers to the SQL its sheets run. Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var explorer: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
