#if DEBUG
import Foundation
import PuggleDBKit

/// The Console area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): runs, procedure calls and slow runs its checks and screenshots need (a result with every type, messages with lines, several result sets…). Nothing yet beyond the base's
/// (`SampleSQLServer+Base.swift`).
nonisolated extension SampleSQLServerData {
    static var console: SampleSQLServerCanned {
        SampleSQLServerCanned()
    }
}
#endif
