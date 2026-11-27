import Foundation
import JavaScriptCore

/// One shell's JavaScript, on the shell's thread (`ShellThread` is the only caller): the context and its prelude, the
/// cursors scripts hold open, and the loop that runs a script's statements and reports them.
final class ShellRuntime {
    let session: any MongoSession
    let options: MongoShell.Options
    let databaseDidChange: @Sendable (String) -> Void
    var database: String

    private(set) var context: JSContext?
    private(set) var hooks: JSValue?
    /// Why the prelude didn't load, which every run then reports. Only a bug in the prelude causes it.
    private var startupError: String?
    let watchdog = ShellWatchdog()
    private(set) var reader: ShellWireReader?

    /// Cursors scripts opened and haven't exhausted or closed, by the number JavaScript knows them by.
    var cursors: [Int: MongoCursor] = [:]
    var nextCursorNumber = 1

    /// The run in progress, which natives report to and check for interruption.
    struct Run {
        let token: ShellRunToken
        let continuation: AsyncStream<ShellEvent>.Continuation
    }

    var currentRun: Run?

    static let statementURL = "puggledb-shell://script"
    static let preludeURL = URL(string: "puggledb-shell://prelude")

    init(session: any MongoSession, database: String, options: MongoShell.Options, databaseDidChange: @escaping @Sendable (String) -> Void) {
        self.session = session
        self.options = options
        self.database = database
        self.databaseDidChange = databaseDidChange
        makeContext()
    }

    // MARK: The context

    private func makeContext() {
        startupError = nil
        guard let virtualMachine = JSVirtualMachine(), let context = JSContext(virtualMachine: virtualMachine) else {
            startupError = "JavaScriptCore couldn't make a context."
            return
        }
        context.name = "PuggleDB shell"
        self.context = context
        reader = ShellWireReader(context: context.jsGlobalContextRef)
        watchdog.install(on: context.jsGlobalContextRef)
        let natives = makeNatives(in: context)
        context.exception = nil
        let prelude = context.evaluateScript(ShellPrelude.source, withSourceURL: Self.preludeURL)
        let hooks = prelude?.call(withArguments: [natives, database])
        if let exception = context.exception {
            startupError = "The shell couldn't start: \(exception.toString() ?? "an error in its JavaScript")."
            context.exception = nil
            return
        }
        self.hooks = hooks
    }

    /// Throws away the context, its variables and its cursors, and starts again on the current database.
    func reset() {
        closeCursorsInBackground()
        hooks = nil
        reader = nil
        context = nil
        makeContext()
    }

    /// Hands over the cursors still open, for the caller to close.
    func detachCursors() -> [MongoCursor] {
        let open = Array(cursors.values)
        cursors = [:]
        return open
    }

    func tearDown() {
        closeCursorsInBackground()
        hooks = nil
        reader = nil
        context = nil
    }

    private func closeCursorsInBackground() {
        let open = detachCursors()
        guard !open.isEmpty else { return }
        Task.detached {
            for cursor in open { await cursor.close() }
        }
    }

    // MARK: Running a script

    func run(_ script: String, token: ShellRunToken, continuation: AsyncStream<ShellEvent>.Continuation) {
        let clock = ContinuousClock()
        let start = clock.now
        func finish(interrupted: Bool) {
            continuation.yield(.finished(elapsed: start.duration(to: clock.now), interrupted: interrupted))
            continuation.finish()
        }
        if let startupError {
            continuation.yield(.failed(ShellError(kind: .runtime, message: startupError), nil))
            finish(interrupted: false)
            return
        }
        let parsed = ShellScript(script)
        var sources: [Int: String] = [:]
        for (index, part) in parsed.parts.enumerated() where part.command == nil {
            switch Self.prepare(part) {
            case .success(let source):
                sources[index] = source
            case .failure(let error):
                continuation.yield(.failed(error, part.statement))
                finish(interrupted: false)
                return
            }
        }
        currentRun = Run(token: token, continuation: continuation)
        watchdog.token = token
        defer {
            currentRun = nil
            watchdog.token = nil
        }
        for (index, part) in parsed.parts.enumerated() {
            if token.isInterrupted {
                continuation.yield(.failed(Self.interrupted(), nil))
                finish(interrupted: true)
                return
            }
            continuation.yield(.started(part.statement))
            switch execute(part, source: sources[index] ?? "") {
            case .nothing:
                continue
            case .result(let result, let more):
                continuation.yield(.result(result, part.statement))
                if more { continuation.yield(.output("Type \"it\" for more")) }
            case .exit:
                finish(interrupted: false)
                return
            case .failed(let error):
                continuation.yield(.failed(error, part.statement))
                finish(interrupted: error.kind == .interrupted)
                return
            }
        }
        finish(interrupted: false)
    }

