#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

extension DebugLaunchOptions {
    /// The module types' editors' launch options, for screenshots, applied after `-DBConnect` has opened a Redis
    /// connection (see `connectSampleRedis`):
    /// - `-DBRedisModuleKey name`: the editor for that key of the database, in a sheet over the window, as the Browser's
    ///   details panel shows it, sized `-DBRedisModuleSize 980x660`; `-DBRedisModuleFormat hex` (a format's id) picks
    ///   the Format menu's choice; `-DBRedisModuleType graphdata` shows it as a key of another type (`TYPE`'s name).
    /// - `-DBRedisModulePane name`: a pane, and what it shows: a stream's `groups` or `pending`; a JSON document's
    ///   `text`, or `-DBRedisModuleExpand reviews,stock` (members of the root, and `name[0]` for an item) with
    ///   `-DBRedisModuleSelect path`; a time series' `samples` or `rules`, or `-DBRedisModuleAggregation avg:10:min`; a
    ///   probabilistic key's action (`check`, `quantiles`, `top`…) run on `-DBRedisModuleInput 'a\nb'`; a vector set's
    ///   `search` (for elements like its first); an array's `filled`, `search` (for the input) or `aggregate`.
    static func applyRedisModuleTypesOptions(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        guard let name = defaults.string(forKey: "DBRedisModuleKey"), let session = connection.session else { return }
        let key = RedisKey(name)
        let reply = try? await session.send(RedisCommand("TYPE", RedisArgument(key.bytes)), database: database)
        let type = defaults.string(forKey: "DBRedisModuleType") ?? reply?.string ?? "none"
        let context = RedisKeyContext(connection: connection, database: database, key: key, type: RedisKeyType(rawValue: type))
        context.hostWindow = controller.window
        context.confirm = { [weak controller] risk, title, message, action in
            await controller?.confirm(risk, on: connection, title: title, message: message, action: action) ?? false
        }
        if let format = defaults.string(forKey: "DBRedisModuleFormat").flatMap(RedisValueFormat.init(rawValue:)) { context.format = format }
        let parts = (defaults.string(forKey: "DBRedisModuleSize") ?? "980x660").split(separator: "x").compactMap { Double($0) }
        let size = parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : CGSize(width: 980, height: 660)
        RedisModuleSheet.show("Value", over: controller.window) { closer in
            RedisModulePreview(context: context, close: closer.close)
                .frame(width: size.width, height: size.height)
        }
        // A busy Mac can take a while to read the key.
        for _ in 0..<500 {
            if let editor = RedisModuleTypeCommands.editor(for: context) as? any RedisModuleEditor, editor.phase != .loading { break }
            try? await Task.sleep(for: .milliseconds(30))
        }
        await dress(context)
    }

    /// Shows the pane the launch options ask for.
    private static func dress(_ context: RedisKeyContext) async {
        let pane = defaults.string(forKey: "DBRedisModulePane")?.lowercased()
        let input = (defaults.string(forKey: "DBRedisModuleInput") ?? "").replacingOccurrences(of: "\\n", with: "\n")
        switch RedisModuleTypeCommands.editor(for: context) {
        case let stream as RedisStreamModel:
            guard pane == "groups" || pane == "pending" else { return }
            await stream.show(.groups)
            if let group = stream.groups.first(where: { RedisKey($0.name).text == "fulfillment" }) ?? stream.groups.first {
                await stream.selectGroup(group.name)
            }
            if pane == "pending" { await stream.showGroupPane(.pending) }
        case let json as RedisJSONModel:
            if pane == "text" {
                await json.show(.text)
                return
            }
            for item in (defaults.string(forKey: "DBRedisModuleExpand") ?? "").split(separator: ",") {
                await json.expand(path(String(item)))
            }
            if let selected = defaults.string(forKey: "DBRedisModuleSelect") { json.selection = path(selected) }
        case let series as RedisTimeSeriesModel:
            if pane == "samples" { series.pane = .samples }
            if pane == "rules" { series.pane = .rules }
            let aggregation = (defaults.string(forKey: "DBRedisModuleAggregation") ?? "").split(separator: ":").map(String.init)
            if aggregation.count == 3, let kind = RedisTimeSeriesAggregation(name: aggregation[0]),
               let unit = RedisTimeSeriesModel.TimeUnit(rawValue: aggregation[2]) {
                series.aggregation = kind
                series.bucketText = aggregation[1]
                series.bucketUnit = unit
                await series.applyRange()
            }
        case let probabilistic as RedisProbabilisticModel:
            if let pane, let action = probabilistic.actions.first(where: { $0.rawValue.lowercased().hasPrefix(pane) }) { probabilistic.action = action }
            if !input.isEmpty, !probabilistic.action.changes {
                probabilistic.input = input
                await probabilistic.run()
            }
        case let vectors as RedisVectorSetModel:
            if let first = vectors.elements.first?.name {
                if pane == "search" {
                    await vectors.findSimilar(to: first)
                } else {
                    vectors.selection = [first]
                    await vectors.selectionChanged()
                }
            }
        case let array as RedisArrayModel:
            switch pane {
            case "filled":
                array.showsEmpty = false
                await array.showRange()
            case "search":
                array.pane = .search
                array.conditions = [RedisArrayModel.Condition(test: .contains, text: input.isEmpty ? "2" : input)]
                await array.search()
            case "aggregate":
                array.pane = .aggregate
                await array.aggregate()
            default:
                break
            }
        default:
            break
        }
    }

    /// A path written `reviews`, `stock.count` or `variants[0]`, from the root.
    private static func path(_ text: String) -> RedisJSONPath {
        var path = RedisJSONPath.root
        for part in text.split(separator: ".") {
            var name = Substring(part)
            var indexes: [Int] = []
            while let open = name.lastIndex(of: "["), name.hasSuffix("]"), let index = Int(name[name.index(after: open)..<name.index(before: name.endIndex)]) {
                indexes.insert(index, at: 0)
                name = name[..<open]
            }
            if !name.isEmpty, name != "$" { path = path.appending(member: String(name)) }
            for index in indexes { path = path.appending(index: index) }
        }
        return path
    }
}

/// A key's editor in a sheet, under a header like the Browser's (type, name and Done), for screenshots.
private struct RedisModulePreview: View {
    let context: RedisKeyContext
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(context.type.displayName.uppercased())
                    .font(.db(10, .bold))
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.accent.opacity(0.12)))
                Text(context.key.text).font(.code(13, .semibold)).lineLimit(1)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Theme.bar)
            Divider()
            RedisModuleTypeEditor(context: context)
        }
    }
}
#endif
