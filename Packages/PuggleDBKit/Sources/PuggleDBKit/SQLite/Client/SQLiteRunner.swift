import Foundation
internal import CSQLite

// MARK: Requests and steps

/// What a run was asked to do.
struct SQLiteRunRequest: Sendable {
    var sql: String
    var parameters: [RelationalParameter]
    var options: RelationalExecuteOptions
    var signal: SQLiteRunSignal
}

/// Why a run ended without finishing.
enum SQLiteRunFailure: Sendable {
    /// Stopped by `cancel()` or by its task's cancellation.
    case cancelled
    /// Its time limit ran out.
    case timeout
    /// The connection was closed under it.
    case closed
}

/// What one `advance` gave: events to hand over, and whether the run is over (and how).
struct SQLiteRunStep: Sendable {
    var events: [RelationalEvent] = []
    var isLast = false
    var failure: SQLiteRunFailure?

    static func ending(failure: SQLiteRunFailure?, events: [RelationalEvent] = []) -> SQLiteRunStep {
        SQLiteRunStep(events: events, isLast: true, failure: failure)
    }
}

/// A run's place in its SQL, kept by the handle between steps.
struct SQLiteRunState {
    let request: SQLiteRunRequest
    /// The SQL as nul-terminated UTF-8, and where the next statement starts in it.
    let sql: ContiguousArray<CChar>
    var offset = 0
    /// The statement whose rows are being read; nil between statements.
    var statement: OpaquePointer?
    /// Where that statement begins in `sql`, in bytes.
    var statementStart = 0
    /// The statement has a row that's been stepped to and not read yet.
    var hasRow = false
    var rowsInResult = 0
    var keptInResult = 0
    var binder: SQLiteBinder
    /// Whether the handle was in autocommit after the last statement, to tell when a transaction began or ended.
    var autocommit: Bool

    var signal: SQLiteRunSignal { request.signal }

    init(request: SQLiteRunRequest, autocommit: Bool) {
        self.request = request
        sql = request.sql.utf8CString
        binder = SQLiteBinder(parameters: request.parameters)
        self.autocommit = autocommit
    }
}

// MARK: Stepping

/// Steps a run's statements on a handle, from the handle's executor: each `advance` prepares statements (`prepare_v3`,
/// one at a time from where the last ended) and steps them until it has something to hand over: a result set's columns,
/// a batch of rows, a result's end, a count, a change of transaction, or the error that ends the run.
struct SQLiteRunner {
    let db: OpaquePointer
    let file: SQLiteFileFacts

    /// Rows in one batch at most, and about how much of their text.
    static let batchRows = 500
    static let batchBytes = 4 << 20

    func advance(_ state: inout SQLiteRunState) -> SQLiteRunStep {
        var events: [RelationalEvent] = []
        while true {
            if state.signal.isCancelled || state.signal.isTimedOut { return stop(&state, events: events) }
            if let statement = state.statement {
                if let end = readRows(statement, &state, into: &events) { return end }
                if !events.isEmpty { return SQLiteRunStep(events: events) }
                continue
            }
            // The next statement.
            let start = state.offset
            let remaining = state.sql.count - 1 - start
            guard remaining > 0 else { return .ending(failure: nil, events: events) }
            var statement: OpaquePointer?
            var next = state.sql.count - 1
            let code = state.sql.withUnsafeBufferPointer { buffer in
                var tail: UnsafePointer<CChar>?
                let code = sqlite3_prepare_v3(db, buffer.baseAddress! + start, Int32(clamping: remaining), 0, &statement, &tail)
                if let tail { next = tail - buffer.baseAddress! }
                return code
            }
            state.offset = max(next, start)
            guard code == SQLITE_OK else { return fail(&state, code: code, statementStart: start, events: events) }
            guard let statement else {
                // Only a comment or spaces were left.
                if state.offset == start { return .ending(failure: nil, events: events) }
                continue
            }
            state.statement = statement
            state.statementStart = start
            do {
                try state.binder.bind(statement, db: db)
            } catch {
                return end(&state, with: error, events: events)
            }
            let columnCount = sqlite3_column_count(statement)
            let stepped = sqlite3_step(statement)
            guard stepped == SQLITE_ROW || stepped == SQLITE_DONE else {
                return fail(&state, code: stepped, statementStart: start, events: events)
            }
            if columnCount > 0 {
                events.append(.columns(Self.columns(of: statement, count: columnCount, hasRow: stepped == SQLITE_ROW)))
                state.hasRow = stepped == SQLITE_ROW
                state.rowsInResult = 0
                state.keptInResult = 0
                if !state.hasRow { finishStatement(&state, into: &events) }
                return SQLiteRunStep(events: events)
            }
            if let verb = SQLiteStatementVerb(statement), verb.changesRows {
                let count = Int(sqlite3_changes64(db))
                events.append(.rowsAffected(count, summary: verb.summary(count)))
            }
            finishStatement(&state, into: &events)
        }
    }

