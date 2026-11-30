#if DEBUG
import Foundation
import PuggleDBKit

/// The Table area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): answers to the page, count and row-change SQL its table tabs send, and more tables' rows. Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var table: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
