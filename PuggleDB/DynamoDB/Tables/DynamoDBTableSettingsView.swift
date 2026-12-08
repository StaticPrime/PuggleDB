import AppKit
import PuggleDBKit
import SwiftUI

/// A table's settings tab: the header, the wait in progress (what DynamoDB is still doing, with Stop Waiting), the last
/// change's outcome, and a section for each kind of setting with its change buttons. Buttons are off on a read-only
/// connection, and the sections DynamoDB local can't show say so.
struct DynamoDBTableSettingsView: View {
    @Bindable var model: DynamoDBTableSettingsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: model.connection, item: ("tablecells", model.table), tool: "Settings") {
                if model.isLoading { ProgressView().controlSize(.small) }
                Button { model.load() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .help("Read the table’s settings again")
                    .disabled(model.isLoading)
            }
            Divider()
            if model.isWaiting { waitBanner; Divider() }
            if let note = model.note {
                NoticeBar(text: note.text, isError: note.isError) { model.dismissNote() }
                Divider()
            }
            content
        }
        .background(Theme.canvas)
        .task { if model.description == nil || !model.policyRead && model.tags == nil { model.load() } }
    }

    @ViewBuilder private var content: some View {
        if let description = model.description {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        DynamoDBTableSettingsSections(model: model, table: description)
                    }
                    .padding(16)
                    .frame(maxWidth: 860, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: model.focus, initial: true) { _, section in
                    guard let section else { return }
                    withAnimation { proxy.scrollTo(section, anchor: .top) }
                    model.focus = nil
                }
            }
        } else if let error = model.loadError {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 24)).foregroundStyle(Theme.warning)
                Text(error).font(.db(12)).multilineTextAlignment(.center).textSelection(.enabled).frame(maxWidth: 480)
                Button("Try Again") { model.load() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView("Reading “\(model.table)”…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var waitBanner: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.waitTitle ?? "Waiting").font(.db(12, .semibold))
                Text(model.progress?.summary ?? "Asking DynamoDB…").font(.db(11)).foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("dynamoDBTableWaitProgress")
            }
            Spacer()
            Button("Stop Waiting") { model.stopWaiting() }
                .help("Stop waiting here; DynamoDB carries on with the change")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.accent.opacity(0.08))
    }
}

/// The settings tab's sections.
struct DynamoDBTableSettingsSections: View {
    let model: DynamoDBTableSettingsModel
    let table: DynamoDBTableDescription

    private var settings: DynamoDBTableSettings { DynamoDBTableSettings(table) }
    private var canChange: Bool { model.canChange && !model.isWaiting }

    var body: some View {
        section(.overview) { overview }
        section(.capacity) { capacity }
        section(.indexes) { indexes }
        section(.stream) { stream }
        section(.timeToLive) { timeToLive }
        section(.encryption) { encryption }
        section(.protection) { protection }
        section(.tags) { tags }
        section(.policy) { policy }
    }

    // MARK: Layout

