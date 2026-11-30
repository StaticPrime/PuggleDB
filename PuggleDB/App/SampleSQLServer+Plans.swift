#if DEBUG
import Foundation
import PuggleDBKit

/// The Plans area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): SHOWPLAN XML and STATISTICS XML results for its plans, and the in-flight plans Live Query Statistics reads. Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var plans: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
