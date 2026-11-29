import Foundation

// MARK: Tutorials

/// A tutorial written in PuggleDB’s Markdown dialect, read into pages the app draws natively.
///
/// The dialect is Markdown’s headings, paragraphs, lists, quotes, tables, rules, emphasis, code, links and images
/// (by paths relative to the tutorial), plus:
/// - code fences whose info string is `redis`: runnable blocks with Run and Copy, an optional label after the language
///   (```` ```redis Make a few keys ````), and optional parameters in brackets, as the Workbench’s first line takes them
///   (```` ```redis:[run_confirmation=true] Load the data ```` or ```` ```redis [executable=false] ````);
/// - a line holding only `<!-- page -->`, which starts the next page (Markdown viewers show nothing for it);
/// - links into the app, `puggledb:<place>?name=value&…`, such as `puggledb:browser?pattern=user:*`.
///
/// The app writes and bundles the tutorials; nothing is fetched from anywhere.
public struct RedisTutorial: Hashable, Sendable {
    /// The line that starts a new page.
    public static let pageBreak = "<!-- page -->"

    /// The first page’s first heading (empty when there’s none).
    public var title: String
    public var pages: [RedisTutorialPage]

    public init(title: String, pages: [RedisTutorialPage]) {
        self.title = title
        self.pages = pages
    }

    /// Reads a tutorial.
    public init(markdown: String) {
        self = RedisTutorialParser.tutorial(markdown)
    }

    /// Every runnable block, page by page.
    public var codeBlocks: [RedisTutorialCodeBlock] {
        pages.flatMap { $0.codeBlocks }
    }
}

/// One page of a tutorial, between page breaks.
public struct RedisTutorialPage: Hashable, Sendable, Identifiable {
    /// The page’s position, from 0.
    public var id: Int
    /// Its first heading, or “Page n” when it has none.
    public var title: String
    public var blocks: [RedisTutorialBlock]

    public init(id: Int, title: String, blocks: [RedisTutorialBlock]) {
        self.id = id
        self.title = title
        self.blocks = blocks
    }

    /// Its runnable blocks, in order, those inside lists and quotes included.
    public var codeBlocks: [RedisTutorialCodeBlock] {
        func collect(_ blocks: [RedisTutorialBlock]) -> [RedisTutorialCodeBlock] {
            blocks.flatMap { block -> [RedisTutorialCodeBlock] in
                switch block {
                case .redis(let code): [code]
                case .list(_, _, let items): items.flatMap(collect)
                case .quote(let inner): collect(inner)
                default: []
                }
            }
        }
        return collect(blocks)
    }
}

/// A block of a page.
public indirect enum RedisTutorialBlock: Hashable, Sendable {
    /// A heading, level 1 to 6.
    case heading(level: Int, text: [RedisTutorialInline])
    case paragraph([RedisTutorialInline])
    /// A list: numbered from `start` when ordered; each item holds blocks.
    case list(ordered: Bool, start: Int, items: [[RedisTutorialBlock]])
    case quote([RedisTutorialBlock])
    /// Code in another language (or none), shown without Run.
    case code(language: String, text: String)
    /// Redis commands with Run and Copy.
    case redis(RedisTutorialCodeBlock)
    /// An image on a line of its own.
    case image(RedisTutorialImage)
    /// A table: its header cells and its rows’ cells.
    case table(header: [[RedisTutorialInline]], rows: [[[RedisTutorialInline]]])
    /// A horizontal rule.
    case rule
}

/// Text inside a block.
public indirect enum RedisTutorialInline: Hashable, Sendable {
    case text(String)
    case emphasis([RedisTutorialInline])
    case strong([RedisTutorialInline])
    case code(String)
    case link(text: [RedisTutorialInline], target: RedisTutorialLink)
    case image(RedisTutorialImage)
    /// A line break kept as written (two spaces or a backslash at the end of a line).
    case lineBreak

    /// The text without its formatting.
    public var plainText: String {
        switch self {
        case .text(let text), .code(let text): text
        case .emphasis(let inner), .strong(let inner): inner.map(\.plainText).joined()
        case .link(let text, _): text.map(\.plainText).joined()
        case .image(let image): image.alt
        case .lineBreak: "\n"
        }
    }
}

/// An image, by the path written (relative to the tutorial’s folder).
public struct RedisTutorialImage: Hashable, Sendable {
    public var path: String
    public var alt: String
    public var title: String?

    public init(path: String, alt: String, title: String? = nil) {
        self.path = path
        self.alt = alt
        self.title = title
    }

    /// Whether the path is an address on the network rather than a file of the tutorial (PuggleDB shows only
    /// tutorials’ own files, never fetching anything).
    public var isRemote: Bool {
        guard let colon = path.firstIndex(of: ":") else { return path.hasPrefix("//") }
        let scheme = path[..<colon]
        return !scheme.isEmpty && scheme.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." } && scheme.count > 1
    }
}

