import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The sheet of a change to a cluster or workgroup (`RedshiftClusterModel`): a form first when the change has choices
/// (Resize…'s node type, count and kind of resize; Change Capacity…'s base and maximum; Create Snapshot…'s name and how
/// long it's kept), then what the change does, interrupts and costs as the form says it now (`RedshiftClusterReview`),
/// the request PuggleDB sends, to read and copy, and for a change that ends sessions a field to type the cluster's
/// identifier in. Its button sends the request; AWS's refusal stays in the sheet, in AWS's words, so the form can be
/// changed and sent again.
@Observable
final class RedshiftClusterSheetState {
    enum Form {
        /// A change without choices: Pause…, Resume…, Reboot…, Cancel Resize….
        case review(RedshiftClusterReview)
        /// Resize…, from the sizes AWS offers.
        case resize(RedshiftResizeChoices)
        /// Change Capacity…, for the workgroup as it was read.
        case capacity(RedshiftAWSWorkgroup)
        /// Create Snapshot… for a provisioned cluster.
        case clusterSnapshot(RedshiftAWSCluster)
        /// Create Snapshot… for a Serverless namespace, and the workgroup the person is looking at.
        case serverlessSnapshot(namespace: String, workgroup: String?)
    }

    /// The sheet showing now, for the self-test.
    static weak var shown: RedshiftClusterSheetState?

    let form: Form
    let region: String

    // MARK: Resize…

    var nodeType = "" {
        didSet {
            guard nodeType != oldValue, case .resize(let choices) = form else { return }
            let counts = choices.options(for: nodeType).map(\.numberOfNodes)
            if !counts.contains(numberOfNodes) {
                numberOfNodes = counts.first { $0 >= choices.cluster.numberOfNodes } ?? counts.first ?? numberOfNodes
            }
            classicWhenElasticCant()
        }
    }
    var numberOfNodes = 0 {
        didSet { if numberOfNodes != oldValue { classicWhenElasticCant() } }
    }
    var isClassic = false

    // MARK: Change Capacity…

    var base = 0 {
        didSet {
            // A maximum below the base isn't offered: it's raised to the base.
            if let maximum, maximum < base { self.maximum = RedshiftCapacityChoices.maximums(base: base, current: nil).first }
        }
    }
    /// The maximum chosen; nil keeps a workgroup without one as it is.
    var maximum: Int?

    // MARK: Create Snapshot…

    var snapshotName = ""
    /// How long it's kept; nil until it's deleted.
    var retentionDays: Int?

    // MARK: Sending

    var typedName = ""
    private(set) var isSending = false
    /// AWS's refusal of the request, in its words.
    private(set) var refusal: String?

    @ObservationIgnored var close: () -> Void = {}
    /// Sends the request: nil once AWS has taken it, else AWS's refusal in a sentence.
    @ObservationIgnored var send: (RedshiftClusterSheetState) async -> String? = { _ in nil }

    init(form: Form, region: String, now: Date = Date()) {
        self.form = form
        self.region = region
        switch form {
        case .review:
            break
        case .resize(let choices):
            let suggested = choices.suggested
            nodeType = suggested?.nodeType ?? choices.cluster.nodeType
            numberOfNodes = suggested?.numberOfNodes ?? choices.cluster.numberOfNodes
            isClassic = !choices.elastic(nodeType: nodeType, count: numberOfNodes).isPossible
        case .capacity(let workgroup):
            base = workgroup.baseCapacity ?? 128
            maximum = workgroup.maxCapacity
        case .clusterSnapshot(let cluster):
            snapshotName = RedshiftSnapshotChoices.suggestedName(for: cluster.identifier, at: now)
        case .serverlessSnapshot(let namespace, _):
            snapshotName = RedshiftSnapshotChoices.suggestedName(for: namespace, at: now)
        }
    }

