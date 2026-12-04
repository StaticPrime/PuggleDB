import AppKit
import PuggleDBKit
import SwiftUI

/// The inspector's Tips pane (Tools area): advice for the connection in front (`inspector.connection`), from what its
/// server reports, what the Browser shows and what Database Analysis finds. Unread tips come open and marked; a tip can
/// be hidden for good or snoozed for a while, and hidden ones listed again with Show Hidden.
struct RedisTipsPane: View {
    let inspector: RedisInspectorModel
    let app: AppModel
    @State private var expanded: Set<RedisRecommendationRule> = []
    @State private var collapsed: Set<RedisRecommendationRule> = []

    var body: some View {
        let tips = inspector.tips
        VStack(spacing: 0) {
            if let connection = inspector.connection {
                header(tips, connection)
                Divider()
                let entries = tips.entries
                if entries.isEmpty {
                    EmptyStateView(symbol: "lightbulb", title: "No Tips Yet",
                                   message: "Tips about “\(connection.name)” show here as PuggleDB notices them: when it connects, as you browse keys, and when you analyze a database.",
                                   buttonTitle: connection.session == nil ? nil : "Analyze Database") { analyze(connection) }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(entries) { entry in
                                RedisTipCard(recommendation: entry.recommendation, isUnread: !entry.isRead, isHidden: entry.isHidden,
                                             isExpanded: isExpanded(entry), toggle: { toggle(entry) },
                                             hide: { tips.setHidden(!entry.isHidden, entry.recommendation.rule) },
                                             snooze: { duration in tips.snooze(entry.recommendation.rule, for: duration) })
                            }
                        }
                        .padding(10)
                    }
                    Divider()
                    footer(connection)
                }
                if let problem = tips.saveProblem {
                    NoticeBar(text: problem)
                }
            } else {
                EmptyStateView(symbol: "lightbulb", title: "Tips", message: "Connect to a Redis server to see tips about how it’s used.")
            }
        }
        .background(Theme.canvas)
    }

    private func header(_ tips: RedisTipsModel, _ connection: RedisOpenConnection) -> some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(connection.color), size: 7)
            Text(connection.name).font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
            if tips.unreadCount > 0 {
                Text("\(tips.unreadCount) new")
                    .font(.db(10.5, .semibold))
                    .foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Theme.accentFill))
                    .accessibilityLabel("\(tips.unreadCount) unread tips")
            }
            Spacer(minLength: 6)
            if tips.hasHiddenEntries || tips.showsHidden {
                Toggle("Show Hidden", isOn: Binding(get: { tips.showsHidden }, set: { tips.showsHidden = $0 }))
                    .toggleStyle(.checkbox)
                    .font(.db(11))
                    .help("List the tips you hid, too")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(Theme.bar)
    }

    private func footer(_ connection: RedisOpenConnection) -> some View {
        HStack {
            Spacer()
            Button("Analyze Database") { analyze(connection) }
                .controlSize(.small)
                .disabled(connection.session == nil)
                .help("A Database Analysis of the database in front finds more tips")
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(Theme.bar)
    }

    /// Unread tips come open unless closed; read ones come closed unless opened.
    private func isExpanded(_ entry: RedisRecommendationState.Entry) -> Bool {
        let rule = entry.recommendation.rule
        return entry.isRead ? expanded.contains(rule) : !collapsed.contains(rule)
    }

    private func toggle(_ entry: RedisRecommendationState.Entry) {
        let rule = entry.recommendation.rule
        if isExpanded(entry) {
            expanded.remove(rule)
            collapsed.insert(rule)
        } else {
            expanded.insert(rule)
            collapsed.remove(rule)
        }
    }

    /// Opens the database in front's Database Analysis and starts a new report.
    private func analyze(_ connection: RedisOpenConnection) {
        guard let workspace = inspector.workspace, connection.session != nil else { return }
        let model = workspace.openAnalysis(in: connection, database: inspector.database ?? connection.profile.database)
        model.run()
    }
}

/// A tip: its title and what kind of change it asks for, and when open, what it means and what to do, with the key that
/// brought it up. In the Tips pane it can be hidden or snoozed; in a report, it's just read.
struct RedisTipCard: View {
    let recommendation: RedisRecommendation
    var isUnread = false
    var isHidden = false
    var isExpanded = true
    var toggle: (() -> Void)?
    var hide: (() -> Void)?
    var snooze: ((TimeInterval) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let toggle {
                    Button(action: toggle) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 12)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Close the tip" : "Open the tip")
                }
                Image(systemName: Self.symbol(recommendation.category))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel(recommendation.category.displayName)
                Text(recommendation.title)
                    .font(.db(12.5, isUnread ? .semibold : .medium))
                    .foregroundStyle(isHidden ? Theme.textTertiary : Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .onTapGesture { toggle?() }
                Spacer(minLength: 4)
                if isUnread {
                    Circle().fill(Theme.accent).frame(width: 7, height: 7).accessibilityLabel("Unread")
                }
            }
            if isExpanded {
                HStack(spacing: 4) {
                    PostgresBadge(text: recommendation.category.displayName, color: Theme.textSecondary)
                    ForEach(recommendation.changes.sorted { $0.rawValue < $1.rawValue }, id: \.self) { change in
                        PostgresBadge(text: change.displayName, color: change == .upgrade ? Theme.warning : Theme.accentText)
                    }
                }
                Text(recommendation.explanation)
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let key = recommendation.exampleKeyText {
                    HStack(spacing: 6) {
                        Text("For example").font(.db(11)).foregroundStyle(Theme.textTertiary)
                        Text(key).font(.code(11)).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.middle)
                            .textSelection(.enabled)
                        IconButton(symbol: "doc.on.doc", help: "Copy the key’s name", size: 20, iconSize: 10) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(key, forType: .string)
                        }
                    }
                }
                if hide != nil || snooze != nil {
                    HStack(spacing: 6) {
                        Spacer()
                        if let snooze, !isHidden {
                            Button("Snooze") { snooze(RedisTipsModel.snoozeDuration) }
                                .controlSize(.small)
                                .help("Take the tip off the list for a week; it comes back after that if it still applies")
                        }
                        if let hide {
                            Button(isHidden ? "Show" : "Hide", action: hide)
                                .controlSize(.small)
                                .help(isHidden ? "List the tip again" : "Take the tip off the list for good")
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(isUnread ? Theme.accent.opacity(0.45) : Theme.divider))
        .contextMenu {
            if let key = recommendation.exampleKeyText {
                Button("Copy Example Key") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(key, forType: .string)
                }
            }
            if let snooze, !isHidden {
                Button("Snooze for a Day") { snooze(24 * 3600) }
                Button("Snooze for a Week") { snooze(RedisTipsModel.snoozeDuration) }
            }
            if let hide {
                Button(isHidden ? "Show Tip" : "Hide Tip", action: hide)
            }
        }
        .accessibilityElement(children: .contain)
    }

    static func symbol(_ category: RedisRecommendationCategory) -> String {
        switch category {
        case .security: "lock.shield"
        case .performance: "gauge.with.dots.needle.67percent"
        case .memory: "memorychip"
        case .dataModel: "square.stack.3d.up"
        }
    }
}
