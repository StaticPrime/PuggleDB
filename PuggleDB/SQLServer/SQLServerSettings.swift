import PuggleDBKit
import SwiftUI

/// SQL Server's sections in Settings ▸ Results, after the shared ones. None yet: an area adds its `Section` here, with
/// its setting in `AppSettings`.
struct SQLServerResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        EmptyView()
    }
}

/// SQL Server's sections in Settings ▸ Queries, after the shared ones. None yet: an area adds its `Section` here, with
/// its setting in `AppSettings`.
struct SQLServerQuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        EmptyView()
    }
}
