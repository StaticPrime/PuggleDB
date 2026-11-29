import AppKit
import PuggleDBKit
import SwiftUI

/// An index's details, beside the index list or the query page: everything `FT.INFO` says. What it reads (key type,
/// prefixes, filter, language, score), its attributes with their flags and vector parameters, its numbers, how far
/// indexing has got and what failed, its memory and the rest of its statistics, and the `FT.CREATE` that makes it
/// again.
struct RedisSearchDetailsPanel: View {
    let model: RedisSearchModel
    let app: AppModel
    let index: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "info.circle").foregroundStyle(Theme.accent).accessibilityHidden(true)
                Text(index.isEmpty ? "(empty name)" : index)
                    .font(.code(12.5, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if model.page == .indexes, model.info(named: index) != nil {
                    Button("Query") { model.show(index: index) }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .help("Open “\(index)” on its query page (double-click or Return in the list does too)")
                }
                Menu {
                    RedisSearchIndexMenu(model: model, app: app, name: index)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("The index’s commands")
                .accessibilityLabel("The index’s commands")
                if model.page == .query {
                    IconButton(symbol: "xmark", help: "Hide the Index’s Details", size: 22, iconSize: 10) { model.sidePanel = nil }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(Theme.bar)
            Divider()
            if let info = model.info(named: index) {
                ScrollView {
                    RedisSearchIndexDetails(info: info)
                        .padding(12)
                }
            } else if let failure = model.failure(named: index) {
                EmptyStateView(symbol: "exclamationmark.triangle", title: "Its Details Couldn’t Be Read", message: failure.error.localizedDescription,
                               buttonTitle: "Try Again") { model.listIndexes() }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
    }
}

/// What `FT.INFO` says about an index, in sections.
struct RedisSearchIndexDetails: View {
    let info: RedisIndexInfo

    private var definition: RedisIndexDefinition { info.definition }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            reads
            if info.isIndexing || info.indexingFailures > 0 || info.errors.hasErrors || info.fieldStatistics.contains(where: { $0.errors.hasErrors }) {
                indexing
            }
            RedisSearchSection(title: "Attributes", symbol: "list.bullet.rectangle") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(info.fields.enumerated()), id: \.offset) { _, field in
                        RedisSearchAttributeRow(field: field)
                        if field.id != info.fields.last?.id { Divider() }
                    }
                    if info.fields.isEmpty {
                        Text("No attributes.").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            numbers
            if !info.memory.isEmpty || info.totalMemoryMegabytes != nil {
                RedisSearchSection(title: "Memory", symbol: "memorychip") {
                    VStack(alignment: .leading, spacing: 3) {
                        if let total = info.totalMemoryMegabytes { statistic("In all", RedisSearchFormat.megabytes(total), bold: true) }
                        ForEach(info.memory) { item in
                            statistic(item.title, item.number.map { RedisSearchFormat.megabytes($0) } ?? item.value)
                        }
                    }
                }
            }
            statistics("Averages", "divide", info.averages)
            statistics("Garbage Collection", "trash", info.garbageCollection)
            statistics("Cursors", "arrow.right.to.line", info.cursors)
            statistics("Dialects Used", "text.bubble", info.dialects)
            statistics("Other Statistics", "ellipsis.rectangle", info.otherStatistics)
            RedisSearchSection(title: "Definition", symbol: "chevron.left.forwardslash.chevron.right", trailing: {
                Button("Copy") { RedisSearchStyle.copy(definition.command.description) }
                    .buttonStyle(.link)
                    .font(.db(11))
                    .help("Copy the FT.CREATE that makes the index again, as one line")
            }, content: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(AttributedString(RedisSearchSyntaxColors.attributed(definition.preview, font: Theme.codeFont(11))))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("FT.INFO doesn’t report phonetic matching, English as the language, TEMPORARY or SKIPINITIALSCAN, so they aren’t here.")
                        .font(.db(10.5))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            })
        }
    }

    private var reads: some View {
        RedisSearchSection(title: "What It Reads", symbol: "doc.text.magnifyingglass") {
            VStack(alignment: .leading, spacing: 6) {
                let prefixes = definition.prefixes.filter { !$0.isEmpty }
                HStack(spacing: 6) {
                    Text(definition.keyType == .json ? "JSON documents" : "Hashes")
                        .font(.db(12, .semibold))
                    Text(prefixes.isEmpty ? "with any name" : "whose names start with")
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                }
                if !prefixes.isEmpty {
                    RedisSearchFlow {
                        ForEach(prefixes, id: \.self) { RedisSearchChip(text: $0) }
                    }
                }
                if let filter = definition.filter, !filter.isEmpty { statistic("Filter", filter, code: true) }
                statistic("Language", definition.language ?? "English")
                if let field = definition.languageField { statistic("Language field", field, code: true) }
                if let score = definition.score { statistic("Default score", RedisArgument.text(score)) }
                if let field = definition.scoreField { statistic("Score field", field, code: true) }
                if let stopwords = definition.stopwords {
                    statistic("Stop words", stopwords.isEmpty ? "None" : stopwords.joined(separator: ", "))
                }
                let flags = [definition.noOffsets ? "NOOFFSETS" : nil, definition.noHighlights ? "NOHL" : nil, definition.noFields ? "NOFIELDS" : nil,
                             definition.noFrequencies ? "NOFREQS" : nil, definition.maxTextFields ? "MAXTEXTFIELDS" : nil,
                             definition.indexesAll == true ? "INDEXALL" : nil].compactMap { $0 }
                if !flags.isEmpty { statistic("Options", flags.joined(separator: " "), code: true) }
            }
        }
    }

    private var indexing: some View {
        RedisSearchSection(title: "Indexing", symbol: "gauge.with.dots.needle.33percent") {
            VStack(alignment: .leading, spacing: 6) {
                if info.isIndexing {
                    HStack(spacing: 8) {
                        ProgressView(value: min(max(info.percentIndexed, 0), 1))
                        Text(info.percentIndexed.formatted(.percent.precision(.fractionLength(0)))).font(.db(11.5).monospacedDigit())
                    }
                    Text("Still indexing the keys that existed when it was made; new and changed keys are indexed as they’re written.")
                        .font(.db(11))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if info.indexingFailures > 0 {
                    Label(info.indexingFailures == 1 ? "1 document couldn’t be indexed." : "\(info.indexingFailures.formatted()) documents couldn’t be indexed.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.danger)
                }
                errors(info.errors, label: nil)
                ForEach(info.fieldStatistics.filter { $0.errors.hasErrors }) { field in
                    errors(field.errors, label: field.attribute)
                }
            }
        }
    }

    @ViewBuilder private func errors(_ errors: RedisIndexErrors, label: String?) -> some View {
        if errors.hasErrors {
            VStack(alignment: .leading, spacing: 3) {
                if let label { Text("@\(label)").font(.code(11, .semibold)).foregroundStyle(Theme.textPrimary) }
                if errors.failures > 0 { statistic("Failures", errors.failures.formatted()) }
                if let last = errors.lastError { statistic("Last error", last) }
                if let key = errors.lastErrorKey { statistic("In key", key.text, code: true) }
                if let status = errors.backgroundStatus, status != "OK" { statistic("Background indexing", status) }
            }
        }
    }

    private var numbers: some View {
        RedisSearchSection(title: "Numbers", symbol: "number") {
            VStack(alignment: .leading, spacing: 3) {
                statistic("Documents", info.documentCount.formatted(), bold: true)
                statistic("Highest document ID", info.maxDocumentID.formatted())
                statistic("Records (indexed values)", info.recordCount.formatted())
                statistic("Terms (distinct words)", info.termCount.formatted())
                statistic("Fields", "\(info.fields.count)")
                if let uses = info.useCount { statistic("Times used", uses.formatted()) }
                if let time = info.totalIndexingTime { statistic("Time spent indexing", RedisSearchFormat.milliseconds(time)) }
                if info.isCleaning { statistic("Cleaning up", "Yes, after documents were deleted") }
            }
        }
    }

    @ViewBuilder private func statistics(_ title: String, _ symbol: String, _ items: [RedisIndexStatistic]) -> some View {
        if !items.isEmpty {
            RedisSearchSection(title: title, symbol: symbol) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(items) { item in statistic(item.title, item.value) }
                }
            }
        }
    }

    private func statistic(_ label: String, _ value: String, bold: Bool = false, code: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(code ? .code(11) : .db(11.5, bold ? .semibold : .regular).monospacedDigit())
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

/// One attribute: its name and what it reads, its type, its flags and options (a vector's algorithm and parameters).
struct RedisSearchAttributeRow: View {
    let field: RedisIndexField

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                RedisFieldTypeBadge(type: field.type)
                Text("@" + field.name)
                    .font(.code(12, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .textSelection(.enabled)
                if field.identifier != field.name {
                    Text(field.identifier)
                        .font(.code(11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("Reads \(field.identifier)")
                }
                Spacer(minLength: 0)
            }
            let flags = Self.flags(field)
            if !flags.isEmpty {
                RedisSearchFlow(spacing: 4) {
                    ForEach(flags, id: \.self) { flag in
                        Text(flag)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Theme.hover))
                    }
                }
            }
            if let vector = field.vector, field.type == .vector {
                Text(Self.vectorSummary(vector))
                    .font(.code(10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            ForEach(field.otherProperties, id: \.name) { property in
                Text("\(property.name): \(property.value)").font(.code(10.5)).foregroundStyle(Theme.textTertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The flags and options set on a field, as FT.CREATE writes them.
    static func flags(_ field: RedisIndexField) -> [String] {
        var flags: [String] = []
        if field.type == .text, let weight = field.weight, weight != 1 { flags.append("WEIGHT \(RedisArgument.text(weight))") }
        if field.type == .tag, let separator = field.separator, separator != "," { flags.append("SEPARATOR \(separator)") }
        if field.noStemming { flags.append("NOSTEM") }
        if let phonetic = field.phonetic { flags.append("PHONETIC \(phonetic.rawValue)") }
        if field.isCaseSensitive { flags.append("CASESENSITIVE") }
        if field.withSuffixTrie { flags.append("WITHSUFFIXTRIE") }
        if let system = field.geoShapeSystem { flags.append(system.rawValue) }
        if field.indexesEmpty { flags.append("INDEXEMPTY") }
        if field.indexesMissing { flags.append("INDEXMISSING") }
        if field.isSortable { flags.append(field.isUnnormalized ? "SORTABLE UNF" : "SORTABLE") }
        if field.isNotIndexed { flags.append("NOINDEX") }
        return flags
    }

    /// "HNSW · FLOAT32 · 8 dimensions · Cosine · M 16 …".
    static func vectorSummary(_ vector: RedisIndexVectorOptions) -> String {
        var parts = [vector.algorithm.displayName, vector.dataType.rawValue]
        if let dimensions = vector.dimensions { parts.append("\(dimensions) dimensions") }
        parts.append(vector.distanceMetric.displayName)
        let parameters = vector.parameters
        var index = 0
        var extras: [String] = []
        while index + 1 < parameters.count {
            if !["TYPE", "DIM", "DISTANCE_METRIC"].contains(parameters[index]) { extras.append("\(parameters[index]) \(parameters[index + 1])") }
            index += 2
        }
        extras += vector.otherParameters.map { "\($0.name) \($0.value)" }
        return (parts + extras).joined(separator: " · ")
    }
}
