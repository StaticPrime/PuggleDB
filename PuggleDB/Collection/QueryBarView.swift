import AppKit
import PuggleDBKit
import SwiftUI

/// The query bar: Query, then Projection and Sort, then Skip and Limit (the chevron hides those), with Clear Query
/// and a larger editor for the query. Text that doesn't parse is never sent: its mistake shows under the bar, with a
/// caret under the place.
struct QueryBarView: View {
    let model: CollectionTabModel
    @State private var showsMore = true
    @State private var showsHistory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { showsMore.toggle() }
                } label: {
                    HStack(spacing: 3) {
                        Text("Query").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .rotationEffect(.degrees(showsMore ? 0 : -90))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .frame(width: 70, alignment: .trailing)
                    .padding(.top, 5)
                }
                .buttonStyle(.plain)
                .help(showsMore ? "Hide Projection, Sort, Skip and Limit" : "Show Projection, Sort, Skip and Limit")
                field(\.filter, placeholder: "{ field: \"value\" }, or an _id", label: "Query", error: .filter)
                IconButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Edit the Query in a Larger Editor", size: 24, iconSize: 11) {
                    QueryEditorWindow.show(for: model)
                }
                IconButton(symbol: "eraser", help: "Clear Query: empties Query, Projection, Sort, Skip and Limit", size: 24, iconSize: 12) {
                    model.clearQuery()
                }
                if let queries = model.queries {
                    IconButton(symbol: "clock.arrow.circlepath", help: "Query History (⌘Y)", size: 24, iconSize: 12) { showsHistory = true }
                        .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                            QueryHistoryList(queries: queries, kind: .find, database: model.namespace.database, collection: model.namespace.collection,
                                             hostWindow: model.hostWindow) { entry in
                                if case .find(let query) = entry.body {
                                    model.query = query
                                    model.run()
                                }
                                showsHistory = false
                            }
                        }
                }
            }
            if showsMore {
                HStack(alignment: .top, spacing: 8) {
                    label("Projection")
                    field(\.projection, placeholder: "{ name: 1 }", label: "Projection", error: .projection)
                    label("Sort", width: 34)
                    field(\.sort, placeholder: "{ name: 1 }", label: "Sort", error: .sort)
                    IconButton(symbol: "arrow.up.arrow.down", help: "Reverse the Sort", size: 24, iconSize: 11,
                               isDisabled: model.query.sort.trimmingCharacters(in: .whitespaces).isEmpty) {
                        model.reverseSort()
                    }
                }
                HStack(spacing: 8) {
                    label("Skip")
                    numberField(\.skip, label: "Skip")
                    label("Limit", width: 34)
                    numberField(\.limit, label: "Limit")
                    Spacer()
                }
            }
            if let errors = model.queryErrors {
                ForEach(errors.fields, id: \.field) { error in
                    QueryErrorView(error: error)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bar)
    }

    private func label(_ text: String, width: CGFloat = 70) -> some View {
        Text(text)
            .font(.db(11.5, .semibold))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: width, alignment: .trailing)
            .padding(.top, 5)
    }

    private func field(_ keyPath: WritableKeyPath<QueryText, String>, placeholder: String, label: String, error: QueryField) -> some View {
        CodeField(text: Binding(get: { model.query[keyPath: keyPath] }, set: { model.query[keyPath: keyPath] = $0 }),
                  placeholder: placeholder,
                  hasError: model.queryErrors?.error(for: error) != nil,
                  accessibilityLabel: label,
                  onSubmit: { model.run() },
                  onEdit: { model.queryBarEdited() })
            .frame(minHeight: 24)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func numberField(_ keyPath: WritableKeyPath<QueryText, String>, label: String) -> some View {
        TextField("0", text: Binding(get: { model.query[keyPath: keyPath] }, set: { model.query[keyPath: keyPath] = $0 }))
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(width: 80)
            .onSubmit { model.run() }
            .accessibilityLabel(label)
    }
}

/// One field's mistake: "Invalid query at column 11: string values need quotes, like "shipped". Nothing was sent to
/// the server.", with the line echoed and a caret under the place.
private struct QueryErrorView: View {
    let error: QueryFieldError

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let echo = error.echo {
                Text(echo.line).font(.code(11)).foregroundStyle(Theme.textSecondary)
                Text(echo.caretLine).font(.code(11, .bold)).foregroundStyle(Theme.danger)
            }
            Text(error.summary + " Nothing was sent to the server.")
                .font(.db(11.5))
                .foregroundStyle(Theme.danger)
        }
        .padding(.leading, 78)
        .textSelection(.enabled)
    }
}
