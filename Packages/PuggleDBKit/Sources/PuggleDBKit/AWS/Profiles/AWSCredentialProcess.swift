import Foundation

/// Runs an AWS profile's `credential_process` for its keys, as AWS's own tools run it:
/// - The command is split into words as a shell splits them (spaces, single and double quotes, backslashes), but no
///   shell runs it, so nothing else a shell does (variables, `~`, pipes) happens. A program named without a folder is
///   looked for in the folders `PATH` lists.
/// - The program gets no input and the app's environment, with what the AWS folder adds (`HOME`, `AWS_CONFIG_FILE`,
///   `AWS_SHARED_CREDENTIALS_FILE`: `AWSProfileFiles.runningProgram`). What it writes to standard output must be
///   AWS's Version 1 JSON (`{"Version": 1, "AccessKeyId": …, "SecretAccessKey": …, "SessionToken": …, "Expiration":
///   …}`); what it writes to standard error is shown when it fails.
/// - It has `timeLimit` to finish, after which it's stopped.
/// - Keys with an `Expiration` are fetched again before it, by running the program again; keys without one last until
///   AWS refuses them.
///
/// A program PuggleDB starts runs inside PuggleDB's app sandbox, so it may read and run only what PuggleDB may. When
/// macOS refuses to start it, the sentence says so.
struct AWSCredentialProcess: Sendable {
    /// How long the program may run.
    var timeLimit: Duration = .seconds(60)
    /// The most it may write to standard output, in bytes.
    var outputLimit = 1 << 20
    /// The environment it runs with, whose `PATH` names where programs are looked for: the app's.
    var environment: [String: String] = ProcessInfo.processInfo.environment

    init(timeLimit: Duration = .seconds(60), environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.timeLimit = timeLimit
        self.environment = environment
    }

    /// The folders searched when `PATH` names none: an app's own.
    static let defaultPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// The keys the AWS profile `name`'s `command` writes, run with `added` over `environment`. Throws
    /// `DatabaseError.configuration` with a sentence when it can't be run, fails, runs too long or writes something else,
    /// and `CancellationError` when the task is cancelled (the program is stopped).
    func keys(command: String, profile name: String, adding added: [String: String] = [:], now: Date = Date()) async throws
        -> AWSTemporaryCredentials {
        let words = try Self.words(of: command, profile: name)
        let program = try executable(words[0], profile: name)
        let finished = try await ProgramRun(program: program, arguments: Array(words.dropFirst()),
                                            environment: environment.merging(added) { _, new in new },
                                            outputLimit: outputLimit, timeLimit: timeLimit).finished()
        let what = Self.what(name, program: words[0])
        switch finished.ending {
        case .timedOut:
            throw Self.problem(what + ", and it didn’t finish within \(Self.seconds(timeLimit)), so PuggleDB stopped it. A program that asks for "
                + "something in Terminal can’t be answered from PuggleDB.")
        case .tooMuchOutput:
            throw Self.problem(what + ", and it wrote more than \(outputLimit / 1024) KB, so PuggleDB stopped it.")
        case .signal(let number):
            throw Self.problem(what + ", and it stopped with signal \(number)" + Self.errorText(finished.errors))
        case .exited(let status) where status != 0:
            throw Self.problem(what + ", and it failed (exit status \(status))" + Self.errorText(finished.errors))
        case .exited:
            return try Self.keys(from: finished.output, profile: name, program: words[0], now: now)
        }
    }

    // MARK: The command

