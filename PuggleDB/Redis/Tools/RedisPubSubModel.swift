import AppKit
import Observation
import PuggleDBKit

/// A Pub/Sub tab's state (Tools area): the channels and patterns subscribed to, on connections of its own
/// (`RedisPubSubSubscriber`); the messages received, the newest 5,000 kept; publishing; and the server's channels in
/// use, with how many subscribe to each.
///
/// Subscriptions are by channel name (`SUBSCRIBE`), by pattern (`PSUBSCRIBE`; "every channel" is the pattern `*`), or
/// on Redis 7 and later by sharded channel (`SSUBSCRIBE`). They last until unsubscribed, the tab closes or the
/// connection goes; closing the tab, disconnecting or quitting while subscribed asks first.
@Observable
final class RedisPubSubModel: RedisTabModel {
    /// What the subscribe form subscribes to.
    enum SubscribeKind: String, CaseIterable, Identifiable {
        case everything, channel, pattern, shardChannel
        var id: Self { self }

        var title: String {
            switch self {
            case .everything: "Every Channel"
            case .channel: "Channel"
            case .pattern: "Pattern"
            case .shardChannel: "Sharded Channel"
            }
        }

        var placeholder: String {
            switch self {
            case .everything: "All channels (the pattern *)"
            case .channel: "Channel names, separated by spaces"
            case .pattern: "Patterns such as news.* or user:?:events"
            case .shardChannel: "Sharded channel names, separated by spaces"
            }
        }
    }

    let connection: RedisOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?

    // MARK: Subscribing

    var subscribeKind = SubscribeKind.everything
    var subscribeNames = ""
    /// The subscriptions the server confirmed, and the messages count.
    private(set) var status = RedisPubSubStatus()
    /// The messages kept, oldest first.
    private(set) var messages: [RedisPubSubMessage] = []
    /// Bumped whenever `messages` changes.
    private(set) var revision = 0
    /// Whether messages show as hex rather than text.
    var showsHex = false
    private(set) var isChanging = false
    /// Why a subscription or a publish failed.
    var problem: String?

    // MARK: Publishing

    var publishChannel = ""
    var publishMessage = ""
    var publishesSharded = false
    /// What the last publish did: "Received by 2 subscribers."
    private(set) var publishResult: String?
    private(set) var isPublishing = false

    // MARK: Channels in use

    private(set) var overview: RedisPubSubOverview?
    private(set) var overviewProblem: String?
    private(set) var isLoadingOverview = false

    @ObservationIgnored private var subscriber: RedisPubSubSubscriber?
    @ObservationIgnored private var subscriberSession: ObjectIdentifier?
    @ObservationIgnored private var updates: Task<Void, Never>?
    @ObservationIgnored private var lastSequence = 0

    init(connection: RedisOpenConnection) {
        self.connection = connection
    }

    /// Whether the server has confirmed any subscription.
    var isSubscribed: Bool { status.isSubscribed }

    /// Whether sharded channels can be used: Redis 7.0 and later.
    var supportsSharded: Bool { connection.capabilities.shardedPubSub }

