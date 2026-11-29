import AppKit
import PuggleDBKit
import SwiftUI

/// A Pub/Sub tab (Tools area): subscribe to channels, patterns, every channel or sharded channels; the subscriptions,
/// each with Unsubscribe; the messages as they arrive (as text or hex); the channels in use on the server; and a form to
/// publish, saying how many received the message.
struct RedisPubSubView: View {
    @Bindable var model: RedisPubSubModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, tool: "Pub/Sub") {
                status
            }
            Divider()
            subscribeBar
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
                Divider()
            }
            HSplitView {
                VStack(spacing: 0) {
                    if !model.status.subscriptions.isEmpty { subscriptions; Divider() }
                    messages
                    Divider()
                    messagesBar
                }
                .frame(minWidth: 380)
                RedisPubSubChannels(model: model)
                    .frame(minWidth: 200, idealWidth: 250, maxWidth: 360)
            }
            Divider()
            publishBar
        }
        .background(Theme.surface)
        .onAppear { if model.overview == nil { model.loadOverview() } }
    }

    private var status: some View {
        HStack(spacing: 5) {
            Circle().fill(model.isSubscribed ? Theme.success : Theme.textTertiary.opacity(0.5)).frame(width: 7, height: 7)
            Text(model.isSubscribed ? "Subscribed" : "Not Subscribed").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    // MARK: Subscribing

    private var subscribeBar: some View {
        PostgresToolFilterBar {
            Picker("Subscribe to", selection: $model.subscribeKind) {
                ForEach(RedisPubSubModel.SubscribeKind.allCases) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .fixedSize()
            .help("What to listen to: channels by name, channels matching a pattern, every channel, or sharded channels (Redis 7 and later)")
            TextField(model.subscribeKind.placeholder, text: $model.subscribeNames)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .disabled(model.subscribeKind == .everything)
                .onSubmit { Task { await model.subscribe() } }
            Button("Subscribe") { Task { await model.subscribe() } }
                .disabled(!model.canSubscribe)
            if model.isChanging { ProgressView().controlSize(.small) }
        }
    }

    private var subscriptions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(model.status.subscriptions) { subscription in
                    HStack(spacing: 4) {
                        Text(subscription.kind == .pattern ? (subscription.text == "*" ? "Every channel" : "Pattern") : subscription.kind.displayName)
                            .font(.db(10.5))
                            .foregroundStyle(Theme.textTertiary)
                        if !(subscription.kind == .pattern && subscription.text == "*") {
                            Text(subscription.text).font(.code(11)).foregroundStyle(Theme.textPrimary)
                        }
                        Button {
                            Task { await model.unsubscribe(subscription) }
                        } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .help("Unsubscribe")
                        .accessibilityLabel("Unsubscribe from \(subscription.text)")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Theme.selection.opacity(0.6)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(Theme.bar)
    }

    // MARK: Messages

    @ViewBuilder private var messages: some View {
        if model.messages.isEmpty {
            if model.isSubscribed {
                EmptyStateView(symbol: "tray", title: "No Messages Yet",
                               message: "Messages published to what you subscribed to show here as they arrive.")
            } else {
                EmptyStateView(symbol: "dot.radiowaves.left.and.right", title: "Not Subscribed",
                               message: "Subscribe to channels or patterns above to see the messages published to them. Every message passes through PuggleDB, so on a busy production server, subscribe to only what you need.")
            }
        } else {
            RedisRowTable(rows: model.messages, columns: columns, revision: model.revision &+ (model.showsHex ? 1 << 40 : 0),
                             copyText: { message in RedisToolFormat.text(message.payload, hex: model.showsHex) },
                             accessibilityLabel: "Messages received")
        }
    }

    private var columns: [RedisRowTableColumn<RedisPubSubMessage>] {
        let hex = model.showsHex
        let settings = app.settings
        var columns: [RedisRowTableColumn<RedisPubSubMessage>] = [
            RedisRowTableColumn(id: "time-" + settings.redisTimestampStyle, title: "Received", width: settings.redisTimestampWidth, minWidth: 70,
                              text: { settings.redisTimestamp($0.receivedAt) }, color: { _ in Theme.textSecondaryNS },
                              tooltip: { _ in "When PuggleDB received it (the server doesn’t say when it was published)" },
                              ascending: { $0.sequence < $1.sequence }),
            RedisRowTableColumn(id: "channel", title: "Channel", width: 150, minWidth: 60, isMonospaced: true, text: { RedisKey($0.channel).text },
                              ascending: { $0.channel.lexicographicallyPrecedes($1.channel) }),
            RedisRowTableColumn(id: "pattern", title: "Pattern", width: 90, minWidth: 40, isMonospaced: true, text: { $0.pattern.map { RedisKey($0).text } ?? "" },
                              color: { _ in Theme.textSecondaryNS }),
        ]
        if model.connection.isCluster {
            columns.append(RedisRowTableColumn(id: "node", title: "Node", width: 120, minWidth: 60, isMonospaced: true, text: { $0.node?.address ?? "" },
                                             color: { _ in Theme.textSecondaryNS }))
        }
        columns.append(RedisRowTableColumn(id: "message" + (hex ? "-hex" : ""), title: hex ? "Message (Hex)" : "Message", width: 420, minWidth: 100,
                                         isMonospaced: true, text: { RedisToolFormat.text($0.payload, hex: hex).replacingOccurrences(of: "\n", with: "⏎") },
                                         tooltip: { RedisToolFormat.text($0.payload, hex: hex) }))
        return columns
    }

    private var messagesBar: some View {
        PostgresStatusBar {
            Text(countText).monospacedDigit()
            Spacer()
            Picker("Show messages as", selection: $model.showsHex) {
                Text("Text").tag(false)
                Text("Hex").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .help("Show messages as text, or every byte in hex")
            BarButton(title: "Clear", symbol: "trash", help: "Clear the messages (the server isn’t touched)", isDisabled: model.messages.isEmpty) {
                model.clearMessages()
            }
        }
    }

    private var countText: String {
        let received = model.status.receivedCount
        var text = "\(RedisToolFormat.count(received)) \(received == 1 ? "message" : "messages") received"
        if received > model.messages.count, !model.messages.isEmpty { text += ", the newest \(RedisToolFormat.count(model.messages.count)) kept" }
        return text
    }

    // MARK: Publishing

    private var publishBar: some View {
        HStack(spacing: 8) {
            Text("Publish").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
            TextField("Channel", text: $model.publishChannel)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .frame(width: 170)
            TextField("Message", text: $model.publishMessage)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .onSubmit { Task { await model.publish() } }
            if model.supportsSharded {
                Toggle("Sharded", isOn: $model.publishesSharded)
                    .toggleStyle(.checkbox)
                    .font(.db(12))
                    .help("Publish to a sharded channel (SPUBLISH)")
            }
            Button("Publish") { Task { await model.publish() } }
                .disabled(!model.canPublish)
            if let result = model.publishResult {
                Label(result, systemImage: "checkmark.circle.fill")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.success)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bar)
    }
}

/// The server's channels in use: each with its subscribers, the pattern subscriptions, and sharded channels.
private struct RedisPubSubChannels: View {
    let model: RedisPubSubModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Channels in Use").font(.db(12, .semibold))
                Spacer()
                if model.isLoadingOverview { ProgressView().controlSize(.small) }
                IconButton(symbol: "arrow.clockwise", help: "Read the channels in use again (⌘R)", size: 22, iconSize: 11) { model.loadOverview() }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Theme.bar)
            Divider()
            if let problem = model.overviewProblem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).padding(10).fixedSize(horizontal: false, vertical: true)
            }
            if let overview = model.overview {
                List {
                    Section("Channels") {
                        if overview.channels.isEmpty {
                            Text("No channel has subscribers.").foregroundStyle(Theme.textTertiary)
                        }
                        ForEach(overview.channels) { channel in row(channel, kind: .channel) }
                    }
                    if model.supportsSharded {
                        Section("Sharded Channels") {
                            if overview.shardChannels.isEmpty {
                                Text("None in use.").foregroundStyle(Theme.textTertiary)
                            }
                            ForEach(overview.shardChannels) { channel in row(channel, kind: .shardChannel) }
                        }
                    }
                    Section {
                        Text(overview.patternCount == 1 ? "1 pattern subscription" : "\(overview.patternCount) pattern subscriptions")
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .listStyle(.inset)
                .font(.db(12))
            } else if model.overviewProblem == nil {
                Spacer()
            }
        }
    }

    private func row(_ channel: RedisPubSubOverview.Channel, kind: RedisPubSubKind) -> some View {
        HStack {
            Text(channel.text).font(.code(11.5)).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("\(channel.subscribers)").font(.db(11.5).monospacedDigit()).foregroundStyle(Theme.textSecondary)
                .help(channel.subscribers == 1 ? "1 subscriber" : "\(channel.subscribers) subscribers")
        }
        .contextMenu {
            Button("Subscribe to “\(channel.text)”") {
                Task { await model.subscribe([channel.name], kind: kind) }
            }
            Button("Publish to “\(channel.text)”") {
                model.publishChannel = channel.text
                model.publishesSharded = kind == .shardChannel
            }
        }
    }
}
