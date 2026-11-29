import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: What every module type's editor has

/// Where an editor stands: reading its key, showing it, or showing why it can't.
enum RedisModulePhase: Equatable {
    /// Reading the key for the first time.
    case loading
    /// The value is on screen.
    case ready
    /// The server doesn't have this type of key: the Kit's sentence (“This server doesn’t have time series…”).
    case unavailable(String)
    /// The key couldn't be read: why, as a sentence.
    case failed(String)
    /// The key isn't there any more: it expired, or something deleted or renamed it.
    case missing
    /// The key holds another type of value now.
    case retyped(RedisKeyType)
}

/// A line under an editor's bar: what went wrong, or what was just done.
struct RedisModuleNotice: Equatable {
    var text: String
    var isError: Bool

    static func error(_ text: String) -> RedisModuleNotice { RedisModuleNotice(text: text, isError: true) }
    static func done(_ text: String) -> RedisModuleNotice { RedisModuleNotice(text: text, isError: false) }
}

/// The sentences the editors share.
enum RedisModuleText {
    /// Why nothing can be changed on a read-only connection: the tooltip of every disabled edit.
    static let readOnly = "This connection is read-only, so PuggleDB doesn’t change anything on it."
    /// What an editor says when its connection isn't connected.
    static let notConnected = "The connection isn’t connected. Reconnect it to see the key."
}

/// A module type's editor: the model behind one of the views in ModuleTypes/. It reads the key through the Kit's
/// service for its type, shows where it stands (`phase`) and what just happened (`notice`), asks before changes as the
/// connection's environment requires (`context.confirm`), and tells the Browser what changed (`context.changed`). When a
/// read or a change fails it finds out whether the key vanished or changed type, and if so says so and tells the
/// Browser.
@MainActor
protocol RedisModuleEditor: AnyObject, Observable {
    var context: RedisKeyContext { get }
    var phase: RedisModulePhase { get set }
    var notice: RedisModuleNotice? { get set }
    /// A change is being sent: the editor's buttons wait.
    var isWorking: Bool { get set }
    /// Reads the key again, keeping what can be kept (the range, the selection, what's expanded).
    func reload() async
}

extension RedisModuleEditor {
    /// Whether changes can be made: never on a read-only connection.
    var canEdit: Bool { !context.isReadOnly }

    /// The tooltip of a disabled edit: why it's disabled, when it's because the connection is read-only.
    var readOnlyHelp: String? { context.isReadOnly ? RedisModuleText.readOnly : nil }

    /// Reads with the session: the work's errors become the phase (on a first read, or a read that replaces what's
    /// shown) or a notice (a read beside what's shown, `quietly`). Says whether it worked.
    @discardableResult
    func read(replacing: Bool = true, _ work: (any RedisSession) async throws -> Void) async -> Bool {
        guard let session = context.session else {
            if replacing { phase = .failed(RedisModuleText.notConnected) } else { notice = .error(RedisModuleText.notConnected) }
            return false
        }
        do {
            try await work(session)
            if replacing { phase = .ready }
            return true
        } catch {
            await handle(error, replacing: replacing)
            return false
        }
    }

    /// Makes a change: on a read-only connection it says why not; otherwise it asks as the connection's environment
    /// requires (`risk`, with the title, message and action button), runs the work, shows `done` (or the work's own
    /// sentence) and tells the Browser what changed: the work returns `.deleted` when the key went with it, else the
    /// value changed. Says whether the change was made.
    @discardableResult
    func change(_ risk: RedisChangeRisk, title: String, message: String, action: String, done: String? = nil,
                _ work: (any RedisSession) async throws -> RedisModuleChangeResult) async -> Bool {
        guard canEdit else {
            notice = .error(RedisModuleText.readOnly)
            return false
        }
        guard let session = context.session else {
            notice = .error(RedisModuleText.notConnected)
            return false
        }
        guard await context.confirm(risk, title, message, action) else { return false }
        isWorking = true
        defer { isWorking = false }
        do {
            let result = try await work(session)
            if let text = result.message ?? done { notice = .done(text) } else { notice = nil }
            if result.keyDeleted {
                phase = .missing
                context.changed(.deleted)
            } else {
                context.changed(.valueChanged)
            }
            return true
        } catch {
            await handle(error, replacing: false)
            return false
        }
    }