    /// Reads rows into a batch: returns a step that ends the run when stepping fails, else nil once the batch is full or
    /// the result set is over (its end and the statement's aftermath added to `events`).
    private func readRows(_ statement: OpaquePointer, _ state: inout SQLiteRunState, into events: inout [RelationalEvent]) -> SQLiteRunStep? {
        let options = state.request.options
        var rows: [RelationalRow] = []
        var truncated: Set<RelationalCellIndex> = []
        var bytes = 0
        let columnCount = Int(sqlite3_column_count(statement))
        while true {
            if state.hasRow {
                state.rowsInResult += 1
                if options.maxRows.map({ state.keptInResult < $0 }) ?? true {
                    var row: RelationalRow = []
                    row.reserveCapacity(columnCount)
                    for column in 0..<columnCount {
                        let (value, cut) = Self.value(statement, column: Int32(column), maxLength: options.maxValueLength)
                        if cut { truncated.insert(RelationalCellIndex(row: rows.count, column: column)) }
                        bytes += value?.utf8.count ?? 0
                        row.append(value)
                    }
                    rows.append(row)
                    state.keptInResult += 1
                }
                state.hasRow = false
                if rows.count >= Self.batchRows || bytes >= Self.batchBytes {
                    events.append(.rows(RelationalRowBatch(rows: rows, truncatedCells: truncated)))
                    return nil
                }
            }
            if state.signal.isCancelled || state.signal.isTimedOut {
                if !rows.isEmpty { events.append(.rows(RelationalRowBatch(rows: rows, truncatedCells: truncated))) }
                return stop(&state, events: events)
            }
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                state.hasRow = true
                continue
            }
            if !rows.isEmpty { events.append(.rows(RelationalRowBatch(rows: rows, truncatedCells: truncated))) }
            guard code == SQLITE_DONE else { return fail(&state, code: code, statementStart: state.statementStart, events: events) }
            events.append(.resultEnded(rowCount: state.rowsInResult, summary: state.rowsInResult == 1 ? "1 row" : "\(state.rowsInResult) rows"))
            finishStatement(&state, into: &events)
            return nil
        }
    }

    /// After a statement ends: it's finalized, and a transaction it began or ended is said.
    private func finishStatement(_ state: inout SQLiteRunState, into events: inout [RelationalEvent]) {
        sqlite3_finalize(state.statement)
        state.statement = nil
        state.hasRow = false
        noteTransaction(&state, into: &events)
    }

    private func noteTransaction(_ state: inout SQLiteRunState, into events: inout [RelationalEvent]) {
        let autocommit = sqlite3_get_autocommit(db) != 0
        guard autocommit != state.autocommit else { return }
        state.autocommit = autocommit
        events.append(.transactionStatus(autocommit ? .idle : .inTransaction))
    }

    /// Ends the run at a failing statement: stopped or out of time when it was asked to stop, else with SQLite's error
    /// as the run's last message.
    private func fail(_ state: inout SQLiteRunState, code: Int32, statementStart: Int, events: [RelationalEvent]) -> SQLiteRunStep {
        if state.signal.isCancelled || state.signal.isTimedOut { return stop(&state, events: events) }
        var error = SQLiteErrors.error(db, code: code, file: file)
        if let offset = SQLiteErrors.offset(db) {
            error.serverMessage.position = state.sql.withUnsafeBufferPointer { buffer in
                SQLiteErrors.characterPosition(in: buffer, byteOffset: statementStart + offset)
            }
        }
        return end(&state, with: error, events: events)
    }

    private func end(_ state: inout SQLiteRunState, with error: SQLiteError, events: [RelationalEvent]) -> SQLiteRunStep {
        var events = events
        sqlite3_finalize(state.statement)
        state.statement = nil
        events.append(.message(error.serverMessage))
        noteTransaction(&state, into: &events)
        return .ending(failure: nil, events: events)
    }

    private func stop(_ state: inout SQLiteRunState, events: [RelationalEvent]) -> SQLiteRunStep {
        var events = events
        sqlite3_finalize(state.statement)
        state.statement = nil
        noteTransaction(&state, into: &events)
        return .ending(failure: state.signal.isTimedOut ? .timeout : .cancelled, events: events)
    }

    // MARK: Columns and values

    static func columns(of statement: OpaquePointer, count: Int32, hasRow: Bool) -> [RelationalColumn] {
        (0..<count).map { index in
            let name = sqlite3_column_name(statement, index).map { String(cString: $0) } ?? ""
            let declared = sqlite3_column_decltype(statement, index).map { String(cString: $0) }
            var type = SQLiteValueModel.columnType(declared: declared)
            if declared == nil, hasRow { type.category = SQLiteValueModel.category(storageClass: sqlite3_column_type(statement, index)) }
            var origin: RelationalColumnOrigin?
            if let table = sqlite3_column_table_name(statement, index), let column = sqlite3_column_origin_name(statement, index) {
                let schema = sqlite3_column_database_name(statement, index).map { String(cString: $0) } ?? "main"
                origin = RelationalColumnOrigin(object: RelationalObjectRef(database: schema, schema: "", name: String(cString: table)),
                                                column: String(cString: column))
            }
            return RelationalColumn(name: name, type: type, origin: origin)
        }
    }

    /// A column's value in the current row as canonical text (`SQLiteValueModel`), and whether it was cut at `maxLength`
    /// characters (text) or bytes (blobs).
    static func value(_ statement: OpaquePointer, column: Int32, maxLength: Int?) -> (String?, Bool) {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER:
            return (String(sqlite3_column_int64(statement, column)), false)
        case SQLITE_FLOAT:
            return (SQLiteValueModel.text(of: sqlite3_column_double(statement, column)), false)
        case SQLITE_TEXT:
            guard let text = sqlite3_column_text(statement, column) else { return ("", false) }
            let count = Int(sqlite3_column_bytes(statement, column))
            let string = String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)
            if let maxLength, count > maxLength, string.count > maxLength { return (String(string.prefix(maxLength)), true) }
            return (string, false)
        case SQLITE_BLOB:
            let bytes = sqlite3_column_blob(statement, column)
            let count = Int(sqlite3_column_bytes(statement, column))
            let kept = maxLength.map { min($0, count) } ?? count
            return (SQLiteValueModel.hex(UnsafeRawBufferPointer(start: bytes, count: bytes == nil ? 0 : kept)), kept < count)
        default:
            return (nil, false)
        }
    }
}