    /// The command's words, split as a shell splits them: unquoted spaces, tabs and line breaks separate words; text in
    /// single quotes is taken as it is; in double quotes a backslash keeps only a double quote or a backslash after it;
    /// elsewhere a backslash keeps the character after it; quoted and unquoted parts next to each other make one word.
    /// Throws a sentence for an unfinished quote, a backslash at the end, or no words.
    static func words(of command: String, profile name: String) throws -> [String] {
        enum Quote { case none, single, double }
        var words: [String] = []
        var word = ""
        var inWord = false
        var quote = Quote.none
        var characters = command.makeIterator()
        while let character = characters.next() {
            switch quote {
            case .single:
                if character == "'" { quote = .none } else { word.append(character) }
            case .double:
                if character == "\"" {
                    quote = .none
                } else if character == "\\" {
                    guard let next = characters.next() else { throw unfinished(name) }
                    if next != "\"" && next != "\\" { word.append(character) }
                    word.append(next)
                } else {
                    word.append(character)
                }
            case .none:
                if character == " " || character == "\t" || character == "\n" || character == "\r\n" || character == "\r" {
                    if inWord { words.append(word) }
                    word = ""
                    inWord = false
                } else if character == "'" {
                    quote = .single
                    inWord = true
                } else if character == "\"" {
                    quote = .double
                    inWord = true
                } else if character == "\\" {
                    guard let next = characters.next() else {
                        throw problem("The AWS profile “\(name)” has a credential_process that ends with a backslash, which keeps nothing.")
                    }
                    word.append(next)
                    inWord = true
                } else {
                    word.append(character)
                    inWord = true
                }
            }
        }
        guard quote == .none else { throw unfinished(name) }
        if inWord { words.append(word) }
        guard let first = words.first, !first.isEmpty else {
            throw problem("The AWS profile “\(name)” has a credential_process with no program in it.")
        }
        return words
    }

    /// The sentence for a quote that isn't closed.
    private static func unfinished(_ name: String) -> DatabaseError {
        problem("The AWS profile “\(name)” has a credential_process with a quote that isn’t closed.")
    }

    /// The program to run: a path as it's written (with a folder in it), else the first executable file of that name
    /// in the folders of `PATH`.
    func executable(_ program: String, profile name: String) throws -> URL {
        if program.contains("/") { return URL(fileURLWithPath: program) }
        let path = environment["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultPath
        let folders = path.split(separator: ":").map(String.init).filter { !$0.isEmpty }
        for folder in folders {
            let candidate = URL(fileURLWithPath: folder, isDirectory: true).appending(path: program, directoryHint: .notDirectory)
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isFolder), !isFolder.boolValue,
               FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw Self.problem("PuggleDB didn’t find the program “\(program)”, which the AWS profile “\(name)” runs for its keys (credential_process), "
            + "in " + Self.listed(folders) + " (PATH). Give the program’s whole path in the profile.")
    }

    // MARK: The keys

    /// The keys in what the program wrote: AWS's Version 1 JSON. Throws a sentence naming what's wrong with it, and for
    /// keys that have already expired.
    static func keys(from output: Data, profile name: String, program: String, now: Date) throws -> AWSTemporaryCredentials {
        let what = what(name, program: program)
        guard let json = AWSJSONValue.parse(output), case .object = json else {
            throw problem(what + ", and what it wrote isn’t the JSON AWS’s tools read: {\"Version\": 1, \"AccessKeyId\": …, "
                + "\"SecretAccessKey\": …}.")
        }
        guard let version = json.string("Version") else {
            throw problem(what + ", and its JSON doesn’t say which Version it is. PuggleDB reads Version 1.")
        }
        guard version == "1" else {
            throw problem(what + ", and its JSON is Version \(version). PuggleDB reads Version 1.")
        }
        guard let id = json.string("AccessKeyId") else { throw problem(what + ", and its JSON has no AccessKeyId.") }
        guard let secret = json.string("SecretAccessKey") else { throw problem(what + ", and its JSON has no SecretAccessKey.") }
        var expiration = Date.distantFuture
        if let text = json.string("Expiration") {
            guard let date = AWSTimestamp.date(text) else {
                throw problem(what + ", and its Expiration, “\(text)”, isn’t a time PuggleDB can read, such as 2026-12-07T18:30:00Z.")
            }
            guard date > now else {
                throw problem(what + ", and the keys it gave expired at \(AWSTimestamp.text(date)).")
            }
            expiration = date
        }
        let credentials = AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: json.string("SessionToken"))
        return AWSTemporaryCredentials(credentials: credentials, expiration: expiration, accountID: json.string("AccountId"))
    }

    // MARK: Sentences

