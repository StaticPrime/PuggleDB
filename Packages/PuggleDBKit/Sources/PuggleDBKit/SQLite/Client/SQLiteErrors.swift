import Foundation
internal import CSQLite

/// What sentences about a database file say: its name, and the folder to ask for when macOS keeps SQLite from making its
/// files beside it (nil when PuggleDB has the folder already).
struct SQLiteFileFacts: Sendable {
    var fileName: String
    var folderToAskFor: URL?

    static let unnamed = SQLiteFileFacts(fileName: "", folderToAskFor: nil)
}

/// SQLite's extended result codes this file tells apart: the header writes them as expressions, which Swift can't
/// import.
enum SQLiteExtendedCode {
    static let busyRecovery = SQLITE_BUSY | (1 << 8)
    static let cantOpenIsDirectory = SQLITE_CANTOPEN | (2 << 8)
    static let readOnlyRecovery = SQLITE_READONLY | (1 << 8)
    static let readOnlyCantLock = SQLITE_READONLY | (2 << 8)
    static let readOnlyRollback = SQLITE_READONLY | (3 << 8)
    static let readOnlyDatabaseMoved = SQLITE_READONLY | (4 << 8)
    static let readOnlyCantInit = SQLITE_READONLY | (5 << 8)
    static let readOnlyDirectory = SQLITE_READONLY | (6 << 8)
    static let constraintCheck = SQLITE_CONSTRAINT | (1 << 8)
    static let constraintForeignKey = SQLITE_CONSTRAINT | (3 << 8)
    static let constraintNotNull = SQLITE_CONSTRAINT | (5 << 8)
    static let constraintPrimaryKey = SQLITE_CONSTRAINT | (6 << 8)
    static let constraintUnique = SQLITE_CONSTRAINT | (8 << 8)
    static let constraintRowID = SQLITE_CONSTRAINT | (10 << 8)
    static let constraintDataType = SQLITE_CONSTRAINT | (12 << 8)
}

/// SQLite's failures as `SQLiteError`s with sentences, from the extended result code, SQLite's own message and the
/// system's error number.
enum SQLiteErrors {
    /// The connection was closed under the work.
    static var closed: SQLiteError { SQLiteError(.other, message: "The connection to the database was closed.") }

    /// The error a handle reports after `code` (its extended code when it has one). Once PuggleDB has read the file
    /// itself, macOS refusing SQLite a file is about the ones SQLite keeps beside it: the folder is asked for.
    static func error(_ db: OpaquePointer?, code: Int32, file: SQLiteFileFacts) -> SQLiteError {
        let extended = db.map { sqlite3_extended_errcode($0) } ?? code
        let resultCode = (extended & 0xFF) == (code & 0xFF) ? extended : code
        let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? String(cString: sqlite3_errstr(code))
        let systemError = db.map { sqlite3_system_errno($0) } ?? 0
        let mapped = Self.error(code: resultCode, message: message, systemError: systemError, fileName: file.fileName)
        guard mapped.reason == .fileAccessNeeded, let folder = file.folderToAskFor else { return mapped }
        return folderAccessNeeded(folder, fileName: file.fileName, code: resultCode, detail: message)
    }

    /// SQLite couldn't make or open a file beside the database (its journal, write-ahead log or the log's index):
    /// PuggleDB needs the folder.
    static func folderAccessNeeded(_ folder: URL, fileName: String, code: Int32 = 0, detail: String? = nil) -> SQLiteError {
        let file = fileName.isEmpty ? "the database" : "“\(fileName)”"
        return SQLiteError(.folderAccessNeeded(folder: folder), code: code,
                           message: "SQLite keeps files beside \(file) while it works, and macOS didn’t let PuggleDB make them. Give PuggleDB access to the folder “\(folder.lastPathComponent)” to go on.",
                           detail: detail)
    }

    /// The byte offset in the prepared SQL that the handle's last error points at, if it points at one.
    static func offset(_ db: OpaquePointer) -> Int? {
        let offset = sqlite3_error_offset(db)
        return offset >= 0 ? Int(offset) : nil
    }

