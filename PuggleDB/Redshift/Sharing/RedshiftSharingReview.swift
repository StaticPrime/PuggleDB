import AppKit
import Observation
import os
import PuggleDBKit
import SwiftUI

/// Runs the Sharing area's changes for the shared review sheet (`RelationalChangeState`), on a Redshift connection of its
/// own, opened for the change and closed after it: what Redshift runs only outside a transaction block (external schemas
/// and tables, CREATE DATABASE) a statement at a time, the rest together in one transaction.
///
/// Redshift's warnings are kept (`warnings`): a datashare's problems come as WARNING notices rather than errors, so a
/// change can end without an error and still have done less than asked. The review's `onDone` is given them to show,
/// and a failure's message ends with them.
final class RedshiftSharingChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax
    /// What Redshift warned about during the last run, each warning once.
    private(set) var warnings: [String] = []

    /// Nil when the connection isn't signed in.
    init?(_ connection: RelationalOpenConnection) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.redshiftSession != nil }
    var changeSyntax: any RelationalSyntax { syntax }

    func runChange(_ change: RelationalChange) async throws {
        warnings = []
        guard let session = connection.redshiftSession else { throw DatabaseError.connection(message: "“\(name)” isn’t signed in.") }
        let messages = RedshiftSharingMessages()
        let opened: any RedshiftConnection
        do {
            opened = try await session.openRedshiftConnection(to: change.database)
        } catch {
            connection.noteFailure(error)
            throw error
        }
        await opened.setMessageHandler { messages.append($0) }
        do {
            try await change.run(on: opened)
        } catch {
            await opened.close()
            warnings = RedshiftSharingWarnings.warnings(in: messages.all)
            guard let failure = error as? RelationalChange.Failure else {
                connection.noteFailure(error)
                throw error
            }
            if let cause = failure.cause { connection.noteFailure(cause) }
            guard !warnings.isEmpty else { throw failure }
            throw RelationalChange.Failure(message: failure.message + " Redshift also warned: " + warnings.joined(separator: " "), statement: failure.statement,
                                           count: failure.count, applied: failure.applied, rolledBack: failure.rolledBack, cause: failure.cause)
        }
        await opened.close()
        warnings = RedshiftSharingWarnings.warnings(in: messages.all)
    }
}

/// The messages a change's connection was sent, gathered as they arrive.
nonisolated final class RedshiftSharingMessages: Sendable {
    private let messages = OSAllocatedUnfairLock(initialState: [RelationalMessage]())

    func append(_ message: RelationalMessage) {
        messages.withLock { $0.append(message) }
    }

    var all: [RelationalMessage] { messages.withLock { $0 } }
}

/// The Sharing area's reviews: a `RedshiftSharingChange` shown as its SQL, with what each statement shares and with whom
/// (or what it makes, changes or drops), run by `RedshiftSharingChangeRunner`. What Redshift warned about goes to
/// `onDone`, or to `onPartlyApplied` when statements that ran on their own stay done after a later one failed.
@MainActor
enum RedshiftSharingReview {
    /// The review without showing it: a form's Review SQL… page (`RelationalFormFlow.makeChange`). `build` makes the
    /// change for the options chosen, when there are options.
    static func make(title: String, message: String, action: String, change: RedshiftSharingChange, database: String, confirmName: String? = nil,
                     options: [RelationalChangeOption] = [], build: (([String: Bool]) -> RedshiftSharingChange)? = nil, warning: String? = nil,
                     on connection: RelationalOpenConnection, onPartlyApplied: (([String]) -> Void)? = nil,
                     onDone: @escaping ([String]) -> Void) -> RelationalChangeState? {
        guard !connection.isReadOnly, let runner = RedshiftSharingChangeRunner(connection), let dialect = connection.dialect else { return nil }
        let notesFor: (([String: Bool]) -> [String])? = build.map { build in { chosen in build(chosen).notes } }
        let state = RelationalChangeState(title: title, message: message, actionTitle: action, isDestructive: change.isDestructive, connection: runner,
                                          options: options, confirmName: confirmName, warning: warning, notes: change.notes, notesFor: notesFor) { chosen in
            relationalChange(build?(chosen) ?? change, database: database, dialect: dialect)
        }
        state.notesTitle = "What it does"
        state.onDone = { onDone(runner.warnings) }
        if let onPartlyApplied { state.onPartlyApplied = { onPartlyApplied(runner.warnings) } }
        return state
    }