// MARK: Parameters

/// Binds a run's parameters to its statements as each is prepared. Positional ones (`?`, `?NNN`) are taken in order
/// across the run's statements; named ones (`:name`, `@name`, `$name`) by name, with or without their sign, in every
/// statement that names them. A statement's parameter with no value is an error.
struct SQLiteBinder: Sendable {
    let parameters: [RelationalParameter]
    /// Positional parameters taken by earlier statements.
    private var positionalBase = 0

    init(parameters: [RelationalParameter]) {
        self.parameters = parameters
    }

    mutating func bind(_ statement: OpaquePointer, db: OpaquePointer) throws(SQLiteError) {
        let count = sqlite3_bind_parameter_count(statement)
        guard count > 0 else { return }
        let positional = parameters.filter { $0.name == nil }
        var used = 0
        for index in 1...count {
            let name = sqlite3_bind_parameter_name(statement, index).map { String(cString: $0) }
            let parameter: RelationalParameter?
            if let name, !name.hasPrefix("?") {
                let bare = String(name.dropFirst())
                parameter = parameters.first { $0.name == name } ?? parameters.first { $0.name.map { Self.bare($0) == bare } ?? false }
            } else {
                let number = name.flatMap { Int($0.dropFirst()) } ?? Int(index)
                used = max(used, number)
                let place = positionalBase + number - 1
                parameter = positional.indices.contains(place) ? positional[place] : nil
            }
            guard let parameter else {
                throw SQLiteError(.other, message: "The statement’s parameter \(name ?? "?\(index)") has no value.")
            }
            let code = Self.bind(parameter, to: statement, at: index)
            guard code == SQLITE_OK else { throw SQLiteErrors.error(db, code: code, file: .unnamed) }
        }
        positionalBase += used
    }

    private static func bare(_ name: String) -> String {
        guard let first = name.first, ":@$".contains(first) else { return name }
        return String(name.dropFirst())
    }