    /// Whether the subscribe form has something to subscribe to.
    var canSubscribe: Bool {
        guard connection.session != nil, !isChanging else { return false }
        if subscribeKind == .shardChannel && !supportsSharded { return false }
        if subscribeKind == .everything { return !status.listensToEverything }
        return !subscribeNames.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var canPublish: Bool { connection.session != nil && !isPublishing && !publishChannel.isEmpty }

    // MARK: Subscribing

    /// Fills the subscribe form with a channel's name (a tutorial's link to a channel), leaving it to the person to
    /// subscribe; the subscriptions there are kept.
    func fillSubscribeForm(channel: String) {
        subscribeKind = .channel
        subscribeNames = channel
        problem = nil
    }

    /// Subscribes to what the form says.
    func subscribe() async {
        guard canSubscribe else { return }
        let names: [Data]
        let kind: RedisPubSubKind
        switch subscribeKind {
        case .everything:
            names = [Data("*".utf8)]
            kind = .pattern
        case .channel, .pattern, .shardChannel:
            names = subscribeNames.split(whereSeparator: { $0 == " " || $0 == "\t" }).map { Data($0.utf8) }
            kind = subscribeKind == .channel ? .channel : subscribeKind == .pattern ? .pattern : .shardChannel
        }
        await subscribe(names, kind: kind)
        if problem == nil { subscribeNames = "" }
    }

    /// Subscribes to channels, patterns or sharded channels.
    func subscribe(_ names: [Data], kind: RedisPubSubKind) async {
        guard let subscriber = currentSubscriber() else { return }
        isChanging = true
        defer { isChanging = false }
        problem = nil
        do {
            try await subscriber.subscribe(names, kind: kind)
        } catch is CancellationError {
        } catch {
            if connection.noteFailure(error) { return }
            problem = RedisToolError.message(error)
        }
    }

    /// Ends one subscription.
    func unsubscribe(_ subscription: RedisPubSubSubscription) async {
        guard let subscriber else { return }
        isChanging = true
        defer { isChanging = false }
        do {
            try await subscriber.unsubscribe([subscription.name], kind: subscription.kind)
        } catch is CancellationError {
        } catch {
            if connection.noteFailure(error) { return }
            problem = RedisToolError.message(error)
        }
    }

    /// Ends every subscription, closing the tab's connections (the messages stay).
    func unsubscribeFromAll() {
        guard let subscriber else { return }
        status.subscriptions = []
        Task { await subscriber.close() }
    }

    /// Empties the list of messages (the server isn't touched).
    func clearMessages() {
        subscriber?.clear()
        messages = []
        revision &+= 1
    }

    /// The session's subscriber, made the first time (and again after a reconnect, the old one's connections being gone).
    private func currentSubscriber() -> RedisPubSubSubscriber? {
        guard let session = connection.session else { return nil }
        if let subscriber, subscriberSession == ObjectIdentifier(session) { return subscriber }
        if let old = subscriber { Task { await old.close() } }
        let name = RedisToolFormat.clientNamePrefix(connection.profile) + "-pubsub"
        let fresh = RedisPubSubSubscriber(session: session, connectionName: name)
        subscriber = fresh
        subscriberSession = ObjectIdentifier(session)
        lastSequence = 0
        follow(fresh)
        return fresh
    }

    private func follow(_ subscriber: RedisPubSubSubscriber) {
        updates?.cancel()
        let stream = subscriber.updates()
        updates = Task { [weak self] in
            for await status in stream {
                guard let self, self.subscriber === subscriber else { return }
                self.apply(status, from: subscriber)
            }
        }
    }

    private func apply(_ status: RedisPubSubStatus, from subscriber: RedisPubSubSubscriber) {
        let wasSubscribed = self.status.isSubscribed
        self.status = status
        if let problem = status.problem, problem != self.problem { self.problem = problem }
        let fresh = subscriber.messages(after: lastSequence)
        if let last = fresh.last {
            messages.append(contentsOf: fresh)
            if messages.count > RedisPubSubSubscriber.capacity { messages.removeFirst(messages.count - RedisPubSubSubscriber.capacity) }
            lastSequence = last.sequence
            revision &+= 1
        }
        if wasSubscribed != status.isSubscribed { loadOverview() }
    }

    // MARK: Publishing

    /// Publishes the form's message to its channel (sharded, when asked), and says how many received it.
    func publish() async {
        guard canPublish, let session = connection.session else { return }
        isPublishing = true
        defer { isPublishing = false }
        problem = nil
        publishResult = nil
        let channel = Data(publishChannel.utf8)
        let message = Data(publishMessage.utf8)
        do {
            let receivers = publishesSharded && supportsSharded
                ? try await RedisPubSub.publishSharded(message, to: channel, session: session)
                : try await RedisPubSub.publish(message, to: channel, session: session)
            let count = receivers == 1 ? "1 subscriber" : "\(RedisToolFormat.count(receivers)) subscribers"
            publishResult = connection.isCluster ? "Received by \(count) on the node that took it." : "Received by \(count)."
            publishMessage = ""
        } catch is CancellationError {
        } catch {
            if connection.noteFailure(error) { return }
            problem = RedisToolError.message(error)
        }
    }

    // MARK: Channels in use

    /// Reads the channels with subscribers, pattern subscriptions and sharded channels in use.
    func loadOverview() {
        guard let session = connection.session, !isLoadingOverview else { return }
        isLoadingOverview = true
        Task {
            defer { isLoadingOverview = false }
            do {
                overview = try await RedisPubSub.overview(session: session)
                overviewProblem = nil
            } catch is CancellationError {
            } catch {
                if connection.noteFailure(error) { return }
                overviewProblem = RedisToolError.message(error)
            }
        }
    }

    // MARK: The tab

    /// Refresh: reads the channels in use again.
    func refresh() {
        loadOverview()
    }

    /// The tab is closing: every subscription ends and its connections close.
    func close() {
        updates?.cancel()
        updates = nil
        if let subscriber { Task { await subscriber.close() } }
        subscriber = nil
    }
}