    /// "The AWS profile “x” runs “program” for its keys (credential_process)": how every sentence about a run starts.
    static func what(_ name: String, program: String) -> String {
        "The AWS profile “\(name)” runs “\(program)” for its keys (credential_process)"
    }

    /// ": " and the last lines the program wrote to standard error, then a period; just a period when it wrote none.
    static func errorText(_ errors: Data) -> String {
        let text = String(decoding: errors.suffix(4096), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "." }
        let lines = text.split(whereSeparator: \.isNewline).suffix(3).joined(separator: " ")
        let short = lines.count > 400 ? "…" + String(lines.suffix(400)) : lines
        return ": " + (".!?…".contains(short.last ?? " ") ? short : short + ".")
    }

    /// "/usr/bin, /bin and /sbin".
    static func listed(_ folders: [String]) -> String {
        guard folders.count > 1 else { return folders.first ?? "no folder" }
        return folders.dropLast().joined(separator: ", ") + " and " + (folders.last ?? "")
    }

    /// "60 seconds", "1 second".
    static func seconds(_ duration: Duration) -> String {
        let whole = max(1, Int(duration.components.seconds))
        return whole == 1 ? "1 second" : "\(whole) seconds"
    }

    static func problem(_ sentence: String) -> DatabaseError {
        DatabaseError.configuration(message: sentence)
    }
}

/// One run of a credential process: the program started with no input, its standard output and error read as they
/// come, stopped after its time limit, after too much output, or when the task waiting for it is cancelled. It's done
/// once the program has ended and both outputs are closed, or a moment after it ended when something it started keeps
/// them open.
private final class ProgramRun: @unchecked Sendable {
    // `process` is set up before it starts and then only started, stopped and asked about, which `Process` allows from
    // any thread; everything else is behind `lock`.

    /// How the run ended.
    enum Ending: Sendable, Equatable {
        case exited(Int32)
        case signal(Int32)
        case timedOut
        case tooMuchOutput
    }

    /// What the program wrote, and how it ended.
    struct Finished: Sendable {
        var output: Data
        var errors: Data
        var ending: Ending
    }

    private enum Stop { case timedOut, tooMuchOutput, cancelled }

    private let process = Process()
    private let outputPipe = Pipe()
    private let errorPipe = Pipe()
    private let outputLimit: Int
    private let timeLimit: Duration
    private let lock = NSLock()
    private var output = Data()
    private var errors = Data()
    private var outputEnded = false
    private var errorsEnded = false
    private var exited = false
    private var started = false
    private var stop: Stop?
    private var continuation: CheckedContinuation<Finished, any Error>?

    /// How long after the program ends its outputs may stay open (something it started still holds them).
    static let closingGrace: DispatchTimeInterval = .seconds(1)
    /// How long after being asked to stop it's made to.
    static let killGrace: DispatchTimeInterval = .seconds(2)

    init(program: URL, arguments: [String], environment: [String: String], outputLimit: Int, timeLimit: Duration) {
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        self.outputLimit = outputLimit
        self.timeLimit = timeLimit
    }

