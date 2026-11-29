import Foundation
import Testing
@testable import PuggleDBKit

/// PuggleDB’s tutorial dialect read into pages: Markdown’s blocks and text, runnable Redis blocks with labels and
/// parameters, page breaks, links into the app, and images by relative path.
@Suite("Redis tutorials", .timeLimit(.minutes(1)))
struct RedisTutorialTests {
    /// A small tutorial written for these tests.
    static let sample = """
        # Counting visits

        Redis keeps a **counter** in a string key. `INCR` adds one and
        answers with the new value.

        ```redis Count three visits
        // Each INCR adds one.
        3 INCR visits:home
        GET visits:home
        ```

        Find them in the [key list](puggledb:browser?pattern=visits:*&type=string).

        ![A chart of visits](images/visits.png "Visits")

        <!-- page -->

        ## Clearing up

        > Deleting keys can’t be undone.

        1. Look at what’s there.
        2. Delete it:

           ```redis:[run_confirmation=true] Delete the counter
           DEL visits:home
           ```

        - Read about [INCR](https://example.com/incr).
        - Back to [the first page](#counting-visits).

        | Command | What it does |
        |---|:---:|
        | `INCR` | Adds one |
        | `DEL` | Deletes keys \\| values |

        ```redis [executable=false] Only to read
        FLUSHALL
        ```

        ```json
        {"not": "redis"}
        ```

        ---
        """

    @Test("A tutorial reads into its pages, each titled by its first heading: catches the page break shown as text")
    func pages() {
        let tutorial = RedisTutorial(markdown: Self.sample)
        #expect(tutorial.title == "Counting visits")
        #expect(tutorial.pages.map(\.title) == ["Counting visits", "Clearing up"])
        #expect(tutorial.pages.map(\.id) == [0, 1])
        #expect(tutorial.codeBlocks.count == 3)
    }