    private func section<Content: View>(_ which: DynamoDBTableSettingsModel.Section, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(which.title).font(.db(13, .bold))
            if let error = model.sectionErrors[which] {
                Label(error, systemImage: "exclamationmark.triangle").font(.db(11.5)).foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
        .id(which)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(which.title)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).foregroundStyle(Theme.textSecondary).frame(width: 170, alignment: .leading)
            Text(value).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.db(12))
        .accessibilityElement(children: .combine)
    }

    private func change(_ title: String, _ form: DynamoDBTableChangeState.Form, enabled: Bool = true) -> some View {
        Button(title) { present(form) }
            .disabled(!canChange || !enabled)
    }

    private func present(_ form: DynamoDBTableChangeState.Form) {
        DynamoDBTableChangeSheet.present(DynamoDBTableChangeState(form: form, model: model, table: table), over: model.hostWindow)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Sections

    @ViewBuilder private var overview: some View {
        row("Status", DynamoDBTableFacts.statusWords(table.tableStatus))
        if let arn = table.tableARN { row("ARN", arn) }
        if let key = table.partitionKey { row("Partition key", key + " (" + (table.type(ofAttribute: key)?.displayName ?? "?") + ")") }
        if let key = table.sortKey { row("Sort key", key + " (" + (table.type(ofAttribute: key)?.displayName ?? "?") + ")") }
        row("Items (approximate)", DynamoDBTableFacts.approximateCount(table.itemCount))
        row("Size (approximate)", DynamoDBTableFacts.approximateSize(table.tableSizeBytes))
        if let created = table.creationDateTime { row("Created", created.formatted(date: .abbreviated, time: .shortened)) }
        if let reason = settings.archivalReason { row("Archived", reason) }
        if let source = settings.restoredFrom { row("Restored from", source + (settings.restoreInProgress ? " (still restoring)" : "")) }
        if !settings.replicas.isEmpty {
            row("Replicas", settings.replicas.map { $0.region + " (" + $0.status + ")" }.joined(separator: ", "))
        }
    }

    @ViewBuilder private var capacity: some View {
        let mode = settings.billingMode
        row("Capacity mode", mode.displayName + (settings.billingModeText == nil && model.connection.profile.deployment == .local ? " (DynamoDB local ignores capacity)" : ""))
        if mode == .provisioned, let throughput = table.provisionedThroughput {
            row("Table", "\(throughput.readCapacityUnits) reads, \(throughput.writeCapacityUnits) writes a second")
            row("Decreases today", "\(throughput.numberOfDecreasesToday ?? 0)" + (throughput.lastDecreaseDateTime.map {
                ", the last " + $0.formatted(date: .omitted, time: .shortened)
            } ?? ""))
            ForEach(settings.indexes, id: \.name) { index in
                if let units = index.provisionedThroughput {
                    row("“\(index.name)”", "\(units.readCapacityUnits) reads, \(units.writeCapacityUnits) writes a second")
                }
            }
        }
        if mode == .onDemand {
            let maximum = settings.onDemandMaximum
            row("Most a second", [maximum?.read.flatMap { $0 > 0 ? "\($0) reads" : nil }, maximum?.write.flatMap { $0 > 0 ? "\($0) writes" : nil }]
                .compactMap { $0 }.joined(separator: ", ").nonEmpty ?? "No maximum")
            if let last = settings.lastSwitchToOnDemand { row("Switched to on-demand", last.formatted(date: .abbreviated, time: .shortened)) }
        }
        if let warm = settings.warmThroughput, !warm.isEmpty {
            row("Warm throughput", "\(warm.read ?? 0) reads, \(warm.write ?? 0) writes a second" + (settings.warmThroughputStatus == "UPDATING" ? " (being raised)" : ""))
        }
        HStack { change("Change Capacity…", .capacity) }
        if mode == .provisioned {
            Divider()
            Text("Auto scaling").font(.db(12, .semibold))
            if !model.hasSideServices {
                note(DynamoDBTablesArea.localSentence("auto scaling (Application Auto Scaling)"))
            } else if DynamoDBTableSettingsModel.hasReplicaAutoScaling(table) {
                replicaScaling
            } else if let scaling = model.autoScaling {
                ForEach(DynamoDBScalingTarget.pair(table: model.table) + settings.indexes.flatMap { DynamoDBScalingTarget.pair(table: model.table, index: $0.name) },
                        id: \.self) { target in
                    HStack(spacing: 8) {
                        Text(target.words.prefix(1).uppercased() + target.words.dropFirst()).frame(width: 230, alignment: .leading)
                        Text(scaling[target].map(Self.scalingWords) ?? "Off")
                            .foregroundStyle(scaling[target] == nil ? Theme.textSecondary : Theme.textPrimary)
                        Spacer()
                        Button(scaling[target] == nil ? "Turn On…" : "Change…") { present(.autoScaling(target)) }
                            .disabled(!canChange)
                    }
                    .font(.db(12))
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    /// A global table's auto scaling: writes the same in every region, reads in each replica's.
    @ViewBuilder private var replicaScaling: some View {
        if let scaling = model.replicaAutoScaling {
            let indexes = settings.indexes.map(\.name)
            let sides = [DynamoDBReplicaScalingSide()] + indexes.map { DynamoDBReplicaScalingSide(index: $0) }
                + scaling.replicas.flatMap { replica in
                    [DynamoDBReplicaScalingSide(region: replica.region)] + indexes.map { DynamoDBReplicaScalingSide(region: replica.region, index: $0) }
                }
            ForEach(sides, id: \.self) { side in
                let current = side.current(in: scaling)
                HStack(spacing: 8) {
                    Text(side.words.prefix(1).uppercased() + side.words.dropFirst()).frame(width: 300, alignment: .leading)
                    Text(current.map(Self.scalingWords) ?? "Off").foregroundStyle(current == nil ? Theme.textSecondary : Theme.textPrimary)
                    Spacer()
                    Button(current == nil ? "Turn On…" : "Change…") { present(.replicaAutoScaling(side)) }
                        .disabled(!canChange)
                }
                .font(.db(12))
            }
            if !scaling.regionsWithOtherWrites.isEmpty {
                note("Write auto scaling differs in \(scaling.regionsWithOtherWrites.joined(separator: ", ")). Writes replicate, so setting it here "
                     + "makes it the same in every region.")
            }
            note("A global table’s auto scaling is set across its replicas with DynamoDB’s UpdateTableReplicaAutoScaling.")
        } else if model.sectionErrors[.capacity] == nil {
            ProgressView().controlSize(.small)
        }
    }

    /// "5–50 units, 70% target, never in".
    static func scalingWords(_ setting: DynamoDBAutoScalingSetting) -> String {
        "\(setting.minimum)–\(setting.maximum) units, \(Int(setting.targetUtilization))% target" + (setting.disablesScaleIn ? ", never in" : "")
    }

    @ViewBuilder private var indexes: some View {
        if table.globalSecondaryIndexes.isEmpty && table.localSecondaryIndexes.isEmpty {
            note("No secondary indexes.")
        }
        ForEach(table.globalSecondaryIndexes, id: \.indexName) { index in
            indexRow(index, isGlobal: true)
        }
        ForEach(table.localSecondaryIndexes, id: \.indexName) { index in
            indexRow(index, isGlobal: false)
        }
        HStack {
            change("Create Index…", .createIndex)
            Spacer()
        }
        note("Local secondary indexes are made with their table and stay as long as it does.")
    }

    private func indexRow(_ index: DynamoDBIndexDescription, isGlobal: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "list.bullet.indent").foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(index.indexName).font(.code(12, .semibold))
                Text(Self.indexWords(index, isGlobal: isGlobal, table: table)).font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if isGlobal {
                Button("Delete…") {
                    Task { await DynamoDBTableCommands.deleteIndex(index.indexName, of: model) }
                }
                .disabled(!canChange || index.indexStatus == "DELETING")
                .accessibilityLabel("Delete the index \(index.indexName)")
            }
        }
        .font(.db(12))
    }

    /// "Global · status (String), sortKey (Number) · keys only · ACTIVE".
    static func indexWords(_ index: DynamoDBIndexDescription, isGlobal: Bool, table: DynamoDBTableDescription) -> String {
        let keys = index.keySchema.map { $0.attributeName + " (" + (table.type(ofAttribute: $0.attributeName)?.displayName ?? "?") + ")" }.joined(separator: ", ")
        let projection: String = switch index.projection?.projectionType {
        case .keysOnly?: "keys only"
        case .include?: "keys and " + (index.projection?.nonKeyAttributes.joined(separator: ", ") ?? "")
        default: "all attributes"
        }
        var parts = [isGlobal ? "Global" : "Local", keys, projection]
        if isGlobal {
            parts.append(index.isBackfilling ? "filling from the table" : DynamoDBTableFacts.statusWords(index.indexStatus ?? "ACTIVE"))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var stream: some View {
        row("Stream", DynamoDBTableFacts.streamWords(settings.streamViewType?.rawValue))
        if let arn = settings.latestStreamARN, settings.streamViewType != nil { row("Stream ARN", arn) }
        HStack {
            change(settings.streamViewType == nil ? "Turn On…" : "Turn Off…", .stream)
        }
    }

    @ViewBuilder private var timeToLive: some View {
        if let ttl = model.timeToLive {
            row("Time to live", ttl.words)
            HStack { change(ttl.isOn ? "Turn Off…" : "Turn On…", .timeToLive, enabled: !ttl.isChanging) }
            if ttl.isChanging { note("DynamoDB is still turning it \(ttl.status == "ENABLING" ? "on" : "off"); that can take up to an hour.") }
        } else if model.sectionErrors[.timeToLive] == nil {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private var encryption: some View {
        let words: String = {
            guard let encryption = settings.encryption else { return "AWS owned key" }
            let arn = encryption.kmsKeyARN ?? ""
            switch model.keyManager {
            case "AWS": return "AWS managed key (aws/dynamodb) " + arn
            case "CUSTOMER": return "Customer managed key " + arn
            default: return "KMS key " + arn
            }
        }()
        row("Key", words)
        if let status = settings.encryption?.status, status != "ENABLED" { row("Status", status) }
        if let since = settings.encryption?.inaccessibleSince {
            row("Key unusable since", since.formatted(date: .abbreviated, time: .shortened) + "; DynamoDB archives the table 7 days after")
        }
        HStack { change("Change Key…", .encryption, enabled: model.hasSideServices) }
        if !model.hasSideServices { note("DynamoDB local has no AWS KMS, so its tables use the AWS owned key.") }
    }

    @ViewBuilder private var protection: some View {
        row("Table class", (settings.tableClass ?? .standard).displayName)
        HStack { change("Change Class…", .tableClass) }
        Divider()
        row("Deletion protection", table.deletionProtectionEnabled ? "On: DynamoDB won’t delete the table" : "Off")
        HStack {
            Button(table.deletionProtectionEnabled ? "Turn Off Deletion Protection…" : "Turn On Deletion Protection") {
                Task { await DynamoDBTableCommands.setDeletionProtection(!table.deletionProtectionEnabled, on: model) }
            }
            .disabled(!canChange)
        }
    }

    @ViewBuilder private var tags: some View {
        if !model.hasSideServices {
            note(DynamoDBTablesArea.localSentence("tags"))
        } else if let tags = model.tags {
            if tags.isEmpty { note("No tags.") }
            ForEach(tags, id: \.key) { tag in row(tag.key, tag.value) }
            HStack { change("Edit Tags…", .tags) }
        } else if model.sectionErrors[.tags] == nil {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private var policy: some View {
        if !model.hasSideServices {
            note(DynamoDBTablesArea.localSentence("resource-based policies"))
        } else if model.policyRead {
            if let policy = model.policy {
                ScrollView {
                    Text(DynamoDBNaming.pretty(policy: policy.policy)).font(.code(11)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                }
                .frame(maxHeight: 200)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                row("Revision", policy.revisionID)
            } else {
                note("No resource-based policy: only IAM policies decide who may use the table.")
            }
            HStack {
                change(model.policy == nil ? "Add Policy…" : "Edit Policy…", .policy)
                if model.policy != nil {
                    Button("Delete Policy…") { Task { await DynamoDBTableCommands.deletePolicy(of: model) } }
                        .disabled(!canChange)
                }
            }
        } else if model.sectionErrors[.policy] == nil {
            ProgressView().controlSize(.small)
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
