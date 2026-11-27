import Testing
@testable import PuggleDBKit

/// The layout engine under every language's code: groups stay on one line when they fit, and
/// break at their own places when they don't.
@Suite("Query Code layout")
struct CodeLayoutTests {
    private static func object(_ items: [String]) -> CodeLayout {
        .bracketed("{", items.map(CodeLayout.text), "}", padded: true)
    }

    private static func render(_ layout: CodeLayout, width: Int, level: Int = 0, unit: String = "  ") -> String {
        CodeRenderer(width: width, indentUnit: unit).render(layout, level: level)
    }

    @Test("A group that fits stays on one line; one that doesn't puts each item on its own line: catches a short document split up or a long one left on one line")
    func groupsBreakOnlyWhenTheyDontFit() {
        let layout = Self.object(["a: 1", "b: 2"])
        #expect(Self.render(layout, width: 80) == "{ a: 1, b: 2 }")
        #expect(Self.render(layout, width: 10) == "{\n  a: 1,\n  b: 2\n}")
    }

    @Test("An outer group breaks while a group inside it that fits stays on one line")
    func nestedGroupsDecideForThemselves() {
        let layout = CodeLayout.bracketed("{", [.text("name: \"a long enough value\""), "inner: " + Self.object(["x: 1"])], "}", padded: true)
        #expect(Self.render(layout, width: 30) == "{\n  name: \"a long enough value\",\n  inner: { x: 1 }\n}")
    }

    @Test("The text after a group, up to where the line can next break, counts toward its fit: catches a closing `);` pushed past the width")
    func textAfterAGroupCounts() {
        let layout = "f(" + Self.object(["a: 1"]) + .text(");")
        #expect(Self.render(layout, width: 12) == "f({ a: 1 });")
        #expect(Self.render(layout, width: 11) == "f({\n  a: 1\n});")
    }

    @Test("Text after a fits boundary doesn't count, so a long method chain doesn't break the call before it")
    func fitsBoundaryStopsMeasuring() {
        let layout = "f(" + Self.object(["a: 1"]) + ")" + .fitsBoundary + ".comment(\"a long comment\")"
        #expect(Self.render(layout, width: 12) == "f({ a: 1 }).comment(\"a long comment\")")
    }

    @Test("A trailing comma appears only when the group breaks")
    func trailingCommaOnlyWhenBroken() {
        let layout = CodeLayout.bracketed("[", [.text("1"), .text("2")], "]", trailingComma: true)
        #expect(Self.render(layout, width: 80) == "[1, 2]")
        #expect(Self.render(layout, width: 3, unit: "    ") == "[\n    1,\n    2,\n]")
    }

    @Test("A hard line breaks every group around it")
    func hardLineBreaksItsGroups() {
        let layout = CodeLayout.group(.concat([.text("a"), .spaceLine, .text("b"), .hardLine, .text("c")]))
        #expect(Self.render(layout, width: 80) == "a\nb\nc")
    }

    @Test("Lines inside a nest are indented from the statement's own level, and a negative nest outdents")
    func nestIndents() {
        let layout = CodeLayout.group(.concat([.text("x"), .nest(2, .concat([.hardLine, .text("y"), .nest(-1, .concat([.hardLine, .text("z")]))]))]))
        #expect(Self.render(layout, width: 80, level: 1, unit: "\t") == "x\n\t\t\ty\n\t\tz")
    }

    @Test("A line never ends in a space where a padded group breaks")
    func noTrailingSpaces() {
        let text = Self.render(Self.object(["a: 1", "b: 2"]), width: 5)
        #expect(QueryCodeFixtures.linesWithTrailingWhitespace(text).isEmpty)
    }

    @Test("A tab counts as four columns when a group measures its fit")
    func tabsCountFourColumns() {
        let layout = Self.object(["a: 1"])
        #expect(Self.render(layout, width: 18, level: 1, unit: "\t") == "{ a: 1 }")
        #expect(Self.render(layout, width: 11, level: 1, unit: "\t") == "{\n\t\ta: 1\n\t}")
    }

    @Test("A layout's flat text is every group on one line")
    func flatText() {
        let layout = CodeLayout.bracketed("[", [.text("1"), .text("2")], "]", trailingComma: true) + .fitsBoundary + .choice(broken: "!", flat: "?")
        #expect(layout.flatText == "[1, 2]?")
    }

    @Test("A program's blank lines are empty and its statements start at their level")
    func programLines() {
        var program = CodeProgram(renderer: CodeRenderer(width: 80, indentUnit: "    "))
        program.line("first")
        program.line("", 2)
        program.statement(Self.object(["a: 1"]), 1)
        program.comments(["note"], marker: "#", 1)
        #expect(program.text == "first\n\n    { a: 1 }\n    # note\n")
    }
}