    /// Turns an error into what the editor shows: nothing for a cancelled read; a lost connection marks the connection
    /// failed; a server without the type says so; a key that vanished or changed type says so and tells the Browser;
    /// anything else is shown as the Kit's (or server's) sentence.
    func handle(_ error: any Error, replacing: Bool) async {
        if error is CancellationError { return }
        if context.connection.noteFailure(error) {
            let text = "The connection was lost: " + OpenConnection.message(error)
            if replacing { phase = .failed(text) } else { notice = .error(text) }
            return
        }
        if let text = RedisModuleErrors.unavailableMessage(error) {
            phase = .unavailable(text)
            return
        }
        if error is RedisModuleMissingKey {
            keyGone(await RedisModuleKeyCheck.state(of: context).flatMap { $0 == .present ? nil : $0 } ?? .missing)
            return
        }
        if RedisModuleErrors.mayBeAboutTheKey(error), let state = await RedisModuleKeyCheck.state(of: context), state != .present {
            keyGone(state)
            return
        }
        let text = OpenConnection.message(error)
        if replacing { phase = .failed(text) } else { notice = .error(text) }
    }

    /// Shows that the key vanished or holds another type now, and tells the Browser.
    func keyGone(_ state: RedisModuleKeyState) {
        switch state {
        case .present:
            return
        case .missing:
            phase = .missing
            context.changed(.deleted)
        case .otherType(let type):
            phase = .retyped(type)
            context.changed(.valueChanged)
        }
    }

    /// Copies text to the pasteboard and says so.
    func copy(_ text: String, saying what: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notice = .done("Copied \(what).")
    }
}

/// What a change did: whether the key went with it, and a sentence saying what was done.
struct RedisModuleChangeResult {
    var keyDeleted = false
    var message: String?

    static let changed = RedisModuleChangeResult()
    static let deleted = RedisModuleChangeResult(keyDeleted: true)
    static func saying(_ message: String, keyDeleted: Bool = false) -> RedisModuleChangeResult {
        RedisModuleChangeResult(keyDeleted: keyDeleted, message: message)
    }
}

// MARK: The key's state

/// What an editor's read throws when a reply says the key isn't there (`VINFO` answering nil, `XINFO` of no key…):
/// the editor then finds out what's there now and says so.
struct RedisModuleMissingKey: Error {}

/// Whether a key is still there, and still of the type an editor shows.
enum RedisModuleKeyState: Equatable {
    case present
    case missing
    case otherType(RedisKeyType)
}

/// Finding out whether an editor's key vanished or changed type, after a reply that might mean so.
enum RedisModuleKeyCheck {
    /// The key's state now (`TYPE`); nil when the server couldn't say.
    @MainActor
    static func state(of context: RedisKeyContext) async -> RedisModuleKeyState? {
        guard let session = context.session else { return nil }
        let key = context.key, database = context.database
        guard let reply = try? await session.send(RedisCommand("TYPE", RedisArgument(key.bytes)), database: database),
              let name = reply.string else { return nil }
        let type = RedisKeyType(rawValue: name)
        if type == .none { return .missing }
        return type == context.type ? .present : .otherType(type)
    }
}

// MARK: Errors

/// Reading the Kit's errors for the editors.
enum RedisModuleErrors {
    /// The Kit's sentence when the server doesn't have a type (“This server doesn’t have …”), else nil.
    static func unavailableMessage(_ error: any Error) -> String? {
        switch error {
        case RedisJSONDocumentError.unavailable, RedisTimeSeriesError.unavailable, RedisProbabilisticError.unavailable,
             RedisVectorSetError.unavailable, RedisGraphKeyError.unavailable, RedisArrayKeyError.unavailable:
            OpenConnection.message(error)
        default:
            nil
        }
    }

    /// Whether an error could mean the key vanished or changed type, so it's worth asking the server: an error reply
    /// (`WRONGTYPE`, “no such key”, “key does not exist”…) or a path or element that isn't there. Errors PuggleDB
    /// raised before sending anything (a bad ID, a vector of the wrong size) aren't.
    static func mayBeAboutTheKey(_ error: any Error) -> Bool {
        switch error {
        case is RedisError: true
        case RedisJSONDocumentError.notFound, RedisJSONDocumentError.wrongType: true
        case DatabaseError.invalidReply: true
        default: false
        }
    }
}

// MARK: Formatting