    /// A byte offset into nul-terminated UTF-8 as a character position from 1 (Unicode scalars, as messages count them).
    static func characterPosition(in buffer: UnsafeBufferPointer<CChar>, byteOffset: Int) -> Int? {
        guard byteOffset >= 0, byteOffset < buffer.count else { return nil }
        let bytes = UnsafeRawBufferPointer(buffer).prefix(byteOffset)
        // Every scalar has one leading byte: the rest are 10xxxxxx.
        return bytes.reduce(1) { count, byte in byte & 0xC0 == 0x80 ? count : count + 1 }
    }

    /// The sentence for a result code and SQLite's message.
    static func error(code: Int32, message sqliteMessage: String, systemError: Int32 = 0, fileName: String) -> SQLiteError {
        let file = fileName.isEmpty ? "The database" : "“\(fileName)”"
        let detail = sqliteMessage.isEmpty ? nil : sqliteMessage
        switch code & 0xFF {
        case SQLITE_BUSY:
            return SQLiteError(.busy, code: code, message: code == SQLiteExtendedCode.busyRecovery
                               ? "\(file) is being recovered by another app after a crash. Try again in a moment."
                               : "\(file) is busy: another app, or another of PuggleDB’s connections, is writing to it. Try again once it’s done.",
                               detail: detail)
        case SQLITE_LOCKED:
            return SQLiteError(.busy, code: code, message: "A table is in use by another statement on this connection. Try again once it’s done.",
                               detail: detail)
        case SQLITE_READONLY:
            switch code {
            case SQLiteExtendedCode.readOnlyDatabaseMoved:
                return SQLiteError(.readOnly, code: code, message: "\(file) was moved or deleted while it was open. Reconnect to go on.", detail: detail)
            case SQLiteExtendedCode.readOnlyRecovery, SQLiteExtendedCode.readOnlyRollback:
                return SQLiteError(.readOnly, code: code, message: "\(file) needs recovering from a crash, which needs it opened read-write.",
                                   detail: detail)
            case SQLiteExtendedCode.readOnlyCantInit, SQLiteExtendedCode.readOnlyCantLock, SQLiteExtendedCode.readOnlyDirectory:
                return SQLiteError(.readOnly, code: code, message: "SQLite can’t write its files beside \(file), so it can only be read.", detail: detail)
            default:
                return SQLiteError(.readOnly, code: code, message: "\(file) can only be read: it was opened read-only, or the file can’t be written.",
                                   detail: detail)
            }
        case SQLITE_NOTADB:
            return SQLiteError(.notADatabase, code: code, message: notADatabase(fileName))
        case SQLITE_CANTOPEN:
            if systemError == EPERM {
                return SQLiteError(.fileAccessNeeded, code: code, message: "macOS didn’t let PuggleDB open \(file). Choose the file again to give PuggleDB access to it.",
                                   detail: detail)
            }
            if code == SQLiteExtendedCode.cantOpenIsDirectory {
                return SQLiteError(.cantOpen, code: code, message: "\(file) is a folder, not a database file.", detail: detail)
            }
            if systemError == ENOENT {
                return SQLiteError(.fileMissing, code: code, message: "\(file) isn’t there anymore.", detail: detail)
            }
            return SQLiteError(.cantOpen, code: code, message: "SQLite couldn’t open \(file)" + systemReason(systemError) + ".", detail: detail)
        case SQLITE_FULL:
            return SQLiteError(.diskFull, code: code, message: "The disk is full, so the change couldn’t be saved. Free some space and try again.", detail: detail)
        case SQLITE_CORRUPT:
            return SQLiteError(.corrupt, code: code, message: "\(file) is damaged: SQLite found part of it malformed.", detail: detail)
        case SQLITE_IOERR:
            if systemError == EPERM {
                return SQLiteError(.fileAccessNeeded, code: code, message: "macOS didn’t let PuggleDB read or write \(file). Choose the file again to give PuggleDB access to it.",
                                   detail: detail)
            }
            return SQLiteError(.other, code: code, message: "SQLite couldn’t read or write \(file)" + systemReason(systemError) + ".", detail: detail)
        case SQLITE_CONSTRAINT:
            return SQLiteError(.constraint, code: code, message: constraintSentence(code: code, message: sqliteMessage),
                               detail: detail)
        case SQLITE_INTERRUPT:
            return SQLiteError(.interrupted, code: code, message: "The statement was stopped.")
        case SQLITE_NOMEM:
            return SQLiteError(.other, code: code, message: "SQLite ran out of memory.")
        case SQLITE_TOOBIG:
            return SQLiteError(.other, code: code, message: "A value or a statement is bigger than SQLite allows.", detail: detail)
        case SQLITE_MISMATCH:
            return SQLiteError(.other, code: code, message: "A rowid must be a whole number.", detail: detail)
        case SQLITE_RANGE:
            return SQLiteError(.other, code: code, message: "A parameter’s number is outside the statement’s parameters.", detail: detail)
        case SQLITE_SCHEMA:
            return SQLiteError(.other, code: code, message: "The database’s structure changed while the statement was being prepared. Run it again.",
                               detail: detail)
        case SQLITE_AUTH:
            return SQLiteError(.other, code: code, message: "SQLite refused the statement.", detail: detail)
        default:
            // SQLite's own message says it best (a syntax error, a table that isn't there): as a sentence.
            return SQLiteError(.other, code: code, message: sentence(sqliteMessage.isEmpty ? String(cString: sqlite3_errstr(code)) : sqliteMessage))
        }
    }