    enum Outcome {
        case nothing
        /// `more`: a page of a cursor that has more, which `it` shows.
        case result(ShellResult, more: Bool)
        case exit
        case failed(ShellError)
    }

    private func execute(_ part: ShellScript.Part, source: String) -> Outcome {
        guard let context, let hooks else { return .failed(ShellError(kind: .runtime, message: startupError ?? "The shell isn't running.")) }
        do {
            switch part.command {
            case nil:
                return try evaluate(part, source: source, in: context)
            case .use(let name)?:
                _ = try call(hooks, "use", [name])
                return .nothing
            case .show(let what, let argument)?:
                return try shown(call(hooks, "show", [what, argument ?? NSNull()]))
            case .it?:
                return try shown(call(hooks, "it", []))
            case .help(let topic)?:
                _ = try call(hooks, "help", [topic ?? NSNull()])
                return .nothing
            case .exit?:
                return .exit
            }
        } catch let thrown as JavaScriptException {
            return failure(thrown.value.jsValueRef, part: part)
        } catch {
            return .failed(ShellError(kind: .runtime, message: String(describing: error), line: part.statement.line))
        }
    }

    private func evaluate(_ part: ShellScript.Part, source text: String, in context: JSContext) throws -> Outcome {
        let source = ShellJS.makeString(text)
        let url = ShellJS.makeString(Self.statementURL)
        defer {
            JSStringRelease(source)
            JSStringRelease(url)
        }
        var exception: JSValueRef?
        let value = JSEvaluateScript(context.jsGlobalContextRef, source, nil, url, Int32(clamping: part.statement.line), &exception)
        if let exception { return failure(exception, part: part) }
        guard let hooks else { return .nothing }
        let classified = try call(hooks, "classify", [JSValue(jsValueRef: value ?? JSValueMakeUndefined(context.jsGlobalContextRef), in: context) as Any])
        return try shown(classified)
    }

    /// The statement's text as JavaScriptCore runs it, or its syntax error. The text is indented to the statement's
    /// column, so errors' columns match the script. A top-level `let` or `const` is read as `var`, so running a script
    /// again doesn't fail on its own declarations. When `await`, which a plain script can't use outside an async
    /// function, is all that makes it invalid, its `await`s are left out: the shell's calls return their results
    /// directly, so awaiting them changes nothing.
    static func prepare(_ part: ShellScript.Part) -> Result<String, ShellError> {
        let padded = String(repeating: " ", count: max(part.column - 1, 0)) + part.statement.text
        let line = part.statement.line
        let outcome = ShellSyntaxCheck.check(padded, startingLine: line)
        if outcome == .valid { return .success(readingDeclarationsAsVar(padded)) }
        let units = Array(padded.utf16)
        let tokens = JavaScriptTokenizer.tokens(in: padded)
        let awaits = tokens.filter { $0.kind == .keyword && String(decoding: units[$0.range.location..<NSMaxRange($0.range)], as: UTF16.self) == "await" }
        if !awaits.isEmpty {
            var stripped = units
            for token in awaits {
                stripped.replaceSubrange(token.range.location..<NSMaxRange(token.range), with: Array(repeating: 0x20, count: token.range.length))
            }
            let text = String(decoding: stripped, as: UTF16.self)
            if ShellSyntaxCheck.check(text, startingLine: line) == .valid { return .success(readingDeclarationsAsVar(text)) }
        }
        switch outcome {
        case .valid:
            return .success(padded)
        case .invalid(let message, let errorLine):
            let column = ShellSyntaxCheck.errorColumn(in: padded, startingLine: line, line: errorLine)
            return .failure(ShellError(kind: .syntax, message: message, line: errorLine, column: column))
        case .incomplete(let message, _):
            // The statement ends too early: point just past its end.
            let end = LineTable(units).position(of: units.count)
            return .failure(ShellError(kind: .syntax, message: message, line: end.line + line - 1, column: end.column))
        }
    }

