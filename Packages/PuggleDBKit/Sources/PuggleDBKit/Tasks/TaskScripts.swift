import Foundation

/// A script task's run: the script in a shell of its own, what it prints kept as the run's output, and its first error
/// as the run's failure.
///
/// Nobody can answer the shell's confirmations, so unless the task allows changes, a statement that would update,
/// replace, delete, drop or rename is refused, and the run fails there with what it would have done. Finds and
/// aggregations the script reads itself have no time limit (a cursor's own `maxTimeMS` still counts), as a task isn't
/// cut short; Stop interrupts it.
enum TaskScripts {
    /// The most documents a statement's result shows, as the shell shows a cursor's first page.
    static let shownDocuments = 20

    static func run(_ task: ScriptTask, session: any MongoSession, stop: TransferStopSignal) async -> TaskJobResult {
        let refused = LockedValue<ShellConfirmation?>(nil)
        var options = MongoShell.Options(maxTimeMS: 0)
        if !task.allowsChanges {
            options.confirm = { confirmation in
                refused.withLock { $0 = $0 ?? confirmation }
                return false
            }
        }
        let shell = MongoShell(session: session, database: task.database, options: options)
        // Stop has no callback, so it's checked a few times a second.
        let watcher = Task {
            while !Task.isCancelled {
                if stop.isStopped {
                    shell.interrupt()
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        var output = TaskOutput()
        var failure: (error: ShellError, statement: ShellStatement?)?
        var interrupted = false
        for await event in shell.run(task.script) {
            switch event {
            case .output(let text):
                output.append(text)
            case .result(let result, _):
                await show(result, session: session, into: &output)
            case .failed(let error, let statement):
                if failure == nil { failure = (error, statement) }
            case .finished(_, let wasInterrupted):
                interrupted = wasInterrupted
            case .started, .databaseChanged:
                break
            }
        }
        watcher.cancel()
        await shell.close()

        var result = TaskJobResult()
        result.output = output.text
        if interrupted || failure?.error.kind == .interrupted || Task.isCancelled {
            result.outcome = .stopped
        } else if let failure {
            let line = failure.error.line ?? failure.statement?.line
            let place = line.map { "Line \($0): " } ?? ""
            // A refused confirmation ends the statement with "Cancelled", which says nothing of why.
            if let confirmation = refused.value, failure.error.message == "Cancelled" {
                result.outcome = .failed(place + "\(confirmation.detail) The script stopped there, since a task can’t ask “\(confirmation.title)” and this one isn’t allowed to make changes without asking.")
            } else {
                result.outcome = .failed(place + failure.error.message)
            }
        }
        return result
    }

    /// A statement's result as the shell prints it. A find or an aggregation the app would page through is read
    /// here: its first page.
    private static func show(_ result: ShellResult, session: any MongoSession, into output: inout TaskOutput) async {
        switch result {
        case .value(let text):
            output.append(text)
        case .documents(let documents):
            output.append(text(documents, asList: documents.count != 1))
            if documents.count > shownDocuments {
                output.append("Only the first \(shownDocuments) of \(TransferText.number(documents.count)) documents are shown.")
            }
        case .find(let namespace, var spec):
            if spec.maxTimeMS == nil { spec.maxTimeMS = 0 }
            await showPage(of: namespace, into: &output) {
                try await session.page(of: namespace, spec: spec, window: Pagination(pageSize: shownDocuments + 1).window(for: spec)).documents
            }
        case .aggregate(let namespace, let pipeline, var options):
            if options.maxTimeMS == nil { options.maxTimeMS = 0 }
            await showPage(of: namespace, into: &output) {
                try await session.aggregatePage(namespace, pipeline: pipeline, options: options, window: PageWindow(skip: 0, limit: shownDocuments + 1)).documents
            }
        }
    }

    private static func showPage(of namespace: CollectionNamespace, into output: inout TaskOutput, read: () async throws -> [BSONDocument]) async {
        do {
            let documents = try await read()
            output.append(text(Array(documents.prefix(shownDocuments)), asList: true))
            if documents.count > shownDocuments { output.append("Only the first \(shownDocuments) documents are shown.") }
        } catch {
            output.append("\(namespace)’s results couldn’t be read: \(TaskFailure.reason(error))")
        }
    }

    /// Documents in shell syntax, as `print` writes them: on a line when they fit, indented otherwise.
    private static func text(_ documents: [BSONDocument], asList: Bool) -> String {
        let shown = documents.prefix(shownDocuments).map { display(.document($0)) }
        guard asList || shown.count != 1 else { return ShellDisplay.format(shown[0], style: .auto) }
        return ShellDisplay.format(.array(Array(shown)), style: .auto)
    }

    private static func display(_ value: BSONValue) -> ShellDisplayValue {
        switch value {
        case .document(let document): .document(document.map { (key: $0.key, value: display($0.value)) })
        case .array(let items): .array(items.map(display))
        default: .leaf(value)
        }
    }
}

/// What a script printed, a line per event. Past `limit` characters, its start and end are kept, with a line saying
/// how many lines between them were left out; a line too long for either is cut short.
struct TaskOutput {
    static let limit = 20_000
    /// With its line break, half the limit: the start or the end alone.
    static let longestLine = limit / 2 - 1

    private var head: [String] = []
    private var headLength = 0
    private var tail: [String] = []
    private var tailLength = 0
    private var tailStart = 0
    private var leftOut = 0

    mutating func append(_ line: String) {
        let text = line.count > Self.longestLine ? String(line.prefix(Self.longestLine - 1)) + "…" : line
        let length = text.count + 1
        if tail.isEmpty, leftOut == 0, headLength + length <= Self.limit / 2 {
            head.append(text)
            headLength += length
            return
        }
        tail.append(text)
        tailLength += length
        // The tail keeps the newest lines that fit in its half.
        while tailLength > Self.limit / 2, tail.count - tailStart > 1 {
            tailLength -= tail[tailStart].count + 1
            tailStart += 1
            leftOut += 1
        }
        if tailStart > 1_000 {
            tail.removeFirst(tailStart)
            tailStart = 0
        }
    }

    /// Nil when nothing was printed.
    var text: String? {
        let kept = Array(tail[tailStart...])
        guard !head.isEmpty || !kept.isEmpty else { return nil }
        let gap = leftOut > 0 ? ["… \(TransferText.number(leftOut)) \(leftOut == 1 ? "line" : "lines") left out …"] : []
        return (head + gap + kept).joined(separator: "\n")
    }
}