    /// Shows the review over `window`.
    @discardableResult
    static func present(title: String, message: String, action: String, change: RedshiftSharingChange, database: String, confirmName: String? = nil,
                        options: [RelationalChangeOption] = [], build: (([String: Bool]) -> RedshiftSharingChange)? = nil, warning: String? = nil,
                        on connection: RelationalOpenConnection, over window: NSWindow?, onPartlyApplied: (([String]) -> Void)? = nil,
                        onDone: @escaping ([String]) -> Void) -> RelationalChangeState? {
        guard let state = make(title: title, message: message, action: action, change: change, database: database, confirmName: confirmName, options: options,
                               build: build, warning: warning, on: connection, onPartlyApplied: onPartlyApplied, onDone: onDone) else { return nil }
        state.present(over: window)
        return state
    }

    /// The change as the shared runner takes it: each statement on its own when the change runs alone, else together. Why
    /// it runs alone is the change's own note where Redshift requires it (external tables' DDL, CREATE DATABASE); no AWS
    /// page asks it of an external schema's, which runs alone all the same.
    static func relationalChange(_ change: RedshiftSharingChange, database: String, dialect: any RelationalDialect) -> RelationalChange {
        var made = RelationalChange(statements: change.statements, mode: change.runsAlone ? .eachOnItsOwn : .together, database: database, dialect: dialect)
        if change.runsAlone {
            made.runNote = change.statements.count > 1
                ? "Each statement runs on its own, outside a transaction: if one fails, the ones before it stay done."
                : "It runs on its own, outside a transaction."
        }
        return made
    }
}

// MARK: - Parts

/// What Redshift warned about, under a tool's header: a datashare's problems come as warnings rather than errors, so
/// they stay until dismissed.
struct RedshiftSharingWarningsBar: View {
    let warnings: [String]
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            VStack(alignment: .leading, spacing: 3) {
                Text(warnings.count == 1 ? "Redshift warned:" : "Redshift sent \(warnings.count) warnings:").font(.db(12, .semibold))
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, warning in
                    Text(warning).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let dismiss {
                IconButton(symbol: "xmark", help: "Dismiss the warnings", size: 20, iconSize: 9, action: dismiss)
            }
        }
        .foregroundStyle(Theme.textPrimary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.warning.opacity(0.10))
        .accessibilityElement(children: .combine)
    }
}

/// A read's problem under a tool's header, with Try Again.
struct RedshiftSharingProblemBar: View {
    let text: String
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            BarButton(title: "Try Again", symbol: "arrow.clockwise", help: "Read it again", action: retry)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.danger.opacity(0.08))
    }
}

/// A tool's reads on its connection: one at a time as the person asks, with what went wrong kept for the tool to show.
@MainActor
@Observable
final class RedshiftSharingReading {
    private(set) var isReading = false
    /// At least one read has ended.
    private(set) var hasFinished = false
    private(set) var problem: String?

    /// Runs a read on the connection's signed-in session; nil when it failed (the problem is kept) or there's no session.
    func read<T>(on connection: RelationalOpenConnection, _ body: (any RedshiftSession) async throws -> T) async -> T? {
        guard let session = connection.redshiftSession else {
            problem = "“\(connection.name)” isn’t signed in. Connect to it in the explorer, then refresh."
            hasFinished = true
            return nil
        }
        isReading = true
        defer {
            isReading = false
            hasFinished = true
        }
        do {
            let value = try await body(session)
            problem = nil
            return value
        } catch is CancellationError {
            return nil
        } catch {
            if connection.noteFailure(error) { return nil }
            problem = OpenConnection.message(error)
            return nil
        }
    }

    func clearProblem() {
        problem = nil
    }
}

/// The sharing tools' small words.
enum RedshiftSharingText {
    /// "1 datashare", "3 partitions".
    static func count(_ count: Int, _ noun: String) -> String {
        "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
    }

    /// Puts text on the pasteboard.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// A GUID cut short for a narrow column: "a1b2c3d4…".
    static func short(_ namespace: String) -> String {
        namespace.count > 13 ? String(namespace.prefix(8)) + "…" : namespace
    }
}

/// A list's overlay while it's read for the first time, or when there's nothing in it.
struct RedshiftSharingListOverlay: View {
    let isLoading: Bool
    let isEmpty: Bool
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        if isLoading {
            ProgressView().controlSize(.small)
        } else if isEmpty {
            EmptyStateView(symbol: symbol, title: title, message: message)
        }
    }
}