    @Test("The first page holds a heading, formatted text, a runnable block, an in-app link and an image: catches inline formatting lost")
    func firstPage() throws {
        let page = RedisTutorial(markdown: Self.sample).pages[0]
        #expect(page.blocks.count == 5)
        #expect(page.blocks[0] == .heading(level: 1, text: [.text("Counting visits")]))
        #expect(page.blocks[1] == .paragraph([.text("Redis keeps a "), .strong([.text("counter")]), .text(" in a string key. "), .code("INCR"),
                                              .text(" adds one and answers with the new value.")]))
        guard case .redis(let block) = page.blocks[2] else { Issue.record("no runnable block"); return }
        #expect(block.label == "Count three visits")
        #expect(block.isExecutable && !block.needsConfirmation)
        #expect(block.code == "// Each INCR adds one.\n3 INCR visits:home\nGET visits:home")
        #expect(block.copyText == "INCR visits:home\nINCR visits:home\nINCR visits:home\nGET visits:home")
        #expect(block.script.executionCount == 4)
        #expect(page.blocks[3] == .paragraph([.text("Find them in the "),
                                              .link(text: [.text("key list")], target: .app(.browser(pattern: "visits:*", type: "string"))),
                                              .text(".")]))
        #expect(page.blocks[4] == .image(RedisTutorialImage(path: "images/visits.png", alt: "A chart of visits", title: "Visits")))
    }

    @Test("The second page holds a quote, lists with a block inside an item, links, a table, a copy-only block, other code and a rule: catches nested blocks dropped")
    func secondPage() throws {
        let blocks = RedisTutorial(markdown: Self.sample).pages[1].blocks
        #expect(blocks.count == 8)
        #expect(blocks[0] == .heading(level: 2, text: [.text("Clearing up")]))
        #expect(blocks[1] == .quote([.paragraph([.text("Deleting keys can’t be undone.")])]))
        guard case .list(true, 1, let steps) = blocks[2] else { Issue.record("no numbered list"); return }
        #expect(steps.count == 2)
        #expect(steps[0] == [.paragraph([.text("Look at what’s there.")])])
        #expect(steps[1].first == .paragraph([.text("Delete it:")]))
        guard case .redis(let delete)? = steps[1].last else { Issue.record("the block inside the item was lost"); return }
        #expect(delete.needsConfirmation)
        #expect(delete.label == "Delete the counter")
        #expect(delete.code == "DEL visits:home")
        #expect(blocks[3] == .list(ordered: false, start: 1, items: [
            [.paragraph([.text("Read about "), .link(text: [.text("INCR")], target: .web(URL(string: "https://example.com/incr")!)), .text(".")])],
            [.paragraph([.text("Back to "), .link(text: [.text("the first page")], target: .relative("#counting-visits")), .text(".")])],
        ]))
        #expect(blocks[4] == .table(header: [[.text("Command")], [.text("What it does")]],
                                    rows: [[[.code("INCR")], [.text("Adds one")]], [[.code("DEL")], [.text("Deletes keys | values")]]]))
        guard case .redis(let readOnly) = blocks[5] else { Issue.record("no copy-only block"); return }
        #expect(!readOnly.isExecutable)
        #expect(readOnly.label == "Only to read")
        #expect(blocks[6] == .code(language: "json", text: "{\"not\": \"redis\"}"))
        #expect(blocks[7] == .rule)
    }

    @Test("A page break inside a code block is code, and empty pages are dropped: catches a block split across pages")
    func pageBreaks() {
        let tutorial = RedisTutorial(markdown: "# One\n```\n<!-- page -->\n```\n<!--PAGE-->\n\n<!-- page -->\n# Two\n<!-- page -->\n")
        #expect(tutorial.pages.count == 2)
        #expect(tutorial.pages[0].blocks.last == .code(language: "", text: "<!-- page -->"))
        #expect(tutorial.pages[1].title == "Two")
        let untitled = RedisTutorial(markdown: "Just text.\n<!-- page -->\nMore text.")
        #expect(untitled.title == "")
        #expect(untitled.pages.map(\.title) == ["Page 1", "Page 2"])
        #expect(RedisTutorial(markdown: "").pages.isEmpty)
    }

    @Test("In-app links name a place and its settings, percent escapes decoded: catches a Browser link losing its pattern", arguments: [
        ("puggledb:browser?pattern=user:*", RedisTutorialAppLink.browser(pattern: "user:*", type: nil)),
        ("puggledb://keys?type=hash", .browser(pattern: nil, type: "hash")),
        ("puggledb:workbench?script=GET%20a%0AGET%20b", .workbench(script: "GET a\nGET b")),
        ("puggledb:workbench", .workbench(script: nil)),
        ("puggledb:tutorial?id=json-basics", .tutorial(id: "json-basics")),
        ("puggledb:search?index=products", .search(index: "products")),
        ("puggledb:pubsub?channel=news", .pubSub(channel: "news")),
        ("PUGGLEDB:Profiler", .profiler),
        ("puggledb:analysis", .analysis),
        ("puggledb:slowlog", .slowLog),
        ("puggledb:helper?command=SET", .commandHelper(command: "SET")),
        ("puggledb:tutorial", .other(place: "tutorial", parameters: [:])),
        ("puggledb:somewhere?x=1&y", .other(place: "somewhere", parameters: ["x": "1", "y": ""])),
    ])
    func appLinks(_ text: String, _ link: RedisTutorialAppLink) {
        #expect(RedisTutorialAppLink(text) == link)
        #expect(RedisTutorialLink(text) == .app(link))
    }

    @Test("Other links are web pages or the tutorial’s own files")
    func otherLinks() {
        #expect(RedisTutorialLink("https://example.com/a") == .web(URL(string: "https://example.com/a")!))
        #expect(RedisTutorialLink("mailto:pug@example.com") == .web(URL(string: "mailto:pug@example.com")!))
        #expect(RedisTutorialLink("../json/intro.md") == .relative("../json/intro.md"))
        #expect(RedisTutorialAppLink("https://example.com") == nil)
    }

    @Test("Images on the network are marked, so the app never fetches them: catches a tutorial calling home")
    func remoteImages() {
        #expect(RedisTutorialImage(path: "https://example.com/a.png", alt: "").isRemote)
        #expect(RedisTutorialImage(path: "//example.com/a.png", alt: "").isRemote)
        #expect(!RedisTutorialImage(path: "images/a.png", alt: "").isRemote)
        #expect(!RedisTutorialImage(path: "_assets/a b.png", alt: "").isRemote)
    }

    @Test("Text formatting: nested emphasis, underscores inside words, escapes, code spans, autolinks and line breaks: catches snake_case words turned italic")
    func inlines() {
        #expect(RedisTutorialInlineParser.parse("a ***b*** c") == [.text("a "), .strong([.emphasis([.text("b")])]), .text(" c")])
        #expect(RedisTutorialInlineParser.parse("snake_case_word and _em_") == [.text("snake_case_word and "), .emphasis([.text("em")])])
        #expect(RedisTutorialInlineParser.parse(#"\*not\* *yes*"#) == [.text("*not* "), .emphasis([.text("yes")])])
        #expect(RedisTutorialInlineParser.parse("use `KEYS *` rarely") == [.text("use "), .code("KEYS *"), .text(" rarely")])
        #expect(RedisTutorialInlineParser.parse("see <https://example.com>") == [.text("see "), .link(text: [.text("https://example.com")],
                                                                                                     target: .web(URL(string: "https://example.com")!))])
        #expect(RedisTutorialInlineParser.parse("one  \ntwo\nthree") == [.text("one"), .lineBreak, .text("two three")])
        #expect(RedisTutorialInlineParser.parse("a * b") == [.text("a * b")])
        #expect(RedisTutorialInlineParser.parse("[**bold** link](puggledb:analysis)") == [.link(text: [.strong([.text("bold")]), .text(" link")],
                                                                                              target: .app(.analysis))])
        #expect(RedisTutorialInline.strong([.text("a"), .code("b")]).plainText == "ab")
    }

    @Test("A block’s options are the Workbench’s, then the fence’s parameters, then the code’s own first line")
    func options() {
        let block = RedisTutorialCodeBlock(label: nil, code: "[pipeline=7]\nPING", parameters: RedisScriptParameters(resultsMode: .group, batchSize: 2))
        let options = block.options(base: RedisWorkbenchOptions(batchSize: 5, replyMode: .raw))
        #expect(options.resultsMode == .group)
        #expect(options.batchSize == 7)
        #expect(options.replyMode == .raw)
        #expect(block.copyText == "PING")
    }

    @Test("Fences other than redis stay code, and redis needs to be the whole language: catches redisearch fences given a Run button")
    func fences() {
        let blocks = RedisTutorial(markdown: "```redisearch\nFT.SEARCH\n```\n~~~redis\nPING\n~~~\n````\n```\n````").pages[0].blocks
        #expect(blocks[0] == .code(language: "redisearch", text: "FT.SEARCH"))
        guard case .redis(let block) = blocks[1] else { Issue.record("a tilde fence wasn’t read"); return }
        #expect(block.code == "PING" && block.label == nil)
        #expect(blocks[2] == .code(language: "", text: "```"))
    }

    @Test("Lists nest by indentation and items continue on unindented lines; headings drop closing hashes: catches a nested list flattened")
    func nesting() {
        let blocks = RedisTutorial(markdown: "## Steps ##\n- one\n  - nested a\n  - nested b\n- two\ncontinued lazily\n\n3) three\n4) four").pages[0].blocks
        #expect(blocks[0] == .heading(level: 2, text: [.text("Steps")]))
        #expect(blocks[1] == .list(ordered: false, start: 1, items: [
            [.paragraph([.text("one")]), .list(ordered: false, start: 1, items: [[.paragraph([.text("nested a")])], [.paragraph([.text("nested b")])]])],
            [.paragraph([.text("two continued lazily")])],
        ]))
        #expect(blocks[2] == .list(ordered: true, start: 3, items: [[.paragraph([.text("three")])], [.paragraph([.text("four")])]]))
        #expect(RedisTutorialBlockParser.heading("#nospace") == nil)
        #expect(RedisTutorialBlockParser.isRule("* * *") && !RedisTutorialBlockParser.isRule("- one"))
    }

    @Test("Windows line breaks read the same: catches a tutorial saved on another machine falling apart")
    func crlf() {
        let windows = RedisTutorial(markdown: Self.sample.replacingOccurrences(of: "\n", with: "\r\n"))
        #expect(windows == RedisTutorial(markdown: Self.sample))
    }
}