    /// The text with its leading `let` or `const` replaced by `var` and spaces, keeping every column.
    private static func readingDeclarationsAsVar(_ text: String) -> String {
        var units = Array(text.utf16)
        let tokens = JavaScriptTokenizer.tokens(in: text).filter { $0.kind != .comment }
        guard tokens.count > 1, tokens[0].kind == .keyword else { return text }
        let word = String(decoding: units[tokens[0].range.location..<NSMaxRange(tokens[0].range)], as: UTF16.self)
        let next = tokens[1]
        let nextText = String(decoding: units[next.range.location..<NSMaxRange(next.range)], as: UTF16.self)
        let declares = next.kind == .identifier || next.kind == .constructor || next.kind == .queryOperator || nextText == "[" || nextText == "{"
            || (next.kind == .keyword && ["async", "get", "set", "of", "static"].contains(nextText))
        guard word == "let" || word == "const", declares else { return text }
        let replacement = Array(("var" + String(repeating: " ", count: word.count - 3)).utf16)
        units.replaceSubrange(tokens[0].range.location..<NSMaxRange(tokens[0].range), with: replacement)
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: Results

    /// A classification from the prelude (`classify`) as an outcome.
    private func shown(_ classified: JSValue) throws -> Outcome {
        guard let reader else { return .nothing }
        let kind = classified.objectForKeyedSubscript("kind")?.toString() ?? "none"
        switch kind {
        case "find":
            let namespace = CollectionNamespace(
                database: classified.objectForKeyedSubscript("database").toString(),
                collection: classified.objectForKeyedSubscript("collection").toString()
            )
            guard case .document(let document) = try reader.bson(classified.objectForKeyedSubscript("spec").jsValueRef),
                  let spec = Self.querySpec(document)
            else { throw ShellNativeError.usage("The find's options can't be shown as a query.") }
            return .result(.find(namespace, spec), more: false)
        case "aggregate":
            let namespace = CollectionNamespace(
                database: classified.objectForKeyedSubscript("database").toString(),
                collection: classified.objectForKeyedSubscript("collection").toString()
            )
            guard case .array(let stages) = try reader.bson(classified.objectForKeyedSubscript("pipeline").jsValueRef),
                  case .document(let optionsDocument) = try reader.bson(classified.objectForKeyedSubscript("options").jsValueRef),
                  let options = Self.aggregateOptions(optionsDocument)
            else { throw ShellNativeError.usage("The aggregation's options can't be shown as a query.") }
            let pipeline = stages.compactMap(\.documentValue)
            return .result(.aggregate(namespace, pipeline: pipeline, options: options), more: false)
        case "documents", "page":
            let display = try reader.display(classified.objectForKeyedSubscript("wire").jsValueRef)
            let more = kind == "page" && classified.objectForKeyedSubscript("more").toBool()
            let single = classified.objectForKeyedSubscript("single").toBool()
            guard case .array(let items) = display else { return .result(.value(ShellDisplay.format(display, style: .auto)), more: more) }
            var documents: [BSONDocument] = []
            for item in items {
                guard case .document(let document)? = item.bson else {
                    let shownValue = single && items.count == 1 ? items[0] : display
                    return .result(.value(ShellDisplay.format(shownValue, style: .auto)), more: more)
                }
                documents.append(document)
            }
            return .result(.documents(documents), more: more)
        case "value":
            return .result(.value(classified.objectForKeyedSubscript("text").toString()), more: false)
        default:
            return .nothing
        }
    }

    static func querySpec(_ document: BSONDocument) -> QuerySpec? {
        var spec = QuerySpec()
        for element in document {
            switch (element.key, element.value) {
            case ("filter", .document(let filter)): spec.filter = filter
            case ("projection", .document(let projection)): spec.projection = projection
            case ("sort", .document(let sort)): spec.sort = sort
            case ("collation", .document(let collation)): spec.collation = collation
            case ("skip", let value): guard let skip = value.exactInteger else { return nil }; spec.skip = skip
            case ("limit", let value): guard let limit = value.exactInteger else { return nil }; spec.limit = limit
            case ("maxTimeMS", let value): guard let maxTimeMS = value.exactInteger else { return nil }; spec.maxTimeMS = maxTimeMS
            case ("hint", .string(let name)): spec.hint = .indexName(name)
            case ("hint", .document(let pattern)): spec.hint = .keyPattern(pattern)
            case ("allowDiskUse", .bool(let allow)): spec.allowDiskUse = allow
            case ("comment", .string(let comment)): spec.comment = comment
            default: return nil
            }
        }
        return spec
    }

    static func aggregateOptions(_ document: BSONDocument) -> AggregateOptions? {
        var options = AggregateOptions()
        for element in document {
            switch (element.key, element.value) {
            case ("allowDiskUse", .bool(let allow)): options.allowDiskUse = allow
            case ("collation", .document(let collation)): options.collation = collation
            case ("hint", .string(let name)): options.hint = .indexName(name)
            case ("hint", .document(let pattern)): options.hint = .keyPattern(pattern)
            case ("maxTimeMS", let value): guard let maxTimeMS = value.exactInteger else { return nil }; options.maxTimeMS = maxTimeMS
            case ("comment", .string(let comment)): options.comment = comment
            default: return nil
            }
        }
        return options
    }

    // MARK: Errors

    static func interrupted(_ message: String? = nil) -> ShellError {
        ShellError(kind: .interrupted, message: message ?? "The run was stopped.")
    }

    /// A value thrown out of a statement, as the error the run reports.
    private func failure(_ exception: JSValueRef, part: ShellScript.Part) -> Outcome {
        let line = part.statement.line
        guard let context, let hooks else { return .failed(ShellError(kind: .runtime, message: "The shell isn't running.", line: line)) }
        let thrown = JSValue(jsValueRef: exception, in: context)
        context.exception = nil
        let described = hooks.invokeMethod("describeError", withArguments: [thrown as Any])
        context.exception = nil
        let kind = described?.objectForKeyedSubscript("kind")?.toString() ?? "runtime"
        let message = described?.objectForKeyedSubscript("message")?.toString() ?? (thrown?.toString() ?? "The statement failed.")
        let stack = described?.objectForKeyedSubscript("stack")?.toString() ?? ""
        if kind == "exit" { return .exit }
        if currentRun?.token.isInterrupted == true {
            return .failed(Self.interrupted(kind == "interrupted" && !message.isEmpty ? message : nil))
        }
        let location = Self.location(in: stack) ?? (line, nil)
        let errorKind: ShellError.Kind = switch kind {
        case "server": .server
        case "readOnly": .readOnly
        case "interrupted": .interrupted
        default: .runtime
        }
        return .failed(ShellError(kind: errorKind, message: message, line: location.line, column: location.column))
    }

    /// The line and column of the innermost frame of the script in a JavaScriptCore stack (`name@url:line:column`).
    static func location(in stack: String) -> (line: Int, column: Int?)? {
        let marker = "@" + statementURL + ":"
        for frame in stack.split(separator: "\n") {
            guard let range = frame.range(of: marker) else { continue }
            let parts = frame[range.upperBound...].split(separator: ":")
            guard let line = parts.first.flatMap({ Int($0) }) else { continue }
            return (line, parts.count > 1 ? Int(parts[1]) : nil)
        }
        return nil
    }

    // MARK: Calling JavaScript

    /// A value JavaScript threw out of a call from Swift.
    struct JavaScriptException: Error, @unchecked Sendable {
        // Unchecked: it never leaves the shell's thread.
        let value: JSValue
    }

    func call(_ object: JSValue, _ method: String, _ arguments: [Any]) throws -> JSValue {
        guard let context else { throw ShellNativeError.usage("The shell isn't running.") }
        context.exception = nil
        let result = object.invokeMethod(method, withArguments: arguments)
        if let exception = context.exception {
            context.exception = nil
            throw JavaScriptException(value: exception)
        }
        return result ?? JSValue(undefinedIn: context)
    }

    /// The JavaScript value of a wire tree.
    func jsValue(fromWire tree: JSValueRef) throws -> JSValue {
        guard let context, let hooks else { throw ShellNativeError.usage("The shell isn't running.") }
        return try call(hooks, "fromWire", [JSValue(jsValueRef: tree, in: context) as Any])
    }

    /// The JavaScript value of a BSON value, as a document read from the server becomes one.
    func jsValue(_ value: BSONValue) throws -> JSValue {
        guard let context else { throw ShellNativeError.usage("The shell isn't running.") }
        let writer = ShellWireWriter(context: context.jsGlobalContextRef)
        let tree = writer.makeProtected(value)
        defer { JSValueUnprotect(context.jsGlobalContextRef, tree) }
        return try jsValue(fromWire: tree)
    }

    /// The JavaScript array of documents.
    func jsValue(documents: [BSONDocument]) throws -> JSValue {
        guard let context else { throw ShellNativeError.usage("The shell isn't running.") }
        let writer = ShellWireWriter(context: context.jsGlobalContextRef)
        let tree = writer.makeProtected(documents: documents)
        defer { JSValueUnprotect(context.jsGlobalContextRef, tree) }
        return try jsValue(fromWire: tree)
    }
}
