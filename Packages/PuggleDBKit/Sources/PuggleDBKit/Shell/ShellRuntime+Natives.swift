import Foundation
import JavaScriptCore

/// Why a native function failed, before it becomes a JavaScript error.
enum ShellNativeError: Error, CustomStringConvertible {
    /// A helper used wrongly; shown as the message alone.
    case usage(String)
    /// The run was stopped. A write stopped after it was sent says so.
    case interrupted(String?)

    var description: String {
        switch self {
        case .usage(let message): message
        case .interrupted(let message): message ?? "The run was stopped."
        }
    }
}

/// The native functions the prelude calls (`native.output(…)`, `native.runCommand(…)`…). Each runs on the shell's
/// thread; a database call blocks it on a semaphore while the session's async call runs as a task, which `interrupt()`
/// cancels. Failures become JavaScript errors scripts can catch: `MongoServerError` keeps the server's code and message.
extension ShellRuntime {
    typealias Native = @Sendable (ShellRuntime) -> ([JSValue]) throws -> Any?

    private static let natives: [(String, Native)] = [
        ("output", { $0.output }),
        ("format", { $0.format }),
        ("parseDecimal", { $0.parseDecimal }),
        ("formatDecimal", { $0.formatDecimal }),
        ("parseISODate", { $0.parseISODate }),
        ("newObjectId", { $0.newObjectId }),
        ("newUUID", { $0.newUUID }),
        ("checkBase64", { $0.checkBase64 }),
        ("base64ToHex", { $0.base64ToHex }),
        ("hexToBase64", { $0.hexToBase64 }),
        ("bytesToBase64", { $0.bytesToBase64 }),
        ("utf8Length", { $0.utf8Length }),
        ("sleep", { $0.sleep }),
        ("ejsonStringify", { $0.ejsonStringify }),
        ("ejsonParse", { $0.ejsonParse }),
        ("runCommand", { $0.runCommand }),
        ("openCursor", { $0.openCursor }),
        ("nextBatch", { $0.nextBatch }),
        ("closeCursor", { $0.closeCursor }),
        ("insert", { $0.insert }),
        ("databases", { $0.databases }),
        ("collections", { $0.collections }),
        ("confirm", { $0.confirm }),
        ("databaseChanged", { $0.databaseChanged }),
        ("defaultMaxTimeMS", { $0.defaultMaxTimeMS }),
        ("defaultComment", { $0.defaultComment }),
    ]

    /// The `native` object the prelude receives.
    func makeNatives(in context: JSContext) -> JSValue {
        let object: JSValue = JSValue(newObjectIn: context)
        for (name, native) in Self.natives {
            let block: @convention(block) () -> Any? = { [weak self] in
                guard let self else { return nil }
                let arguments = (JSContext.currentArguments() as? [JSValue]) ?? []
                do {
                    return try native(self)(arguments)
                } catch {
                    self.throwIntoJavaScript(error)
                    return nil
                }
            }
            object.setObject(block, forKeyedSubscript: name as NSString)
        }
        return object
    }

    // MARK: Errors

    /// Sets `error`, as a JavaScript error made by the prelude, as the exception the native function throws.
    private func throwIntoJavaScript(_ error: any Error) {
        guard let context = JSContext.current() else { return }
        let (kind, info) = Self.errorInfo(error, interrupted: currentRun?.token.isInterrupted == true)
        let made = hooks?.invokeMethod("makeError", withArguments: [kind, info])
        context.exception = made ?? JSValue(newErrorFromMessage: info["message"] as? String ?? "The shell failed.", in: context)
    }

    static func errorInfo(_ error: any Error, interrupted: Bool) -> (String, [String: Any]) {
        switch error {
        case ShellNativeError.usage(let message):
            return ("usage", ["message": message])
        case ShellNativeError.interrupted(let message):
            return ("interrupted", ["message": message ?? "The run was stopped."])
        case let error as DatabaseError:
            switch error {
            case .server(let refusal):
                var info: [String: Any] = ["errmsg": refusal.message]
                if let code = refusal.code { info["code"] = code }
                if let codeName = refusal.codeName { info["codeName"] = codeName }
                if !refusal.errorLabels.isEmpty { info["errorLabels"] = refusal.errorLabels }
                return ("server", info)
            case .readOnly:
                return ("readOnly", ["message": error.errorDescription ?? "This connection is read-only."])
            default:
                return ("network", ["message": error.errorDescription ?? "The database call failed."])
            }
        case is CancellationError:
            if interrupted { return ("interrupted", ["message": "The run was stopped."]) }
            return ("network", ["message": "The connection was closed."])
        case let error as BSONEncodingError:
            return ("usage", ["message": Self.encodingMessage(error)])
        case let error as ShellSyntaxError:
            return ("usage", ["message": error.errorDescription ?? error.message])
        default:
            return ("usage", ["message": String(describing: error)])
        }
    }

