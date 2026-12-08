import AppKit
import PuggleDBKit
import SwiftUI

/// A change to a DAX cluster's nodes, as its sheet sets it up: how many nodes to add (DAX picks their Availability
/// Zones), how many to remove (DAX picks, or the person names the replicas), or which node to restart. `submit()` sends
/// it through DAX's management API (IncreaseReplicationFactor, DecreaseReplicationFactor, RebootNode).
@Observable
final class DynamoDBDAXChange: Identifiable {
    enum Kind: Equatable {
        case addNodes
        case removeNodes
        case reboot
    }

    let id = UUID()
    let kind: Kind
    let cluster: DynamoDBDAXCluster
    /// The number of nodes the cluster is to have.
    var newTotal: Int
    /// The nodes to remove, by ID; empty to let DAX choose.
    var nodesToRemove: Set<String> = []
    /// The node to restart.
    var nodeToReboot: String?
    private(set) var isSubmitting = false

    init(kind: Kind, cluster: DynamoDBDAXCluster) {
        self.kind = kind
        self.cluster = cluster
        let total = Self.total(cluster)
        switch kind {
        case .addNodes: newTotal = min(total + 1, DAXManagement.maximumNodes)
        case .removeNodes: newTotal = max(total - 1, 1)
        case .reboot: newTotal = total
        }
        nodeToReboot = cluster.managed?.nodes.first?.nodeID
    }

    /// How many nodes the cluster has now.
    static func total(_ cluster: DynamoDBDAXCluster) -> Int {
        cluster.managed.map { $0.totalNodes ?? $0.nodes.count } ?? 1
    }

    var total: Int { Self.total(cluster) }

    /// The numbers of nodes the cluster may be changed to.
    var choices: ClosedRange<Int> {
        switch kind {
        case .addNodes: min(total + 1, DAXManagement.maximumNodes)...DAXManagement.maximumNodes
        case .removeNodes: 1...max(total - 1, 1)
        case .reboot: total...total
        }
    }

    /// The nodes the person may name for removal: the replicas (the primary is DAX's to move).
    var removableNodes: [DAXManagedNode] {
        let primary = cluster.discovery?.nodes.first { $0.role == .leader }.flatMap(cluster.managedNode(for:))?.nodeID
        return (cluster.managed?.nodes ?? []).filter { $0.nodeID != primary }
    }

    var title: String {
        switch kind {
        case .addNodes: "Add Nodes to “\(cluster.name)”"
        case .removeNodes: "Remove Nodes from “\(cluster.name)”"
        case .reboot: "Reboot a Node of “\(cluster.name)”"
        }
    }

    /// What the change does, in a few sentences.
    var explanation: String {
        let nodeType = cluster.managed?.nodeType ?? "the cluster’s node type"
        switch kind {
        case .addNodes:
            let count = newTotal - total
            return "DAX adds \(count) read replica\(count == 1 ? "" : "s") of \(nodeType), each billed by the hour, in the Availability Zones it picks. "
                + "The cluster keeps serving while they’re added; their caches start empty."
        case .removeNodes:
            let count = total - newTotal
            return "DAX removes \(count) node\(count == 1 ? "" : "s"), "
                + (nodesToRemove.isEmpty ? "choosing which" : "the ones checked below")
                + ". Requests to them go to the other nodes; what they had cached is gone."
        case .reboot:
            return total == 1
                ? "The cluster’s only node restarts: the cluster can’t answer until it’s back, and its cache starts empty."
                : "The node restarts and its cache starts empty; the other nodes answer meanwhile. When it’s the primary, DAX makes another node the primary."
        }
    }

    /// Why the change can't be sent as it's set up; nil when it can.
    var problem: String? {
        switch kind {
        case .addNodes, .reboot:
            if kind == .reboot, nodeToReboot == nil { return "Choose the node to restart." }
            return nil
        case .removeNodes:
            let count = total - newTotal
            if !nodesToRemove.isEmpty, nodesToRemove.count != count {
                return "Check \(count) node\(count == 1 ? "" : "s"), or none to let DAX choose."
            }
            return nil
        }
    }

    var actionTitle: String {
        switch kind {
        case .addNodes:
            let count = newTotal - total
            return "Add \(count) Node" + (count == 1 ? "" : "s")
        case .removeNodes:
            let count = total - newTotal
            return "Remove \(count) Node" + (count == 1 ? "" : "s")
        case .reboot:
            return "Reboot Node"
        }
    }

    /// Sends the change; the cluster then follows it until it's available again.
    func submit() async {
        guard problem == nil, !isSubmitting else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        let name = cluster.name
        switch kind {
        case .addNodes:
            let count = newTotal - total
            await cluster.perform(DAXIncreaseReplicationFactorRequest(clusterName: name, newReplicationFactor: newTotal),
                                  describing: "Adding \(count) node\(count == 1 ? "" : "s") to \(name).")
        case .removeNodes:
            let count = total - newTotal
            let named = nodesToRemove.sorted()
            await cluster.perform(DAXDecreaseReplicationFactorRequest(clusterName: name, newReplicationFactor: newTotal, nodeIDsToRemove: named),
                                  describing: "Removing \(named.isEmpty ? "\(count) node\(count == 1 ? "" : "s")" : named.joined(separator: ", ")) from \(name).")
        case .reboot:
            guard let node = nodeToReboot else { return }
            await cluster.perform(DAXRebootNodeRequest(clusterName: name, nodeID: node), describing: "Rebooting \(node).")
        }
    }
}

/// The sheet for a change: the number of nodes (or the node), what it does, and the button that sends it.
struct DynamoDBDAXChangeSheet: View {
    @Bindable var change: DynamoDBDAXChange
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(change.title).font(.db(15, .bold))
            form
            Text(change.explanation).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if let problem = change.problem {
                Text(problem).font(.db(12)).foregroundStyle(Theme.warning)
            }
            HStack {
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button(change.actionTitle) {
                    Task {
                        await change.submit()
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(change.problem != nil || change.isSubmitting)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    @ViewBuilder private var form: some View {
        switch change.kind {
        case .addNodes, .removeNodes:
            HStack(spacing: 8) {
                Text("Nodes in the cluster:").font(.db(12.5))
                Stepper(value: $change.newTotal, in: change.choices) {
                    Text("\(change.newTotal)").font(.db(12.5, .semibold)).monospacedDigit()
                }
                Text("now \(change.total)").font(.db(12)).foregroundStyle(Theme.textTertiary)
            }
            if change.kind == .removeNodes, !change.removableNodes.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Remove these replicas (optional):").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    ForEach(change.removableNodes) { node in
                        Toggle(isOn: Binding(get: { change.nodesToRemove.contains(node.nodeID) },
                                             set: { if $0 { change.nodesToRemove.insert(node.nodeID) } else { change.nodesToRemove.remove(node.nodeID) } })) {
                            Text(node.nodeID + (node.availabilityZone.map { " · " + $0 } ?? "")).font(.code(12))
                        }
                    }
                }
            }
        case .reboot:
            Picker("Node:", selection: $change.nodeToReboot) {
                ForEach(change.cluster.managed?.nodes ?? []) { node in
                    Text(node.nodeID + (node.availabilityZone.map { " · " + $0 } ?? "")).tag(Optional(node.nodeID))
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 320)
        }
    }
}