/// How the editors write times, durations, sizes and counts.
enum RedisModuleFormat {
    /// A moment as Settings write Redis timestamps: in their format, in UTC or this Mac's time zone as they say. When
    /// the app's settings can't be reached, the Mac's own way in its time zone.
    @MainActor
    static func timestamp(_ date: Date, in context: RedisKeyContext) -> String {
        if let settings = context.connection.workspace?.app?.settings { return settings.redisTimestamp(date) }
        return RedisTimestampFormat.system.string(from: date, timeZone: .current)
    }

    /// A timestamp in milliseconds since 1970, written as Settings say.
    @MainActor
    static func timestamp(milliseconds: Int64, in context: RedisKeyContext) -> String {
        timestamp(Date(timeIntervalSince1970: Double(milliseconds) / 1000), in: context)
    }

    /// The time zone Settings show Redis timestamps in, for the date pickers and the chart, so what's picked and drawn
    /// reads like what's written.
    @MainActor
    static func timeZone(for context: RedisKeyContext) -> TimeZone {
        guard let settings = context.connection.workspace?.app?.settings, settings.dateDisplay == .utc else { return .current }
        return TimeZone(identifier: "UTC") ?? .current
    }

    /// A length of time given in milliseconds, in its two largest units: “350 ms”, “12 s”, “4 min 2 s”, “3 h 12 min”,
    /// “2 d 4 h”.
    static func duration(milliseconds: Int64) -> String {
        let value = max(0, milliseconds)
        if value < 1000 { return "\(value) ms" }
        let seconds = value / 1000
        if seconds < 60 { return "\(seconds) s" }
        let minutes = seconds / 60
        if minutes < 60 { return seconds % 60 == 0 ? "\(minutes) min" : "\(minutes) min \(seconds % 60) s" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours) h" : "\(hours) h \(minutes % 60) min" }
        let days = hours / 24
        return hours % 24 == 0 ? "\(days.formatted()) d" : "\(days.formatted()) d \(hours % 24) h"
    }

    /// A count with its noun, singular or plural: “1 entry”, “1,204 entries”.
    static func count(_ value: Int, _ singular: String, _ plural: String) -> String {
        "\(value.formatted()) \(value == 1 ? singular : plural)"
    }

    /// A count of 64 bits with its noun.
    static func count(_ value: Int64, _ singular: String, _ plural: String) -> String {
        "\(value.formatted()) \(value == 1 ? singular : plural)"
    }

    /// A size in bytes, as the Finder writes sizes.
    static func bytes(_ value: Int64) -> String { value.fileSize }

    /// A number as text that reads back exactly: integers without a fraction, others the shortest way.
    static func number(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value > 0 ? "Infinity" : "-Infinity" }
        if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
        return RedisArgument.text(value)
    }

    /// An estimate, to six significant digits: “68.0594”, “121.865”.
    static func estimate(_ value: Double) -> String {
        value.isFinite ? value.formatted(.number.precision(.significantDigits(1...6))) : number(value)
    }

    /// Bytes as one line for a cell: the value as the Format menu says, cut to `limit` characters.
    @MainActor
    static func cell(_ data: Data, role: RedisValueFormat.Role, in context: RedisKeyContext, limit: Int = 200) -> String {
        context.formatted(data, role: role).summary(limit: limit)
    }
}

// MARK: Reading what's typed

/// Turning what a person types into bytes and numbers.
enum RedisModuleInput {
    /// Text as bytes: with the ASCII format, `\xHH` escapes stand for other bytes; otherwise UTF-8.
    static func bytes(_ text: String, format: RedisValueFormat) throws -> Data {
        format == .ascii ? try RedisTextEscaping.asciiUnescape(text) : Data(text.utf8)
    }

    /// The non-empty lines of text, each trimmed of spaces at its ends.
    static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Numbers separated by commas, spaces or lines; nil when one isn't a number.
    static func numbers(_ text: String) -> [Double]? {
        let parts = text.split { $0 == "," || $0.isWhitespace }
        var values: [Double] = []
        for part in parts {
            guard let value = Double(part), value.isFinite else { return nil }
            values.append(value)
        }
        return values
    }

    /// A whole number, ignoring spaces and the thousands separators a person might type.
    static func integer(_ text: String) -> Int64? {
        Int64(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: ""))
    }

    /// An index of an array: a whole number from 0, as decimal digits.
    static func index(_ text: String) -> UInt64? {
        UInt64(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "_", with: ""))
    }
}