    /// Binds one value: NULL for nil; a whole number for integer and boolean types when the text is one; a double for
    /// floating-point types when it reads as one; bytes for binary types written `0x…`; text otherwise (SQLite's affinity
    /// makes it a number where the column wants one).
    static func bind(_ parameter: RelationalParameter, to statement: OpaquePointer, at index: Int32) -> Int32 {
        guard let text = parameter.value else { return sqlite3_bind_null(statement, index) }
        switch parameter.type?.category {
        case .integer?, .boolean?:
            if let number = Int64(text) { return sqlite3_bind_int64(statement, index, number) }
        case .floatingPoint?:
            if let number = Double(text) { return sqlite3_bind_double(statement, index, number) }
        case .binary?:
            if let bytes = SQLiteValueModel.bytes(ofHex: text) {
                guard !bytes.isEmpty else { return sqlite3_bind_zeroblob(statement, index, 0) }
                return bytes.withUnsafeBytes { sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), SQLiteValueModel.transient) }
            }
        default:
            break
        }
        var utf8Text = text
        return utf8Text.withUTF8 { utf8 in
            guard let base = utf8.baseAddress, !utf8.isEmpty else { return sqlite3_bind_text(statement, index, "", 0, SQLiteValueModel.transient) }
            return base.withMemoryRebound(to: CChar.self, capacity: utf8.count) {
                sqlite3_bind_text64(statement, index, $0, UInt64(utf8.count), SQLiteValueModel.transient, UInt8(SQLITE_UTF8))
            }
        }
    }
}

// MARK: What a statement does

/// The verb of a statement that changes rows, read from its text: INSERT, REPLACE, UPDATE or DELETE, after comments and
/// a WITH clause. SQLite counts the rows only those change, so only they report a count.
enum SQLiteStatementVerb: Sendable {
    case insert, replace, update, delete, other

    init?(_ statement: OpaquePointer) {
        guard sqlite3_stmt_readonly(statement) == 0, let text = sqlite3_sql(statement) else { return nil }
        self = Self.verb(of: String(cString: text))
    }

    var changesRows: Bool { self != .other }

    /// "1 row inserted", "3 rows deleted".
    func summary(_ count: Int) -> String {
        let rows = count == 1 ? "1 row" : "\(count) rows"
        switch self {
        case .insert: return rows + " inserted"
        case .replace: return rows + " inserted or replaced"
        case .update: return rows + " updated"
        case .delete: return rows + " deleted"
        case .other: return rows
        }
    }

    /// The first word that says what a statement does, skipping comments, quoted text and a WITH clause's tables.
    static func verb(of sql: String) -> SQLiteStatementVerb {
        var scanner = SQLiteWordScanner(sql)
        guard var word = scanner.nextWord() else { return .other }
        if word == "WITH" {
            // The statement's own verb is the first word outside parentheses after the common table expressions.
            while let next = scanner.nextWord(atDepthZero: true) {
                if ["SELECT", "INSERT", "REPLACE", "UPDATE", "DELETE", "VALUES"].contains(next) {
                    word = next
                    break
                }
            }
        }
        switch word {
        case "INSERT": return .insert
        case "REPLACE": return .replace
        case "UPDATE": return .update
        case "DELETE": return .delete
        default: return .other
        }
    }
}

/// Reads the words of SQL in upper case, skipping spaces, comments and quoted names and text.
struct SQLiteWordScanner {
    private let scalars: [Unicode.Scalar]
    private var index = 0
    private var depth = 0

    init(_ sql: String) {
        scalars = Array(sql.unicodeScalars)
    }

    /// The next word; with `atDepthZero`, the next one outside parentheses.
    mutating func nextWord(atDepthZero: Bool = false) -> String? {
        while index < scalars.count {
            let scalar = scalars[index]
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            switch scalar {
            case "-" where next == "-":
                while index < scalars.count, scalars[index] != "\n" { index += 1 }
            case "/" where next == "*":
                index += 2
                while index < scalars.count, !(scalars[index] == "*" && index + 1 < scalars.count && scalars[index + 1] == "/") { index += 1 }
                index += 2
            case "'", "\"", "`":
                skipQuoted(closing: scalar)
            case "[":
                skipQuoted(closing: "]")
            case "(":
                depth += 1
                index += 1
            case ")":
                depth = max(depth - 1, 0)
                index += 1
            default:
                if scalar.properties.isAlphabetic || scalar == "_" {
                    let start = index
                    while index < scalars.count, scalars[index].properties.isAlphabetic || scalars[index] == "_" || ("0"..."9").contains(scalars[index]) {
                        index += 1
                    }
                    if atDepthZero, depth > 0 { continue }
                    var word = ""
                    word.unicodeScalars.append(contentsOf: scalars[start..<index])
                    return word.uppercased()
                }
                index += 1
            }
        }
        return nil
    }

    private mutating func skipQuoted(closing: Unicode.Scalar) {
        index += 1
        while index < scalars.count {
            if scalars[index] == closing {
                // A doubled quote is one quote inside.
                if closing != "]", index + 1 < scalars.count, scalars[index + 1] == closing {
                    index += 2
                    continue
                }
                index += 1
                return
            }
            index += 1
        }
    }
}
