import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The sheet of one change to a table from its settings tab: a form for the change (capacity, a new global index, the
/// stream, the encryption key, the table class, time to live, one side's auto scaling, the tags or the resource-based
/// policy), why DynamoDB wouldn't take it now when it wouldn't (`DynamoDBTableChangeRules`, checked as the form changes and
/// again on the table as it is when it's sent), and the request PuggleDB sends, to read and copy. Its button sends it;
/// a refusal stays in the sheet, in DynamoDB's words, so the form can be changed and sent again.
@Observable
final class DynamoDBTableChangeState {
    enum Form: Equatable {
        case capacity
        case createIndex
        case stream
        case encryption
        case tableClass
        case timeToLive
        case autoScaling(DynamoDBScalingTarget)
        /// A global table's auto scaling across its replicas.
        case replicaAutoScaling(DynamoDBReplicaScalingSide)
        case tags
        case policy
    }

    /// A tag being edited.
    struct TagRow: Identifiable, Equatable {
        let id = UUID()
        var key: String
        var value: String
    }

    /// The sheet showing now, for the self-test.
    static weak var shown: DynamoDBTableChangeState?

    let form: Form
    let model: DynamoDBTableSettingsModel
    let table: DynamoDBTableDescription
    let current: DynamoDBTableSettings

    // MARK: Capacity

    var billingMode: DynamoDBBillingMode
    var readUnits: Int
    var writeUnits: Int
    /// Each global index's capacity, by name.
    var indexUnits: [String: DynamoDBCapacityUnits]
    /// An on-demand table's maximums; nil for none.
    var maximumRead: Int?
    var maximumWrite: Int?

    // MARK: A new global index

    var indexName = ""
    var partitionName = ""
    var partitionType: DynamoDBValueType = .string
    var hasSortKey = false
    var sortName = ""
    var sortType: DynamoDBValueType = .string
    var projection: DynamoDBProjection.ProjectionType = .all
    /// INCLUDE's attributes, separated by commas.
    var included = ""
    var newIndexRead = 5
    var newIndexWrite = 5

    // MARK: The rest

    var streamType: DynamoDBStreamViewType?
    let keyPicker: DynamoDBKeyPickerState
    var tableClass: DynamoDBTableClass
    var timeToLiveOn: Bool
    var timeToLiveAttribute: String
    var scalingOn: Bool
    var scalingMinimum: Int
    var scalingMaximum: Int
    var scalingTarget: Double
    var scalingNoScaleIn: Bool
    var tagRows: [TagRow]
    var policyText: String
    var removesOwnAccess = false

    // MARK: Sending

    private(set) var isSending = false
    /// DynamoDB's refusal, or PuggleDB's on the table as it was when it was sent.
    private(set) var refusal: String?
    @ObservationIgnored var close: () -> Void = {}

    init(form: Form, model: DynamoDBTableSettingsModel, table: DynamoDBTableDescription) {
        self.form = form
        self.model = model
        self.table = table
        let settings = DynamoDBTableSettings(table)
        current = settings
        billingMode = settings.billingMode
        let throughput = settings.billingMode == .provisioned ? table.provisionedThroughput : nil
        let tableUnits = DynamoDBCapacityUnits(read: max(1, throughput?.readCapacityUnits ?? 5), write: max(1, throughput?.writeCapacityUnits ?? 5))
        readUnits = tableUnits.read
        writeUnits = tableUnits.write
        var units: [String: DynamoDBCapacityUnits] = [:]
        for index in settings.indexes {
            let throughput = settings.billingMode == .provisioned ? index.provisionedThroughput : nil
            units[index.name] = DynamoDBCapacityUnits(read: max(1, throughput?.readCapacityUnits ?? 5), write: max(1, throughput?.writeCapacityUnits ?? 5))
        }
        indexUnits = units
        maximumRead = settings.onDemandMaximum?.read.flatMap { $0 > 0 ? $0 : nil }
        maximumWrite = settings.onDemandMaximum?.write.flatMap { $0 > 0 ? $0 : nil }
        streamType = settings.streamViewType
        var key = DynamoDBEncryptionKey.awsOwned
        if let arn = settings.encryption?.kmsKeyARN { key = model.keyManager == "AWS" ? .awsManaged : .customerManaged(arn) }
        keyPicker = DynamoDBKeyPickerState(key: key, canList: model.hasSideServices)
        tableClass = settings.tableClass ?? .standard
        let ttl = model.timeToLive
        timeToLiveOn = !(ttl?.isOn ?? false)
        timeToLiveAttribute = ttl?.attributeName ?? "expiresAt"
        var scaling: DynamoDBAutoScalingSetting?
        var side: (index: String?, isRead: Bool)?
        switch form {
        case .autoScaling(let target):
            scaling = model.autoScaling?[target]
            side = (target.index, target.isRead)
        case .replicaAutoScaling(let replicaSide):
            scaling = replicaSide.current(in: model.replicaAutoScaling)
            side = (replicaSide.index, replicaSide.isRead)
        default:
            break
        }
        if let side {
            let capacity = side.index.flatMap { units[$0] } ?? tableUnits
            let now = side.isRead ? capacity.read : capacity.write
            scalingMinimum = scaling?.minimum ?? max(1, now)
            scalingMaximum = scaling?.maximum ?? max(now * 4, 10)
        } else {
            scalingMinimum = 5
            scalingMaximum = 20
        }
        // The sheet opens to turn auto scaling on, or to change it; unticking turns it off.
        scalingOn = true
        scalingTarget = scaling?.targetUtilization ?? 70
        scalingNoScaleIn = scaling?.disablesScaleIn ?? false
        tagRows = (model.tags ?? []).map { TagRow(key: $0.key, value: $0.value) }
        policyText = model.policy.map { DynamoDBNaming.pretty(policy: $0.policy) } ?? Self.policyTemplate(table)
    }

    /// A policy to start from: reads of the table for a principal to fill in.
    static func policyTemplate(_ table: DynamoDBTableDescription) -> String {
        let arn = table.tableARN ?? "arn:aws:dynamodb:<region>:<account>:table/\(table.tableName)"
        return """
        {
          "Version": "2012-10-17",
          "Statement": [
            {
              "Effect": "Allow",
              "Principal": { "AWS": "arn:aws:iam::<account>:role/<role>" },
              "Action": ["dynamodb:GetItem", "dynamodb:Query"],
              "Resource": "\(arn)"
            }
          ]
        }
        """
    }

    // MARK: What it does

    var title: String {
        switch form {
        case .capacity: "Change the capacity of “\(table.tableName)”"
        case .createIndex: "Create a global secondary index on “\(table.tableName)”"
        case .stream: "The stream of “\(table.tableName)”"
        case .encryption: "The encryption key of “\(table.tableName)”"
        case .tableClass: "The table class of “\(table.tableName)”"
        case .timeToLive: timeToLiveOn ? "Turn on time to live for “\(table.tableName)”" : "Turn off time to live for “\(table.tableName)”"
        case .autoScaling(let target): "Auto scaling of the \(target.words)"
        case .replicaAutoScaling(let side): "Auto scaling of the \(side.words)"
        case .tags: "The tags of “\(table.tableName)”"
        case .policy: "The resource-based policy of “\(table.tableName)”"
        }
    }

    var actionTitle: String {
        switch form {
        case .capacity: "Change Capacity"
        case .createIndex: "Create Index"
        case .stream: streamType == nil ? "Turn Off Stream" : "Turn On Stream"
        case .encryption: "Change Key"
        case .tableClass: "Change Class"
        case .timeToLive: timeToLiveOn ? "Turn On" : "Turn Off"
        case .autoScaling, .replicaAutoScaling: scalingOn ? "Save Auto Scaling" : "Turn Off Auto Scaling"
        case .tags: "Save Tags"
        case .policy: "Save Policy"
        }
    }

    /// The new index the form describes.
    var indexDefinition: DynamoDBGlobalIndexDefinition {
        let names = included.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return DynamoDBGlobalIndexDefinition(
            name: indexName.trimmingCharacters(in: .whitespaces),
            partitionKey: DynamoDBAttributeDefinition(attributeName: partitionName.trimmingCharacters(in: .whitespaces), attributeType: partitionType),
            sortKey: hasSortKey ? DynamoDBAttributeDefinition(attributeName: sortName.trimmingCharacters(in: .whitespaces), attributeType: sortType) : nil,
            projection: DynamoDBProjection(projectionType: projection, nonKeyAttributes: projection == .include ? names : []),
            capacity: current.billingMode == .provisioned ? DynamoDBCapacityUnits(read: newIndexRead, write: newIndexWrite) : nil)
    }

    /// The UpdateTable change the form asks for; nil for a form that isn't one, or that changes nothing.
    var change: DynamoDBTableChange? {
        switch form {
        case .capacity:
            if billingMode == .onDemand, current.billingMode == .onDemand {
                let maximum = DynamoDBOnDemandMaximum(read: maximumRead ?? -1, write: maximumWrite ?? -1)
                let now = DynamoDBOnDemandMaximum(read: current.onDemandMaximum?.read.flatMap { $0 > 0 ? $0 : nil } ?? -1,
                                                  write: current.onDemandMaximum?.write.flatMap { $0 > 0 ? $0 : nil } ?? -1)
                return maximum == now ? nil : .onDemandMaximum(table: maximum, indexes: [:])
            }
            return .capacity(DynamoDBCapacityChange(billingMode: billingMode,
                                                    table: billingMode == .provisioned ? DynamoDBCapacityUnits(read: readUnits, write: writeUnits) : nil,
                                                    indexes: billingMode == .provisioned ? indexUnits : [:]))
        case .createIndex:
            return .createIndex(indexDefinition)
        case .stream:
            return .stream(streamType)
        case .encryption:
            return .encryption(keyPicker.key)
        case .tableClass:
            return .tableClass(tableClass)
        case .timeToLive, .autoScaling, .replicaAutoScaling, .tags, .policy:
            return nil
        }
    }

    /// The tags the form has.
    var tags: [DynamoDBTag] {
        tagRows.filter { !($0.key.isEmpty && $0.value.isEmpty) }.map { DynamoDBTag(key: $0.key.trimmingCharacters(in: .whitespaces), value: $0.value) }
    }

    /// The auto scaling the side had when the sheet opened.
    private var existingScaling: DynamoDBAutoScalingSetting? {
        switch form {
        case .autoScaling(let target): model.autoScaling?[target]
        case .replicaAutoScaling(let side): side.current(in: model.replicaAutoScaling)
        default: nil
        }
    }

    /// The auto scaling the form has; nil to turn it off.
    var scalingSetting: DynamoDBAutoScalingSetting? {
        guard scalingOn else { return nil }
        switch form {
        case .autoScaling, .replicaAutoScaling: break
        default: return nil
        }
        let existing = existingScaling
        return DynamoDBAutoScalingSetting(minimum: scalingMinimum, maximum: scalingMaximum, targetUtilization: scalingTarget, disablesScaleIn: scalingNoScaleIn,
                                          scaleInCooldown: existing?.scaleInCooldown, scaleOutCooldown: existing?.scaleOutCooldown,
                                          policyName: existing?.policyName)
    }

    /// Why the form can't be sent now; nil when it can. UpdateTable changes are checked against DynamoDB's rules on the
    /// table as it was read.
    var problem: String? {
        if model.connection.isReadOnly { return DynamoDBTablesArea.readOnlySentence }
        switch form {
        case .createIndex:
            let definition = indexDefinition
            var probe = DynamoDBTableDefinition(tableName: table.tableName, partitionKey: definition.partitionKeys.first
                                                ?? DynamoDBAttributeDefinition(attributeName: "", attributeType: .string))
            probe.billingMode = current.billingMode
            probe.capacity = DynamoDBCapacityUnits(read: 1, write: 1)
            probe.globalIndexes = [definition]
            if let problem = probe.problems.first { return problem }
            for attribute in definition.keyAttributes {
                if let type = table.type(ofAttribute: attribute.attributeName), type != attribute.attributeType {
                    return "“\(attribute.attributeName)” is a \(type.displayName) in the table’s keys; an attribute has one type in every key."
                }
            }
        case .capacity:
            guard change != nil else { return "That’s the capacity “\(table.tableName)” has." }
            if billingMode == .onDemand, [maximumRead, maximumWrite].contains(where: { ($0 ?? 1) < 1 }) {
                return "An on-demand maximum is at least 1 request unit a second."
            }
        case .encryption:
            if case .customerManaged(let key) = keyPicker.key, key.isEmpty { return "Choose the customer managed key, or enter its ID, ARN or alias." }
        case .timeToLive:
            return DynamoDBTableChangeRules.refusalOfTimeToLive(enable: timeToLiveOn, attribute: timeToLiveAttribute, table: table, current: model.timeToLive,
                                                                log: DynamoDBTablesArea.changeLog)
        case .autoScaling(let target):
            if let setting = scalingSetting { return setting.problems().first }
            return model.autoScaling?[target] == nil ? "Auto scaling is already off for the \(target.words)." : nil
        case .replicaAutoScaling(let side):
            if let setting = scalingSetting { return setting.problems().first }
            return existingScaling == nil ? "Auto scaling is already off for the \(side.words)." : nil
        case .tags:
            return DynamoDBNaming.problems(tags: tags).first
        case .policy:
            if let problem = DynamoDBNaming.problem(policy: policyText) { return problem }
            if let arn = table.tableARN { return DynamoDBTableChangeRules.refusalOfPolicyChange(on: arn, log: DynamoDBTablesArea.changeLog) }
        case .stream, .tableClass:
            break
        }
        if let change { return DynamoDBTableChangeRules.refusal(of: change, to: table, log: DynamoDBTablesArea.changeLog) }
        return nil
    }

    /// The request PuggleDB sends, as text.
    var requestText: String {
        let name = table.tableName
        switch form {
        case .capacity, .createIndex, .stream, .encryption, .tableClass:
            guard let change else { return "" }
            return DynamoDBRequestText.text(of: DynamoDBUpdateTableRequest(tableName: name, change: change, billingMode: current.billingMode))
        case .timeToLive:
            return DynamoDBRequestText.text(of: DynamoDBUpdateTimeToLiveRequest(tableName: name, isEnabled: timeToLiveOn,
                                                                                 attributeName: timeToLiveAttribute.trimmingCharacters(in: .whitespaces)))
        case .autoScaling(let target):
            guard let setting = scalingSetting else { return DynamoDBRequestText.text(of: DynamoDBDeregisterScalableTargetRequest(target: target)) }
            return DynamoDBRequestText.text(of: DynamoDBRegisterScalableTargetRequest(target: target, minimum: setting.minimum, maximum: setting.maximum))
                + "\n\n" + DynamoDBRequestText.text(of: DynamoDBPutScalingPolicyRequest(target: target, setting: setting))
        case .replicaAutoScaling(let side):
            return DynamoDBRequestText.text(of: side.request(table: name, update: scalingSetting.map(DynamoDBAutoScalingUpdate.on) ?? .off))
        case .tags:
            let arn = table.tableARN ?? ""
            var parts: [String] = []
            let old = model.tags ?? []
            let removed = old.map(\.key).filter { key in !tags.contains { $0.key == key } }
            let changed = tags.filter { !old.contains($0) }
            if !removed.isEmpty { parts.append(DynamoDBRequestText.text(of: DynamoDBUntagResourceRequest(resourceARN: arn, tagKeys: removed))) }
            if !changed.isEmpty { parts.append(DynamoDBRequestText.text(of: DynamoDBTagResourceRequest(resourceARN: arn, tags: changed))) }
            return parts.isEmpty ? "No change." : parts.joined(separator: "\n\n")
        case .policy:
            return DynamoDBRequestText.text(of: DynamoDBPutResourcePolicyRequest(
                resourceARN: table.tableARN ?? "", policy: DynamoDBNaming.minified(policy: policyText) ?? policyText,
                expectedRevisionID: model.policy?.revisionID ?? DynamoDBPutResourcePolicyRequest.noPolicy, confirmRemoveSelfResourceAccess: removesOwnAccess))
        }
    }

    var canSend: Bool { problem == nil && !isSending }

    /// Sends the change; closes once DynamoDB has taken it.
    func go() async {
        guard canSend else { return }
        isSending = true
        refusal = nil
        let answer: String?
        switch form {
        case .capacity, .createIndex, .stream, .encryption, .tableClass:
            if let change { answer = await model.apply(change) } else { answer = "Nothing to change." }
        case .timeToLive:
            answer = await model.setTimeToLive(enabled: timeToLiveOn, attribute: timeToLiveAttribute)
        case .autoScaling(let target):
            answer = await model.setAutoScaling(scalingSetting, for: target)
        case .replicaAutoScaling(let side):
            answer = await model.setReplicaAutoScaling(side.request(table: table.tableName, update: scalingSetting.map(DynamoDBAutoScalingUpdate.on) ?? .off))
        case .tags:
            answer = await model.saveTags(tags)
        case .policy:
            answer = await model.savePolicy(DynamoDBNaming.minified(policy: policyText) ?? policyText, removingOwnAccess: removesOwnAccess)
        }
        isSending = false
        if let answer {
            refusal = answer
        } else {
            close()
        }
    }
}

/// Shows a table change's sheet over a window.
enum DynamoDBTableChangeSheet {
    static func present(_ state: DynamoDBTableChangeState, over window: NSWindow?) {
        RelationalSheet.present(state.actionTitle, over: window) { closer in
            state.close = { [weak state] in
                closer.close()
                if let state, DynamoDBTableChangeState.shown === state { DynamoDBTableChangeState.shown = nil }
            }
            DynamoDBTableChangeState.shown = state
            return DynamoDBTableChangeView(state: state)
        }
    }
}

/// A table change sheet's content.
struct DynamoDBTableChangeView: View {
    @Bindable var state: DynamoDBTableChangeState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "slider.horizontal.3").foregroundStyle(Theme.accent).accessibilityHidden(true)
                    Text(state.title).font(.db(15, .bold)).fixedSize(horizontal: false, vertical: true)
                }
                form
                if let problem = state.problem {
                    Label {
                        Text(problem).font(.db(12)).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning)
                    }
                    .accessibilityIdentifier("dynamoDBTableChangeProblem")
                }
                DisclosureGroup("Request") {
                    ScrollView {
                        Text(state.requestText)
                            .font(.code(11))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                    .frame(height: 140)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                }
                .font(.db(12))
                if let refusal = state.refusal {
                    Label {
                        Text(refusal).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                    }
                }
            }
            .padding(18)
            Divider()
            HStack(spacing: 8) {
                Button("Copy Request") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(state.requestText, forType: .string)
                }
                .help("Copy the request PuggleDB sends to AWS")
                Spacer()
                if state.isSending {
                    ProgressView().controlSize(.small)
                    Text("Asking DynamoDB…").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                Button("Cancel") { state.close() }
                    .keyboardShortcut(.cancelAction)
                Button(state.actionTitle) { Task { await state.go() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canSend)
            }
            .padding(14)
        }
        .frame(width: state.form == .policy ? 680 : 600)
    }

    // MARK: Forms

    @ViewBuilder private var form: some View {
        switch state.form {
        case .capacity: capacityForm
        case .createIndex: indexForm
        case .stream: streamForm
        case .encryption: DynamoDBKeyPicker(state: state.keyPicker, connection: state.model.connection)
        case .tableClass: classForm
        case .timeToLive: timeToLiveForm
        case .autoScaling, .replicaAutoScaling: scalingForm
        case .tags: tagsForm
        case .policy: policyForm
        }
    }

    private var capacityForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Capacity mode", selection: $state.billingMode) {
                Text("On-demand: pay per request").tag(DynamoDBBillingMode.onDemand)
                Text("Provisioned: read and write capacity units").tag(DynamoDBBillingMode.provisioned)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                if state.billingMode == .provisioned {
                    GridRow {
                        Text("").gridColumnAlignment(.trailing)
                        Text("Reads").font(.db(11)).foregroundStyle(Theme.textSecondary)
                        Text("Writes").font(.db(11)).foregroundStyle(Theme.textSecondary)
                    }
                    GridRow {
                        Text("“\(state.table.tableName)”:")
                        DynamoDBNumberField(value: $state.readUnits, label: "Read capacity units")
                        DynamoDBNumberField(value: $state.writeUnits, label: "Write capacity units")
                    }
                    ForEach(state.indexUnits.keys.sorted(), id: \.self) { index in
                        GridRow {
                            Text("“\(index)”:")
                            DynamoDBNumberField(value: Binding(get: { state.indexUnits[index]?.read ?? 1 },
                                                               set: { state.indexUnits[index]?.read = $0 }), label: "\(index) read capacity units")
                            DynamoDBNumberField(value: Binding(get: { state.indexUnits[index]?.write ?? 1 },
                                                               set: { state.indexUnits[index]?.write = $0 }), label: "\(index) write capacity units")
                        }
                    }
                } else if state.current.billingMode == .onDemand {
                    GridRow {
                        Text("Most reads a second:").gridColumnAlignment(.trailing)
                        DynamoDBOptionalNumberField(value: $state.maximumRead, placeholder: "No maximum", label: "Most read request units a second")
                    }
                    GridRow {
                        Text("Most writes a second:")
                        DynamoDBOptionalNumberField(value: $state.maximumWrite, placeholder: "No maximum", label: "Most write request units a second")
                    }
                }
            }
            .font(.db(12))
            Text(capacityNote).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var capacityNote: String {
        if state.billingMode == .onDemand, state.current.billingMode == .provisioned {
            return "DynamoDB allows 4 switches to on-demand in 24 hours. Auto scaling stays registered, and applies again if the table switches back."
        }
        if state.billingMode == .provisioned {
            return "Decreases: 4 at the start of a UTC day, then one an hour, 27 a day, for the table and each index apart. Increases are allowed any time."
        }
        return "An on-demand maximum caps the request units a second the table may use; leave it empty for none."
    }

    private var indexForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Name:").gridColumnAlignment(.trailing)
                    TextField("by-status", text: $state.indexName).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260)
                        .accessibilityLabel("Index name")
                }
                GridRow {
                    Text("Partition key:")
                    DynamoDBKeyAttributeField(name: $state.partitionName, type: $state.partitionType, label: "Index partition key")
                }
                GridRow {
                    Toggle("Sort key:", isOn: $state.hasSortKey).toggleStyle(.checkbox)
                    DynamoDBKeyAttributeField(name: $state.sortName, type: $state.sortType, label: "Index sort key").disabled(!state.hasSortKey)
                }
                GridRow {
                    Text("Projection:")
                    DynamoDBTableProjectionField(projection: $state.projection, included: $state.included)
                }
                if state.current.billingMode == .provisioned {
                    GridRow {
                        Text("Capacity:")
                        HStack(spacing: 6) {
                            DynamoDBNumberField(value: $state.newIndexRead, label: "Index read capacity units")
                            Text("reads,").foregroundStyle(Theme.textSecondary)
                            DynamoDBNumberField(value: $state.newIndexWrite, label: "Index write capacity units")
                            Text("writes").foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
            .font(.db(12))
            Text("DynamoDB fills a new index from the table’s items (backfilling) before it can be queried; a large table can take a while. It makes or deletes one index of a table at a time.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var streamForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Stream", selection: $state.streamType) {
                Text("Off").tag(DynamoDBStreamViewType?.none)
                ForEach(DynamoDBStreamViewType.allCases, id: \.self) { type in
                    Text(type.displayName).tag(DynamoDBStreamViewType?.some(type))
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Text("Turning a stream on makes a new one with a new ARN; its records are kept 24 hours. A stream’s view type can’t be changed: turn it off, then on again.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var classForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Table class", selection: $state.tableClass) {
                Text("Standard").tag(DynamoDBTableClass.standard)
                Text("Standard-IA: cheaper storage, dearer reads and writes").tag(DynamoDBTableClass.standardInfrequentAccess)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Text("DynamoDB allows 2 table class changes in 30 days.").font(.db(11)).foregroundStyle(Theme.textSecondary)
        }
    }

    private var timeToLiveForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.timeToLiveOn {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("Attribute:").gridColumnAlignment(.trailing)
                        TextField("expiresAt", text: $state.timeToLiveAttribute).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240)
                            .accessibilityLabel("Time to live attribute")
                    }
                }
                .font(.db(12))
                Text("DynamoDB deletes an item some time after the moment its Number attribute names, in seconds since 1970. Items without it are kept.")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("DynamoDB stops deleting expired items by “\(state.timeToLiveAttribute)”.").font(.db(12))
            }
            Text("DynamoDB takes one time to live change to a table an hour, and turning it on or off can take up to an hour.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var scalingForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Scale with use", isOn: $state.scalingOn).toggleStyle(.checkbox)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Minimum:").gridColumnAlignment(.trailing)
                    DynamoDBNumberField(value: $state.scalingMinimum, label: "Minimum capacity units")
                }
                GridRow {
                    Text("Maximum:")
                    DynamoDBNumberField(value: $state.scalingMaximum, label: "Maximum capacity units")
                }
                GridRow {
                    Text("Target utilization:")
                    HStack(spacing: 6) {
                        Slider(value: $state.scalingTarget, in: 20...90, step: 1).frame(width: 200).accessibilityLabel("Target utilization")
                        Text("\(Int(state.scalingTarget))%").font(.code(12)).frame(width: 40, alignment: .leading)
                    }
                }
                GridRow {
                    Text("")
                    Toggle("Never scale in", isOn: $state.scalingNoScaleIn).toggleStyle(.checkbox)
                }
            }
            .font(.db(12))
            .disabled(!state.scalingOn)
            Text("Application Auto Scaling keeps the consumed share of the capacity near the target by changing it between the minimum and the maximum. Decreases still count against DynamoDB’s daily ones.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if case .replicaAutoScaling(let side) = state.form {
                Text(side.isRead ? "Reads are each replica’s own: this changes \(side.region ?? "") only."
                                 : "Writes replicate, so DynamoDB sets write auto scaling the same in every replica’s region.")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var tagsForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach($state.tagRows) { $row in
                HStack(spacing: 6) {
                    TextField("Key", text: $row.key).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200).accessibilityLabel("Tag key")
                    TextField("Value", text: $row.value).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 260).accessibilityLabel("Tag value")
                    Button { state.tagRows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove the tag")
                        .accessibilityLabel("Remove the tag")
                }
            }
            Button("Add Tag") { state.tagRows.append(.init(key: "", value: "")) }
                .disabled(state.tagRows.count >= DynamoDBNaming.maxTags)
            Text("Up to 50 tags. Keys are up to 128 characters, values up to 256: letters, digits, spaces and + - = . _ : /.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary)
        }
    }

    private var policyForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $state.policyText)
                .font(.code(11.5))
                .frame(height: 260)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.fieldBorder))
                .accessibilityLabel("Policy")
            HStack {
                Text("\((DynamoDBNaming.minified(policy: state.policyText) ?? state.policyText).utf8.count.formatted()) of 20,480 bytes as sent")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Lay Out") { state.policyText = DynamoDBNaming.pretty(policy: state.policyText) }
            }
            Toggle("It may take away my own access to the table", isOn: $state.removesOwnAccess).toggleStyle(.checkbox)
                .help("DynamoDB refuses a policy that takes away the caller’s own access unless this is on")
            Text("DynamoDB checks the policy, then applies it within a few seconds; it takes another change 15 seconds later.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary)
        }
    }
}

