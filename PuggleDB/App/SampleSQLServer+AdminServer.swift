#if DEBUG
import Foundation
import PuggleDBKit

/// The AdminServer area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): answers to the queries Server Status, security, properties, health, logs and reports run. Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var adminServer: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
