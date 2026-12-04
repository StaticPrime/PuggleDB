import AppKit
import PuggleDBKit
import SwiftUI

/// Sample Data…: PuggleDB's own datasets for trying search (dogs waiting for a home as hashes, puppies in foster homes as
/// JSON documents), each loaded into database 0 with the index that makes it searchable and searches worth trying. A
/// dataset is never loaded over keys or an index that exist already; it can go under a namespace instead.
@MainActor
enum RedisSearchSampleSheet {
    static func show(for search: RedisSearchModel) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: RedisSearchSampleView(search: search, closer: closer))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Sample Data"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window = search.hostWindow { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

/// The sample datasets as cards to choose from, a namespace, the index's definition, and Load and Search.
private struct RedisSearchSampleView: View {
    let search: RedisSearchModel
    let closer: SheetCloser
    @State private var chosen: RedisSearchSampleDataset.ID = .adoptableDogs
    @State private var namespace = ""
    @State private var showsDefinition = false
    @State private var isLoading = false
    @State private var error: String?

    private var dataset: RedisSearchSampleDataset {
        RedisSearchSampleData.datasets.first { $0.id == chosen } ?? RedisSearchSampleData.adoptableDogs
    }

    private func missing(_ dataset: RedisSearchSampleDataset) -> String? {
        search.connection.server.flatMap { dataset.missingRequirement(on: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "pawprint.fill").font(.system(size: 22)).foregroundStyle(Theme.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Try Search with Sample Data").font(.db(15, .bold))
                    Text("Pick a dataset: PuggleDB writes its keys to database 0, makes its index, and opens searches worth trying.")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: 8) {
                ForEach(RedisSearchSampleData.datasets) { dataset in
                    card(dataset)
                }
            }
            HStack(spacing: 8) {
                Text("Namespace").font(.db(12)).foregroundStyle(Theme.textSecondary)
                TextField("none", text: $namespace)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(12))
                    .frame(width: 140)
                Text(namespace.isEmpty ? "Keys \(dataset.keys.first?.text ?? "") … and the index “\(dataset.index.name)”."
                     : "Keys \(namespace)\(dataset.keys.first?.text ?? "") … and the index “\(namespace)\(dataset.index.name)”.")
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            DisclosureGroup(isExpanded: $showsDefinition) {
                ScrollView {
                    Text(AttributedString(RedisSearchSyntaxColors.attributed(dataset.namespaced(namespace).index.preview, font: Theme.codeFont(11))))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 170)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            } label: {
                Text("Index Definition").font(.db(12, .medium))
            }
            if let error {
                Label(error, systemImage: "xmark.octagon.fill")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                if isLoading { ProgressView().controlSize(.small) }
                Button("Cancel") { closer.close() }.keyboardShortcut(.cancelAction)
                Button("Load and Search") {
                    isLoading = true
                    error = nil
                    Task {
                        let failure = await search.loadSample(dataset, namespace: namespace)
                        isLoading = false
                        if let failure { error = failure } else { closer.close() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isLoading || missing(dataset) != nil || !search.canChange)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func card(_ candidate: RedisSearchSampleDataset) -> some View {
        let isChosen = candidate.id == chosen
        let problem = missing(candidate)
        return Button {
            chosen = candidate.id
            error = nil
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isChosen ? Theme.accent : Theme.textTertiary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(candidate.title).font(.db(13, .semibold)).foregroundStyle(Theme.textPrimary)
                        PostgresBadge(text: candidate.keyType == .json ? "JSON" : "Hashes", color: Theme.accentText)
                        Text("\(candidate.keys.count) keys · \(candidate.sampleSearches.count) searches")
                            .font(.db(11))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    Text(candidate.summary).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 3) {
                        ForEach(Array(Set(candidate.index.fields.map(\.type))).sorted { $0.rawValue < $1.rawValue }, id: \.self) {
                            RedisFieldTypeBadge(type: $0, compact: true)
                        }
                    }
                    if let problem {
                        Text(problem).font(.db(11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(isChosen ? Theme.selection.opacity(0.6) : Theme.canvas))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(isChosen ? Theme.accent : Theme.divider))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(problem == nil ? 1 : 0.6)
        .accessibilityLabel(candidate.title)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
