import AppKit
import PuggleDBKit
import SwiftUI

/// The DDL tab: where the object is and its commands (Copy, Open in Console, Refresh) in the header, then its SQL,
/// colored and read-only.
struct PostgresDDLView: View {
    @Bindable var model: PostgresDDLModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresObjectHeader(connection: model.connection, database: model.database, item: (model.symbol, model.displayName), tool: "DDL") {
                BarButton(title: "Copy", symbol: "doc.on.doc", help: "Copy the SQL", isDisabled: model.text == nil) { model.copy() }
                BarButton(title: "Open in Console", symbol: "terminal", help: "Open the SQL in a new console, to change and run it",
                          isDisabled: model.text == nil) { model.openInConsole() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Refresh") { model.load() }
            }
            Divider()
            content
            Divider()
            HStack(spacing: 8) {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(model.kindName).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                if model.text != nil {
                    Text("\(model.lineCount) \(model.lineCount == 1 ? "line" : "lines")").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Theme.bar)
        }
        .background(Theme.surface)
        .onAppear { if model.text == nil, !model.isLoading { model.load() } }
    }

    @ViewBuilder private var content: some View {
        if let text = model.text {
            if let error = model.error {
                NoticeBar(text: error)
                Divider()
            }
            PostgresSQLText(text: text, accessibilityLabel: "The SQL that creates \(model.name)")
        } else if let error = model.error {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Its SQL couldn’t be read.", message: error, buttonTitle: "Try Again") {
                model.load()
            }
        } else {
            VStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading its SQL…").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