    private static func encodingMessage(_ error: BSONEncodingError) -> String {
        switch error {
        case .nullInFieldName(let name): "The field name “\(name)” holds a null character, which BSON can't store"
        case .nullInRegex: "A regular expression holds a null character, which BSON can't store"
        case .nestedTooDeeply: "The document nests deeper than MongoDB's \(BSONNesting.maxLevels) levels"
        }
    }

    // MARK: Waiting for the database

    /// How long an interrupted call may take to finish after its cancel before the run stops without its outcome.
    static let cancelGrace = DispatchTimeInterval.seconds(1)

    /// Runs `operation` as a task and blocks the shell's thread until it's done. Interrupting the run cancels it.
    func wait<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        guard let run = currentRun else { throw ShellNativeError.usage("Database calls only work while a script runs.") }
        if run.token.isInterrupted { throw ShellNativeError.interrupted(nil) }
        let done = DispatchSemaphore(value: 0)
        let outcome = LockedValue<Result<T, any Error>?>(nil)
        let task = Task {
            let result: Result<T, any Error>
            do {
                result = .success(try await operation())
            } catch {
                result = .failure(error)
            }
            outcome.set(result)
            done.signal()
        }
        run.token.track(task, waking: done)
        done.wait()
        if outcome.value == nil {
            // Woken by an interrupt: the cancelled call gets a moment to say what it did (a write's outcome), and is
            // left to finish on its own after that.
            _ = done.wait(timeout: .now() + Self.cancelGrace)
        }
        run.token.untrack()
        guard let result = outcome.value else { throw ShellNativeError.interrupted(nil) }
        if run.token.isInterrupted {
            if case .failure(let error) = result, case .writeOutcomeUnknown(let message, _)? = error as? DatabaseError {
                throw ShellNativeError.interrupted(message)
            }
            throw ShellNativeError.interrupted(nil)
        }
        return try result.get()
    }

    // MARK: Arguments

    private func string(_ arguments: [JSValue], _ index: Int) -> String {
        index < arguments.count ? (arguments[index].toString() ?? "") : ""
    }

    private func optionalString(_ arguments: [JSValue], _ index: Int) -> String? {
        guard index < arguments.count, arguments[index].isString else { return nil }
        return arguments[index].toString()
    }

    private func number(_ arguments: [JSValue], _ index: Int) -> Double? {
        guard index < arguments.count, arguments[index].isNumber else { return nil }
        return arguments[index].toDouble()
    }

    private func bool(_ arguments: [JSValue], _ index: Int) -> Bool {
        index < arguments.count && arguments[index].toBool()
    }

    private func bson(_ arguments: [JSValue], _ index: Int) throws -> BSONValue {
        guard index < arguments.count, let reader else { throw ShellNativeError.usage("A value is missing.") }
        return try reader.bson(arguments[index].jsValueRef)
    }

    private func document(_ arguments: [JSValue], _ index: Int, what: String) throws -> BSONDocument {
        guard case .document(let document) = try bson(arguments, index) else { throw ShellNativeError.usage("The \(what) must be a document.") }
        return document
    }

    // MARK: Output and text

    private func output(_ arguments: [JSValue]) throws -> Any? {
        currentRun?.continuation.yield(.output(string(arguments, 0)))
        return nil
    }

    private func format(_ arguments: [JSValue]) throws -> Any? {
        guard let reader, !arguments.isEmpty else { return "" }
        let style = ShellDisplay.Style(rawValue: string(arguments, 1)) ?? .auto
        return ShellDisplay.format(try reader.display(arguments[0].jsValueRef), style: style)
    }

    private func parseDecimal(_ arguments: [JSValue]) throws -> Any? {
        let text = string(arguments, 0)
        do {
            return ShellWire.hex(try Decimal128(parsing: text))
        } catch {
            let reason = switch error {
            case .invalidSyntax: "isn't a number"
            case .inexactRounding: "has more than the 34 significant digits Decimal128 holds"
            case .overflow: "is too large for Decimal128"
            case .underflow: "is too small for Decimal128"
            }
            throw ShellNativeError.usage("NumberDecimal(\"\(text)\") \(reason)")
        }
    }

    private func formatDecimal(_ arguments: [JSValue]) throws -> Any? {
        ShellWire.decimal(hex: string(arguments, 0))?.description ?? "NaN"
    }

    private func parseISODate(_ arguments: [JSValue]) throws -> Any? {
        guard let date = BSONDate(iso8601: string(arguments, 0)) else { return NSNull() }
        return Double(date.millisecondsSinceEpoch)
    }

    private func newObjectId(_ arguments: [JSValue]) throws -> Any? {
        if let seconds = number(arguments, 0) { return ObjectIdGenerator.next(date: Date(timeIntervalSince1970: seconds)).hex }
        return ObjectIdGenerator.next().hex
    }

    private func newUUID(_ arguments: [JSValue]) throws -> Any? {
        HexCoding.encode(Array(BSONBinary(uuid: UUID()).data))
    }

    private func checkBase64(_ arguments: [JSValue]) throws -> Any? {
        guard let data = Data(base64Encoded: string(arguments, 0)) else {
            throw ShellNativeError.usage("BinData needs base64 text, like BinData(0, \"AQID\")")
        }
        return data.base64EncodedString()
    }

    private func base64ToHex(_ arguments: [JSValue]) throws -> Any? {
        HexCoding.encode(Array(Data(base64Encoded: string(arguments, 0)) ?? Data()))
    }

    private func hexToBase64(_ arguments: [JSValue]) throws -> Any? {
        guard let bytes = HexCoding.decode(string(arguments, 0)) else { throw ShellNativeError.usage("The hex digits aren't valid.") }
        return Data(bytes).base64EncodedString()
    }

    private func bytesToBase64(_ arguments: [JSValue]) throws -> Any? {
        guard let values = arguments.first?.toArray() else { return "" }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(values.count)
        for value in values {
            guard let number = value as? NSNumber, let byte = UInt8(exactly: number.doubleValue) else {
                throw ShellNativeError.usage("Binary data needs bytes from 0 to 255.")
            }
            bytes.append(byte)
        }
        return Data(bytes).base64EncodedString()
    }

    private func utf8Length(_ arguments: [JSValue]) throws -> Any? {
        string(arguments, 0).utf8.count
    }

    private func sleep(_ arguments: [JSValue]) throws -> Any? {
        guard let run = currentRun else { return nil }
        let milliseconds = Int(min(max(number(arguments, 0) ?? 0, 0), Double(Int32.max)))
        if !run.token.sleep(milliseconds: milliseconds) { throw ShellNativeError.interrupted(nil) }
        return nil
    }

    private func ejsonStringify(_ arguments: [JSValue]) throws -> Any? {
        let value = try bson(arguments, 0)
        return ShellExtendedJSON.string(value, relaxed: bool(arguments, 1), indent: optionalString(arguments, 2))
    }

    private func ejsonParse(_ arguments: [JSValue]) throws -> Any? {
        guard let context else { return nil }
        var parser = ShellSyntaxParser(string(arguments, 0), mode: .json)
        let value: BSONValue
        do {
            value = try parser.parseTopLevelValue()
        } catch {
            throw ShellNativeError.usage("EJSON.parse: \(error.errorDescription ?? error.message)")
        }
        let writer = ShellWireWriter(context: context.jsGlobalContextRef)
        let tree = writer.makeProtected(value)
        defer { JSValueUnprotect(context.jsGlobalContextRef, tree) }
        return JSValue(jsValueRef: tree, in: context)
    }

    // MARK: The database

    private func runCommand(_ arguments: [JSValue]) throws -> Any? {
        let database = string(arguments, 0)
        let command = try document(arguments, 1, what: "command")
        let session = session
        let reply = try wait { try await session.runCommand(command, on: database) }
        return try jsValue(.document(reply))
    }

    private func openCursor(_ arguments: [JSValue]) throws -> Any? {
        let database = string(arguments, 0)
        let command = try document(arguments, 1, what: "command")
        let session = session
        let cursor = try wait { try await session.openCursor(command, on: database) }
        var number = 0
        if !cursor.isExhausted {
            number = nextCursorNumber
            nextCursorNumber += 1
            cursors[number] = cursor
        }
        return try batchObject(id: number, documents: cursor.firstBatch, exhausted: cursor.isExhausted)
    }

    private func nextBatch(_ arguments: [JSValue]) throws -> Any? {
        let number = Int(self.number(arguments, 0) ?? 0)
        guard let cursor = cursors[number] else { return try batchObject(id: number, documents: [], exhausted: true) }
        let size = self.number(arguments, 1).map { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        do {
            let documents = try wait { try await cursor.nextBatch(size: size) }
            if cursor.isExhausted { cursors[number] = nil }
            return try batchObject(id: number, documents: documents, exhausted: cursor.isExhausted)
        } catch {
            cursors[number] = nil
            throw error
        }
    }

    private func closeCursor(_ arguments: [JSValue]) throws -> Any? {
        let number = Int(self.number(arguments, 0) ?? 0)
        guard let cursor = cursors.removeValue(forKey: number) else { return nil }
        if currentRun?.token.isInterrupted == true {
            Task.detached { await cursor.close() }
            return nil
        }
        _ = try? wait { await cursor.close() }
        return nil
    }

    private func batchObject(id: Int, documents: [BSONDocument], exhausted: Bool) throws -> JSValue {
        guard let context else { throw ShellNativeError.usage("The shell isn't running.") }
        let object: JSValue = JSValue(newObjectIn: context)
        object.setObject(id, forKeyedSubscript: "id" as NSString)
        object.setObject(try jsValue(documents: documents), forKeyedSubscript: "documents" as NSString)
        object.setObject(exhausted, forKeyedSubscript: "exhausted" as NSString)
        return object
    }

    /// Inserts through the session, which splits the documents by the server's limits. Returns `{ inserted,
    /// writeErrors, writeConcernError }`.
    private func insert(_ arguments: [JSValue]) throws -> Any? {
        let namespace = CollectionNamespace(database: string(arguments, 0), collection: string(arguments, 1))
        guard case .array(let values) = try bson(arguments, 2) else { throw ShellNativeError.usage("insert needs documents.") }
        var batch = RawDocumentBatch()
        for value in values {
            guard case .document(let document) = value else { throw ShellNativeError.usage("insert needs documents.") }
            try batch.append(document)
        }
        var writeOptions = WriteOptions(ordered: bool(arguments, 3), bypassDocumentValidation: bool(arguments, 4))
        if let comment = optionalString(arguments, 5) { writeOptions.comment = comment }
        let session = session
        let options = writeOptions
        let documents = batch
        let result = try wait { try await session.insert(documents, into: namespace, options: options) }
        var reply: BSONDocument = ["inserted": .integer(result.inserted)]
        reply.append("writeErrors", .array(result.writeErrors.map { error in
            var entry: BSONDocument = ["index": .integer(error.index)]
            if let code = error.error.code { entry.append("code", .integer(code)) }
            if let codeName = error.error.codeName { entry.append("codeName", .string(codeName)) }
            entry.append("errmsg", .string(error.error.message))
            if let keyPattern = error.keyPattern { entry.append("keyPattern", .document(keyPattern)) }
            return .document(entry)
        }))
        if let concern = result.writeConcernError {
            var entry: BSONDocument = ["errmsg": .string(concern.message)]
            if let code = concern.code { entry.append("code", .integer(code)) }
            if let codeName = concern.codeName { entry.append("codeName", .string(codeName)) }
            reply.append("writeConcernError", .document(entry))
        }
        return try jsValue(.document(reply))
    }

    private func databases(_ arguments: [JSValue]) throws -> Any? {
        let session = session
        let databases = try wait { try await session.databases() }
        let documents: [BSONDocument] = databases.map { info in
            var document: BSONDocument = ["name": .string(info.name)]
            document.append("sizeOnDisk", info.sizeOnDisk.map(BSONValue.int64) ?? .null)
            document.append("empty", info.isEmpty.map(BSONValue.bool) ?? .null)
            return document
        }
        return try jsValue(documents: documents)
    }

    private func collections(_ arguments: [JSValue]) throws -> Any? {
        let database = string(arguments, 0)
        let session = session
        let collections = try wait { try await session.collections(in: database) }
        let documents: [BSONDocument] = collections.map { info in
            let type = switch info.kind {
            case .collection: "collection"
            case .view: "view"
            case .timeseries: "timeseries"
            case .other(let name): name
            }
            return ["name": .string(info.name), "type": .string(type)]
        }
        return try jsValue(documents: documents)
    }

    /// Asks the app before a write that changes or deletes data. A read-only connection refuses first, without asking.
    private func confirm(_ arguments: [JSValue]) throws -> Any? {
        if session.profile.isReadOnly { throw DatabaseError.readOnly }
        guard let ask = options.confirm else { return true }
        let question = ShellConfirmation(title: string(arguments, 0), detail: string(arguments, 1))
        return try wait { await ask(question) }
    }

    private func databaseChanged(_ arguments: [JSValue]) throws -> Any? {
        let name = string(arguments, 0)
        database = name
        databaseDidChange(name)
        currentRun?.continuation.yield(.databaseChanged(name))
        return nil
    }

    private func defaultMaxTimeMS(_ arguments: [JSValue]) throws -> Any? {
        options.maxTimeMS ?? CommandBuilder.defaultFindMaxTimeMS
    }

    /// The comment the shell's own commands carry, for servers that take one on every command (4.4 and later).
    private func defaultComment(_ arguments: [JSValue]) throws -> Any? {
        session.server.maxWireVersion >= ShellRuntime.commentWireVersion ? CommandBuilder.defaultComment : NSNull()
    }

    /// MongoDB 4.4's wire version, the first whose commands all take a `comment`.
    static let commentWireVersion = 9
}