/// Where a link goes.
public enum RedisTutorialLink: Hashable, Sendable {
    /// A web page (`https:`, `http:`, `mailto:`), opened in the browser when clicked.
    case web(URL)
    /// Another file of the tutorial, or a part of this page (`#section`).
    case relative(String)
    /// A place in the app.
    case app(RedisTutorialAppLink)

    /// Reads a link’s target.
    public init(_ target: String) {
        let trimmed = target.trimmingCharacters(in: .whitespaces)
        if let app = RedisTutorialAppLink(trimmed) {
            self = .app(app)
        } else if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
            self = .web(url)
        } else {
            self = .relative(trimmed)
        }
    }
}

/// A place in the app a tutorial links to: `puggledb:<place>?name=value&…`.
public enum RedisTutorialAppLink: Hashable, Sendable {
    /// `puggledb:browser?pattern=user:*&type=hash`: the key list, filtered.
    case browser(pattern: String?, type: String?)
    /// `puggledb:workbench?script=…`: the Workbench, with a script to put in the editor.
    case workbench(script: String?)
    /// `puggledb:tutorial?id=…`: another tutorial.
    case tutorial(id: String)
    /// `puggledb:search?index=…`: Search, on an index.
    case search(index: String?)
    /// `puggledb:pubsub?channel=…`: Pub/Sub, subscribing to a channel.
    case pubSub(channel: String?)
    /// `puggledb:profiler`.
    case profiler
    /// `puggledb:analysis`: the database analysis.
    case analysis
    /// `puggledb:slowlog`.
    case slowLog
    /// `puggledb:helper?command=SET`: the Command Helper, on a command.
    case commandHelper(command: String?)
    /// A place this version of PuggleDB doesn’t know, kept as written.
    case other(place: String, parameters: [String: String])

    /// The link’s scheme.
    public static let scheme = "puggledb"

    /// Reads `puggledb:place?name=value&…` (percent escapes decoded); nil for other links.
    public init?(_ text: String) {
        guard text.lowercased().hasPrefix(Self.scheme + ":") else { return nil }
        var rest = Substring(text.dropFirst(Self.scheme.count + 1))
        while rest.hasPrefix("/") { rest = rest.dropFirst() }
        let parts = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let place = String(parts.first ?? "").lowercased()
        var parameters: [String: String] = [:]
        if parts.count > 1 {
            for pair in parts[1].split(separator: "&") {
                let nameValue = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let name = String(nameValue[0]).removingPercentEncoding ?? String(nameValue[0])
                let value = nameValue.count > 1 ? String(nameValue[1]).removingPercentEncoding ?? String(nameValue[1]) : ""
                parameters[name] = value
            }
        }
        switch place {
        case "browser", "keys": self = .browser(pattern: parameters["pattern"], type: parameters["type"])
        case "workbench": self = .workbench(script: parameters["script"])
        case "tutorial":
            guard let id = parameters["id"], !id.isEmpty else { self = .other(place: place, parameters: parameters); return }
            self = .tutorial(id: id)
        case "search": self = .search(index: parameters["index"])
        case "pubsub": self = .pubSub(channel: parameters["channel"])
        case "profiler": self = .profiler
        case "analysis": self = .analysis
        case "slowlog": self = .slowLog
        case "helper": self = .commandHelper(command: parameters["command"])
        default: self = .other(place: place, parameters: parameters)
        }
    }
}

/// A block of Redis commands in a tutorial, with Run and Copy.
public struct RedisTutorialCodeBlock: Hashable, Sendable {
    /// The label after the language, shown above the block.
    public var label: String?
    /// The commands as written.
    public var code: String
    /// The parameters in the fence’s brackets.
    public var parameters: RedisScriptParameters

    public init(label: String? = nil, code: String, parameters: RedisScriptParameters = RedisScriptParameters()) {
        self.label = label
        self.code = code
        self.parameters = parameters
    }

    /// Whether it has Run (`[executable=false]` leaves only Copy).
    public var isExecutable: Bool { parameters.executable != false }

    /// Whether Run asks first, because the block changes data (`[run_confirmation=true]`).
    public var needsConfirmation: Bool { parameters.runConfirmation == true }

    /// The commands, read as the Workbench reads them.
    public var script: RedisScript { RedisScript(code) }

    /// The options to run it with: the Workbench’s own, then the fence’s parameters, then any parameters line of the
    /// code itself.
    public func options(base: RedisWorkbenchOptions = RedisWorkbenchOptions()) -> RedisWorkbenchOptions {
        base.applying(parameters).applying(script.parameters)
    }

    /// What Copy puts on the pasteboard: the commands one per line, repeats written out, comments left out.
    public var copyText: String { script.expandedText }
}
