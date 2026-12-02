import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// What Fail Over… and Reboot Instance… ask before anything is sent: which reader takes over (or the one Aurora
/// picks), or which instance reboots and whether a writer hands its role to a reader first; what will happen; and the
/// exact request PuggleDB sends to Amazon RDS, to copy. Its button closes the sheet and asks to type the cluster's (or
/// the instance's) identifier before the request goes (`MySQLWindowController.confirmByTyping`).
@Observable
final class AuroraActionRequest {
    enum Kind {
        case failover
        case reboot
    }

    let kind: Kind
    let clusterID: String
    let region: String
    /// The readers a failover can go to, or every instance for a reboot.
    let choices: [AuroraActionChoice]
    /// The reader to fail over to (nil: the one Aurora picks), or the instance to reboot.
    var target: String?
    /// A reboot of the writer fails over first, so a reader takes the writer's role while it restarts.
    var withFailover = true
    /// The sheet showing a request now, for the self-test.
    static weak var shown: AuroraActionRequest?
    @ObservationIgnored var close: () -> Void = {}
    /// Goes on once the person clicked the sheet's button (the window asks to type, then starts it).
    @ObservationIgnored var proceed: (AuroraActionRequest) -> Void = { _ in }

    init(kind: Kind, clusterID: String, region: String, choices: [AuroraActionChoice], target: String? = nil) {
        self.kind = kind
        self.clusterID = clusterID
        self.region = region
        self.choices = choices
        self.target = target ?? (kind == .reboot ? choices.first { !$0.isWriter }?.id ?? choices.first?.id : nil)
    }

    /// Whether the instance chosen for a reboot is the writer.
    var targetIsWriter: Bool { choices.first { $0.id == target }?.isWriter == true }

    /// Whether the reboot fails over first.
    var forcesFailover: Bool { kind == .reboot && targetIsWriter && withFailover }

    var title: String {
        switch kind {
        case .failover: "Fail Over “\(clusterID)”"
        case .reboot: "Reboot an Instance of “\(clusterID)”"
        }
    }

    /// What will happen, in a few sentences.
    var consequences: String {
        switch kind {
        case .failover:
            return "The reader becomes the writer, and the writer restarts as a reader. Connections to both drop for up to a minute "
                + "(usually under 30 seconds), and open transactions on them are rolled back. PuggleDB reconnects to the new writer by itself."
        case .reboot:
            if forcesFailover {
                return "A reader takes over as the writer first, then the old writer restarts as a reader. Its connections drop, and open "
                    + "transactions on them are rolled back. PuggleDB reconnects to the new writer by itself."
            }
            return targetIsWriter
                ? "The writer restarts, so nothing can be written until it’s back, usually within a minute. Its connections drop, and open transactions on them are rolled back."
                : "The reader restarts. Its connections drop until it’s back, usually within a minute; the writer carries on."
        }
    }

    /// The request as PuggleDB sends it to Amazon RDS (its parameters, one a line).
    var requestText: String {
        switch kind {
        case .failover:
            return "Action=FailoverDBCluster\nDBClusterIdentifier=\(clusterID)" + (target.map { "\nTargetDBInstanceIdentifier=\($0)" } ?? "")
        case .reboot:
            return "Action=RebootDBInstance\nDBInstanceIdentifier=\(target ?? "")" + (forcesFailover ? "\nForceFailover=true" : "")
        }
    }

    /// The identifier to type: the cluster's for a failover, the instance's for a reboot.
    var nameToType: String { kind == .failover ? clusterID : (target ?? "") }

    var buttonTitle: String { kind == .failover ? "Fail Over…" : "Reboot…" }

    var canProceed: Bool { kind == .failover ? !choices.isEmpty : target != nil }

    /// The sheet's button: closes it, and asks to type before anything is sent.
    func go() {
        guard canProceed else { return }
        close()
        proceed(self)
    }
}

/// The Fail Over… and Reboot Instance… sheet.
struct AuroraActionSheet: View {
    @Bindable var request: AuroraActionRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
                Text(request.title).font(.db(15, .bold))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(request.kind == .failover ? "Fail over to:" : "Instance:").font(.db(12, .semibold))
                Picker(request.kind == .failover ? "Fail over to" : "Instance", selection: $request.target) {
                    if request.kind == .failover {
                        Text("The reader Aurora picks (the highest promotion tier, then the largest)").tag(String?.none)
                    }
                    ForEach(request.choices) { choice in
                        Text(choice.id + (choice.detail.isEmpty ? "" : " — " + choice.detail)).tag(Optional(choice.id))
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                if request.kind == .reboot, request.targetIsWriter {
                    Toggle("Fail over first, so a reader takes over as the writer while it restarts", isOn: $request.withFailover)
                        .toggleStyle(.checkbox)
                        .padding(.top, 4)
                }
            }
            Text(request.consequences)
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                Text("What PuggleDB sends to Amazon RDS in \(request.region), signed with the connection’s AWS keys:")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Text(request.requestText)
                    .font(.code(11.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
            }
            HStack {
                Button("Copy Request") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(request.requestText, forType: .string)
                }
                Spacer()
                Button("Cancel") { request.close() }
                    .keyboardShortcut(.cancelAction)
                Button(request.buttonTitle) { request.go() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!request.canProceed)
            }
        }
        .padding(18)
        .frame(width: 560)
    }
}
