#if DEBUG
import Foundation
import PuggleDBKit

/// The AdminData area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): answers to the queries backups, restores, SQL Server Agent, Extended Events and Query Store run. Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var adminData: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