    /// The one sentence for a file that isn't a SQLite database, whether its first bytes or SQLite said so.
    static func notADatabase(_ fileName: String) -> String {
        (fileName.isEmpty ? "The file" : "“\(fileName)”") + " isn’t a SQLite database, or it’s encrypted."
    }

    /// A constraint failure in a sentence that names the constraint: SQLite's messages say "UNIQUE constraint failed:
    /// orders.id", "NOT NULL constraint failed: orders.total", "CHECK constraint failed: positive_total" (its name, or
    /// its expression), "FOREIGN KEY constraint failed", "cannot store TEXT value in INTEGER column orders.qty"; a
    /// trigger's RAISE has its own message, kept.
    static func constraintSentence(code: Int32, message: String) -> String {
        let named = message.range(of: "constraint failed: ").map { String(message[$0.upperBound...]) }
        switch code {
        case SQLiteExtendedCode.constraintUnique:
            return "Another row already has this \(named.map { "value in \($0)" } ?? "value"), which must be unique."
        case SQLiteExtendedCode.constraintPrimaryKey, SQLiteExtendedCode.constraintRowID:
            return "Another row already has this primary key" + (named.map { " (\($0))" } ?? "") + "."
        case SQLiteExtendedCode.constraintNotNull:
            return named.map { "\($0) can’t be NULL." } ?? "A column that can’t be NULL was given NULL."
        case SQLiteExtendedCode.constraintCheck:
            return named.map { "The change breaks the check constraint “\($0)”." } ?? "The change breaks a check constraint."
        case SQLiteExtendedCode.constraintForeignKey:
            return "The change breaks a foreign key: a row would refer to one that isn’t there, or a row others refer to would go."
        case SQLiteExtendedCode.constraintDataType:
            return sentence(message)
        default:
            return sentence(message)
        }
    }

    /// SQLite's message as a sentence: a capital first letter and a full stop.
    static func sentence(_ message: String) -> String {
        guard let first = message.first else { return message }
        let text = first.uppercased() + message.dropFirst()
        return text.hasSuffix(".") ? text : text + "."
    }

    private static func systemReason(_ errno: Int32) -> String {
        guard errno != 0, let reason = strerror(errno) else { return "" }
        return " (" + String(cString: reason).lowercased() + ")"
    }
}