    /// Starts the program and waits until the run is done. Throws a sentence when macOS can't start it, and
    /// `CancellationError` when the task is cancelled.
    func finished() async throws -> Finished {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Finished, any Error>) in
                start(continuation)
            }
        } onCancel: {
            stopping(.cancelled)
        }
    }

    private func start(_ continuation: CheckedContinuation<Finished, any Error>) {
        lock.lock()
        self.continuation = continuation
        let stoppedEarly = stop != nil
        lock.unlock()
        if stoppedEarly {
            resume(throwing: CancellationError())
            return
        }
        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.read(handle, isOutput: true) }
        errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.read(handle, isOutput: false) }
        process.terminationHandler = { [weak self] _ in self?.ended() }
        do {
            try process.run()
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            resume(throwing: Self.notStarted(error, program: process.executableURL?.path ?? ""))
            return
        }
        lock.lock()
        started = true
        let cancelled = stop == .cancelled
        lock.unlock()
        // The program's own ends of the pipes are its now.
        try? outputPipe.fileHandleForWriting.close()
        try? errorPipe.fileHandleForWriting.close()
        if cancelled { stopping(.cancelled) }
        let limit = timeLimit.components
        let nanoseconds = Int(limit.seconds) * 1_000_000_000 + Int(limit.attoseconds / 1_000_000_000)
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { [weak self] in self?.stopping(.timedOut) }
    }

    /// Takes what came on one of the outputs; an empty read means it was closed.
    private func read(_ handle: FileHandle, isOutput: Bool) {
        let chunk = handle.availableData
        var tooMuch = false
        lock.lock()
        if chunk.isEmpty {
            handle.readabilityHandler = nil
            if isOutput { outputEnded = true } else { errorsEnded = true }
        } else if isOutput {
            if output.count + chunk.count > outputLimit { tooMuch = true } else { output.append(chunk) }
        } else if errors.count < 65_536 {
            errors.append(chunk.prefix(65_536 - errors.count))
        }
        lock.unlock()
        if tooMuch { stopping(.tooMuchOutput) }
        finishIfDone(force: false)
    }

    /// The program ended: done once its outputs close, or after a moment whatever holds them.
    private func ended() {
        lock.lock()
        exited = true
        lock.unlock()
        finishIfDone(force: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.closingGrace) { [weak self] in self?.finishIfDone(force: true) }
    }

    /// Asks the program to stop (SIGTERM), and makes it (SIGKILL) if it hasn't after a moment.
    private func stopping(_ reason: Stop) {
        lock.lock()
        if stop == nil { stop = reason }
        let canStop = started && !exited
        lock.unlock()
        guard canStop, process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGrace) { [weak self] in
            guard let self, self.process.isRunning else { return }
            kill(pid, SIGKILL)
        }
    }

    private func finishIfDone(force: Bool) {
        lock.lock()
        guard exited, force || (outputEnded && errorsEnded), let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        let finished = Finished(output: output, errors: errors, ending: ending())
        let reason = stop
        lock.unlock()
        outputPipe.fileHandleForReading.readabilityHandler = nil
        errorPipe.fileHandleForReading.readabilityHandler = nil
        if reason == .cancelled {
            continuation.resume(throwing: CancellationError())
        } else {
            continuation.resume(returning: finished)
        }
    }

    /// How it ended, read while `lock` is held.
    private func ending() -> Ending {
        switch stop {
        case .timedOut: return .timedOut
        case .tooMuchOutput: return .tooMuchOutput
        case .cancelled, nil: break
        }
        return process.terminationReason == .uncaughtSignal ? .signal(process.terminationStatus) : .exited(process.terminationStatus)
    }

    private func resume(throwing error: any Error) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    /// The sentence for a program macOS didn't start: not there, not runnable, or refused by the app sandbox.
    static func notStarted(_ error: any Error, program: String) -> DatabaseError {
        let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? $0.code : nil }
            ?? ((error as NSError).domain == NSPOSIXErrorDomain ? (error as NSError).code : nil)
        let cocoa = (error as NSError).domain == NSCocoaErrorDomain ? (error as NSError).code : nil
        if code == Int(ENOENT) || cocoa == CocoaError.fileNoSuchFile.rawValue || cocoa == CocoaError.fileReadNoSuchFile.rawValue {
            return DatabaseError.configuration(message: "PuggleDB couldn’t find the program “\(program)”, which an AWS profile runs for its keys "
                + "(credential_process), or the macOS app sandbox keeps PuggleDB from seeing it. Check its path in the profile.")
        }
        if code == Int(EPERM) || code == Int(EACCES) || cocoa == CocoaError.fileReadNoPermission.rawValue {
            return DatabaseError.configuration(message: "macOS didn’t let PuggleDB run “\(program)”, which an AWS profile runs for its keys "
                + "(credential_process): the app sandbox PuggleDB runs in lets it run only programs it may read. Use a profile with access keys, a "
                + "role or IAM Identity Center instead.")
        }
        return DatabaseError.configuration(message: "PuggleDB couldn’t run “\(program)”, which an AWS profile runs for its keys (credential_process): "
            + error.localizedDescription)
    }
}