/// One side of a global table's auto scaling, as UpdateTableReplicaAutoScaling sets it: the writes of the table or a
/// global index, the same in every region, or the reads of the table or an index in one replica's region.
struct DynamoDBReplicaScalingSide: Hashable {
    /// The replica's region, for reads; nil for writes.
    var region: String?
    /// The global index; nil for the table.
    var index: String?

    var isRead: Bool { region != nil }

    /// "writes of “orders”, in every region", "reads of the index “by-status” in eu-west-1".
    var words: String {
        let what = index.map { "the index “\($0)”" } ?? "the table"
        if let region { return "reads of \(what) in \(region)" }
        return "writes of \(what), in every region"
    }

    /// The side's auto scaling as read.
    func current(in scaling: DynamoDBTableAutoScaling?) -> DynamoDBAutoScalingSetting? {
        guard let scaling else { return nil }
        guard let region else { return index.map { scaling.write(ofIndex: $0) } ?? scaling.write }
        let replica = scaling.replica(in: region)
        return index.map { replica?.index(named: $0)?.read } ?? replica?.read
    }

    /// The request that makes the side `update`.
    func request(table: String, update: DynamoDBAutoScalingUpdate) -> DynamoDBUpdateTableReplicaAutoScalingRequest {
        switch (region, index) {
        case (nil, nil): DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: table, writes: update)
        case (nil, let index?): DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: table, indexWrites: [index: update])
        case (let region?, nil): DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: table, reads: [region: update])
        case (let region?, let index?): DynamoDBUpdateTableReplicaAutoScalingRequest(tableName: table, indexReads: [region: [index: update]])
        }
    }
}