    /// An elastic resize that can't make the size chosen gives way to a classic one.
    private func classicWhenElasticCant() {
        guard case .resize(let choices) = form, !isClassic else { return }
        if !choices.elastic(nodeType: nodeType, count: numberOfNodes).isPossible { isClassic = true }
    }

    // MARK: What it does

    /// The sheet's title.
    var title: String {
        switch form {
        case .review(let review): review.title
        case .resize(let choices): "Resize the cluster “\(choices.cluster.identifier)”"
        case .capacity(let workgroup): "Change the capacity of “\(workgroup.name)”"
        case .clusterSnapshot(let cluster): "Create a snapshot of “\(cluster.identifier)”"
        case .serverlessSnapshot(let namespace, _): "Create a snapshot of “\(namespace)”"
        }
    }

    /// The sheet's button.
    var actionTitle: String {
        if let review { return review.actionTitle }
        switch form {
        case .review(let review): return review.actionTitle
        case .resize: return "Resize Cluster"
        case .capacity: return "Change Capacity"
        case .clusterSnapshot, .serverlessSnapshot: return "Create Snapshot"
        }
    }

    private var trimmedName: String { snapshotName.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why the form can't be sent as it is; nil when it can.
    var formProblem: String? {
        switch form {
        case .review:
            return nil
        case .resize(let choices):
            if nodeType == choices.cluster.nodeType, numberOfNodes == choices.cluster.numberOfNodes {
                return "Choose a size other than the cluster’s own."
            }
            guard choices.options.contains(where: { $0.nodeType == nodeType && $0.numberOfNodes == numberOfNodes }) else {
                return "AWS doesn’t offer \(RedshiftClusterText.nodes(numberOfNodes, nodeType)) for “\(choices.cluster.identifier)”."
            }
            if !isClassic, case .unavailable(let sentence) = choices.elastic(nodeType: nodeType, count: numberOfNodes) { return sentence }
            return nil
        case .capacity(let workgroup):
            if base != workgroup.baseCapacity, let problem = RedshiftCapacityChoices.baseProblem(base, in: region) { return problem }
            // The workgroup's own maximum, kept as it is, may be off AWS's steps; it may not be below the base.
            if let maximum, maximum != workgroup.maxCapacity || maximum < base,
               let problem = RedshiftCapacityChoices.maximumProblem(maximum, base: base) {
                return problem
            }
            if base == workgroup.baseCapacity, maximum == workgroup.maxCapacity {
                return "Choose a base or maximum capacity other than the workgroup’s own."
            }
            return nil
        case .clusterSnapshot, .serverlessSnapshot:
            if let problem = RedshiftAWSClient.snapshotNameProblem(trimmedName) { return problem }
            if let retentionDays, let problem = RedshiftSnapshotChoices.retentionProblem(retentionDays) { return problem }
            return nil
        }
    }

    /// What the change does, as the form says it now; nil while the form has a problem.
    var review: RedshiftClusterReview? {
        guard formProblem == nil else { return nil }
        switch form {
        case .review(let review):
            return review
        case .resize(let choices):
            return .resize(choices.cluster, to: RedshiftAWSResize(nodeType: nodeType, numberOfNodes: numberOfNodes, isClassic: isClassic), region: region)
        case .capacity(let workgroup):
            return .capacity(of: workgroup, base: base, max: maximum, region: region)
        case .clusterSnapshot(let cluster):
            return .clusterSnapshot(of: cluster, name: trimmedName, retentionDays: retentionDays, region: region)
        case .serverlessSnapshot(let namespace, let workgroup):
            return .serverlessSnapshot(of: namespace, workgroup: workgroup, name: trimmedName, retentionDays: retentionDays, region: region)
        }
    }

    /// The resize the form asks for, when it's a resize and can be sent.
    var resizeRequest: RedshiftAWSResize? {
        guard case .resize = form, formProblem == nil else { return nil }
        return RedshiftAWSResize(nodeType: nodeType, numberOfNodes: numberOfNodes, isClassic: isClassic)
    }

    /// The capacities the form changes (nil for one left as it is), when it's Change Capacity… and can be sent.
    var capacityRequest: (base: Int?, max: Int?)? {
        guard case .capacity(let workgroup) = form, formProblem == nil else { return nil }
        return (base == workgroup.baseCapacity ? nil : base, maximum == workgroup.maxCapacity ? nil : maximum)
    }

    /// The snapshot the form asks for, when it's Create Snapshot… and can be sent.
    var snapshotRequest: (name: String, retentionDays: Int?)? {
        switch form {
        case .clusterSnapshot, .serverlessSnapshot:
            return formProblem == nil ? (trimmedName, retentionDays) : nil
        default:
            return nil
        }
    }

    /// The identifier to type before a change that ends sessions; nil when a click is enough.
    var confirmName: String? { review?.confirmName }

    /// Whether the identifier has been typed, when it has to be.
    var isConfirmed: Bool { confirmName.map { typedName.trimmingCharacters(in: .whitespaces) == $0 } ?? true }

    var canSend: Bool { review != nil && isConfirmed && !isSending }

    /// The sheet's button: sends the request, and closes once AWS has taken it; AWS's refusal stays in the sheet.
    func go() async {
        guard canSend else { return }
        isSending = true
        refusal = nil
        let answer = await send(self)
        isSending = false
        if let answer {
            refusal = answer
        } else {
            close()
        }
    }
}

/// Shows a cluster's or workgroup's change sheet over a window.
enum RedshiftClusterSheet {
    static func present(_ state: RedshiftClusterSheetState, over window: NSWindow?) {
        RelationalSheet.present(state.actionTitle, over: window) { closer in
            state.close = { [weak state] in
                closer.close()
                if let state, RedshiftClusterSheetState.shown === state { RedshiftClusterSheetState.shown = nil }
            }
            RedshiftClusterSheetState.shown = state
            return RedshiftClusterSheetView(state: state)
        }
    }
}

/// The change sheet's content.
struct RedshiftClusterSheetView: View {
    @Bindable var state: RedshiftClusterSheetState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: state.review?.isDisruptive == true ? "exclamationmark.triangle.fill" : "server.rack")
                        .foregroundStyle(state.review?.isDisruptive == true ? Theme.warning : Theme.accent)
                        .accessibilityHidden(true)
                    Text(state.title).font(.db(15, .bold)).fixedSize(horizontal: false, vertical: true)
                }
                form
                if let review = state.review {
                    reviewSection(review)
                } else if let problem = state.formProblem {
                    Label {
                        Text(problem).font(.db(12)).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warning)
                    }
                }
                if let name = state.confirmName {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("To go on, type the cluster’s identifier, “\(name)”:").font(.db(12))
                        TextField(name, text: $state.typedName)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .frame(width: 280)
                            .accessibilityLabel("The cluster’s identifier, to confirm")
                    }
                }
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
                    guard let request = state.review?.request else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(request, forType: .string)
                }
                .disabled(state.review == nil)
                .help("Copy the request PuggleDB sends to AWS")
                Spacer()
                if state.isSending {
                    ProgressView().controlSize(.small)
                    Text("Asking AWS…").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                Button("Cancel") { state.close() }
                    .keyboardShortcut(.cancelAction)
                Button(state.actionTitle) { Task { await state.go() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canSend)
            }
            .padding(14)
        }
        .frame(width: 620)
    }

    // MARK: Forms

    @ViewBuilder private var form: some View {
        switch state.form {
        case .review:
            EmptyView()
        case .resize(let choices):
            resizeForm(choices)
        case .capacity(let workgroup):
            capacityForm(workgroup)
        case .clusterSnapshot, .serverlessSnapshot:
            snapshotForm
        }
    }

    private func resizeForm(_ choices: RedshiftResizeChoices) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Now: \(RedshiftClusterText.nodes(choices.cluster.numberOfNodes, choices.cluster.nodeType)). These are the sizes AWS offers for it:")
                .font(.db(12)).foregroundStyle(Theme.textSecondary)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Node type:").gridColumnAlignment(.trailing)
                    Picker("Node type", selection: $state.nodeType) {
                        ForEach(choices.nodeTypes, id: \.self) { type in
                            Text(type + (type == choices.cluster.nodeType ? " (its own)" : "")).tag(type)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }
                GridRow {
                    Text("Nodes:")
                    Picker("Nodes", selection: $state.numberOfNodes) {
                        ForEach(choices.options(for: state.nodeType), id: \.numberOfNodes) { option in
                            Text(Self.optionTitle(option)).tag(option.numberOfNodes)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 320)
                }
                GridRow {
                    Text("Resize:")
                    Picker("Resize", selection: $state.isClassic) {
                        Text("Elastic: usually about 10 minutes; connections are dropped briefly").tag(false)
                        Text("Classic: can take hours; it may be read-only meanwhile").tag(true)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
            }
            .font(.db(12))
            if let sentence = choices.elastic(nodeType: state.nodeType, count: state.numberOfNodes).sentence {
                Text(sentence).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// "4 nodes, about 34% of their storage used".
    static func optionTitle(_ option: RedshiftAWSNodeOption) -> String {
        let nodes = option.numberOfNodes == 1 ? "1 node" : "\(option.numberOfNodes) nodes"
        guard let percent = option.estimatedDiskUtilizationPercent else { return nodes }
        return nodes + ", about \(percent.formatted(.number.precision(.fractionLength(0...1))))% of their storage used"
    }

    private func capacityForm(_ workgroup: RedshiftAWSWorkgroup) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Base capacity:").gridColumnAlignment(.trailing)
                Picker("Base capacity", selection: $state.base) {
                    ForEach(RedshiftCapacityChoices.bases(in: state.region, current: workgroup.baseCapacity), id: \.self) { value in
                        Text("\(value) RPUs" + (value == workgroup.baseCapacity ? " (now)" : "")).tag(value)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }
            GridRow {
                Text("Maximum:")
                Picker("Maximum capacity", selection: $state.maximum) {
                    if workgroup.maxCapacity == nil { Text("None set (now)").tag(Int?.none) }
                    ForEach(RedshiftCapacityChoices.maximums(base: state.base, current: workgroup.maxCapacity), id: \.self) { value in
                        Text("\(value.formatted()) RPUs" + (value == workgroup.maxCapacity ? " (now)" : "")).tag(Int?.some(value))
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }
        }
        .font(.db(12))
    }

    private var snapshotForm: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("Name:").gridColumnAlignment(.trailing)
                TextField("Name", text: $state.snapshotName)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(12))
                    .frame(width: 320)
                    .accessibilityLabel("The snapshot’s name")
            }
            GridRow {
                Text("Keep it:")
                Picker("Keep it", selection: $state.retentionDays) {
                    ForEach(RedshiftSnapshotChoices.retentions, id: \.self) { days in
                        Text(RedshiftSnapshotChoices.retentionTitle(days)).tag(days)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }
        }
        .font(.db(12))
    }

    // MARK: What it does

    private func reviewSection(_ review: RedshiftClusterReview) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(review.summary).font(.db(12)).fixedSize(horizontal: false, vertical: true)
            Label {
                Text(review.interruption).font(.db(12)).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: review.isDisruptive ? "bolt.horizontal.circle" : "checkmark.circle")
                    .foregroundStyle(review.isDisruptive ? Theme.warning : Theme.success)
            }
            if let cost = review.cost {
                Label {
                    Text(cost).font(.db(12)).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "dollarsign.circle").foregroundStyle(Theme.textSecondary)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("What PuggleDB sends to \(review.service) in \(review.region), signed with the connection’s AWS keys:")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Text(review.request)
                    .font(.code(11.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
            }
        }
    }
}
