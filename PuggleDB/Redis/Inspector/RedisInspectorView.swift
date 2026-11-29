import AppKit
import PuggleDBKit
import SwiftUI

/// The right inspector's content: a switch between its panes over the pane that shows.
struct RedisInspectorView: View {
    @Bindable var inspector: RedisInspectorModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("Pane", selection: $inspector.pane) {
                ForEach(RedisInspectorModel.Pane.allCases) { pane in
                    Text(pane.title).tag(pane)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            Group {
                switch inspector.pane {
                case .tips: RedisTipsPane(inspector: inspector, app: app)
                case .tutorials: RedisTutorialsPane(inspector: inspector, app: app)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
    }
}