// MARK: Fields the forms share

/// A whole number of 1 or more in a small field.
struct DynamoDBNumberField: View {
    @Binding var value: Int
    let label: String

    var body: some View {
        TextField(label, value: $value, format: .number.grouping(.never))
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(width: 90)
            .accessibilityLabel(label)
    }
}

/// A whole number that may be left empty.
struct DynamoDBOptionalNumberField: View {
    @Binding var value: Int?
    let placeholder: String
    let label: String

    var body: some View {
        TextField(placeholder, value: $value, format: .number.grouping(.never))
            .textFieldStyle(.roundedBorder)
            .font(.code(12))
            .frame(width: 120)
            .accessibilityLabel(label)
    }
}

/// A key attribute: its name and its type (String, Number or Binary).
struct DynamoDBKeyAttributeField: View {
    @Binding var name: String
    @Binding var type: DynamoDBValueType
    let label: String

    var body: some View {
        HStack(spacing: 6) {
            TextField("Attribute", text: $name).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200).accessibilityLabel(label + " attribute")
            Picker(label + " type", selection: $type) {
                ForEach([DynamoDBValueType.string, .number, .binary], id: \.self) { type in
                    Text(type.displayName).tag(type)
                }
            }
            .labelsHidden()
            .frame(width: 100)
        }
    }
}

/// An index's projection: all attributes, the keys only, or the keys and attributes named.
struct DynamoDBTableProjectionField: View {
    @Binding var projection: DynamoDBProjection.ProjectionType
    @Binding var included: String

    var body: some View {
        HStack(spacing: 6) {
            Picker("Projection", selection: $projection) {
                Text("All attributes").tag(DynamoDBProjection.ProjectionType.all)
                Text("Keys only").tag(DynamoDBProjection.ProjectionType.keysOnly)
                Text("Keys and…").tag(DynamoDBProjection.ProjectionType.include)
            }
            .labelsHidden()
            .frame(width: 140)
            if projection == .include {
                TextField("total, status", text: $included).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                    .accessibilityLabel("Attributes the index includes")
            }
        }
    }
}
