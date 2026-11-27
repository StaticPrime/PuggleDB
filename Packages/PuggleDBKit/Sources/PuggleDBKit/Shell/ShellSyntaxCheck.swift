import Foundation
import JavaScriptCore
import os

/// JavaScriptCore's parser without running anything: whether a statement is complete JavaScript yet, and where a syntax
/// error is. One context serves every caller, one at a time, so splitting statements works from any thread.
enum ShellSyntaxCheck {
    enum Outcome: Equatable {
        case valid
        /// The text ends before the statement does (an open bracket, a trailing operator, an unclosed template): more
        /// lines may complete it.
        case incomplete(message: String, line: Int)
        /// No text after this can make it valid.
        case invalid(message: String, line: Int)
    }

    private static let context = OSAllocatedUnfairLock<CheckingContext>(uncheckedState: CheckingContext())

    /// Checks `text` as a script whose first line is `startingLine`.
    static func check(_ text: String, startingLine: Int = 1) -> Outcome {
        context.withLockUnchecked { $0.check(text, startingLine: startingLine) }
    }

    /// The 1-based UTF-16 column, on `line` of `text` (counting from `startingLine`), of the token where the text stops
    /// being valid JavaScript: the first token on that line whose inclusion turns the text so far invalid. Nil when no
    /// token on the line does (the error is the end of the text).
    static func errorColumn(in text: String, startingLine: Int, line: Int) -> Int? {
        let units = Array(text.utf16)
        let lines = LineTable(units)
        for token in JavaScriptTokenizer.tokens(in: text) where token.kind != .comment {
            let position = lines.position(of: token.range.location)
            guard position.line + startingLine - 1 >= line else { continue }
            guard position.line + startingLine - 1 == line else { return nil }
            let prefix = String(decoding: units[0..<NSMaxRange(token.range)], as: UTF16.self)
            if case .invalid = check(prefix, startingLine: startingLine) { return position.column }
        }
        return nil
    }

    /// A JavaScriptCore context kept only for its parser.
    private final class CheckingContext {
        private let context: JSGlobalContextRef = JSGlobalContextCreate(nil)
        private let sourceURL = JSStringCreateWithCFString("puggledb-shell-check" as CFString)

        deinit {
            JSStringRelease(sourceURL)
            JSGlobalContextRelease(context)
        }

        func check(_ text: String, startingLine: Int) -> Outcome {
            let script = ShellJS.makeString(text)
            defer { JSStringRelease(script) }
            var exception: JSValueRef?
            guard !JSCheckScriptSyntax(context, script, sourceURL, Int32(clamping: startingLine), &exception), let exception else {
                return .valid
            }
            let message = ShellJS.string(exception, in: context) ?? "Syntax error"
            let line = ShellJS.property("line", of: exception, in: context).flatMap { ShellJS.number($0, in: context) }.map { Int($0) }
                ?? startingLine
            let cleaned = message.hasPrefix("SyntaxError: ") ? String(message.dropFirst("SyntaxError: ".count)) : message
            if Self.incompleteMessages.contains(where: cleaned.contains) {
                return .incomplete(message: cleaned, line: line)
            }
            return .invalid(message: cleaned, line: line)
        }

        /// What JavaScriptCore says when the text ends too early.
        private static let incompleteMessages = ["Unexpected end of script", "Unexpected EOF", "was not closed properly"]
    }
}

/// Where each line starts in a text, for turning UTF-16 offsets into lines and columns. Lines end at `\n`, `\r\n`, `\r`,
/// U+2028 and U+2029, as JavaScript counts them.
struct LineTable {
    private(set) var starts: [Int] = [0]

    init(_ units: [UInt16]) {
        var index = 0
        while index < units.count {
            let unit = units[index]
            index += 1
            if unit == 0x0D, index < units.count, units[index] == 0x0A { index += 1 }
            if JavaScriptLexer.isLineTerminator(unit) { starts.append(index) }
        }
    }

    /// 1-based line and column (in UTF-16 units) of an offset.
    func position(of offset: Int) -> (line: Int, column: Int) {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return (low + 1, offset - starts[low] + 1)
    }
}
