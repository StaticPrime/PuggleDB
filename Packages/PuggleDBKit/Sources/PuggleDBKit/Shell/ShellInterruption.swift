import Foundation
import JavaScriptCore

/// One run's stop switch. `interrupt()` cancels the database call in flight (its task) and wakes the thread waiting for
/// it, wakes a `sleep`, and makes the watchdog stop JavaScript at its next check. A run that hasn't started yet stops
/// before its first statement.
final class ShellRunToken: Sendable {
    private struct State: Sendable {
        var isInterrupted = false
        var task: Task<Void, Never>?
        var waiter: DispatchSemaphore?
    }

    private let state = LockedValue(State())
    private let wakeUp = DispatchSemaphore(value: 0)

    var isInterrupted: Bool { state.value.isInterrupted }

    func interrupt() {
        let (task, waiter) = state.withLock { state in
            state.isInterrupted = true
            return (state.task, state.waiter)
        }
        task?.cancel()
        waiter?.signal()
        wakeUp.signal()
    }

    /// The task now running a call for this run, and the semaphore the shell's thread waits on for it. Interrupting
    /// cancels the task and signals the semaphore, at once if the run was already stopped, so the thread never waits
    /// for a call that ignores cancellation (a confirmation the app is still showing, say).
    func track(_ task: Task<Void, Never>, waking waiter: DispatchSemaphore) {
        let isInterrupted = state.withLock { state in
            state.task = task
            state.waiter = waiter
            return state.isInterrupted
        }
        if isInterrupted {
            task.cancel()
            waiter.signal()
        }
    }

    func untrack() {
        state.withLock { state in
            state.task = nil
            state.waiter = nil
        }
    }

    /// Waits `milliseconds`, or less when interrupted. Returns whether the wait ran its whole length.
    func sleep(milliseconds: Int) -> Bool {
        guard !isInterrupted else { return false }
        _ = wakeUp.wait(timeout: .now() + .milliseconds(milliseconds))
        return !isInterrupted
    }
}

/// Stops JavaScript that runs too long when asked: JavaScriptCore checks in every `interval` of CPU time, through
/// `JSContextGroupSetExecutionTimeLimit`, and its callback ends the script when the current run was interrupted. That
/// function is exported by JavaScriptCore but declared in a private header, so it's looked up at runtime; without it,
/// interrupting still stops database calls and `sleep`, just not a loop that never calls either.
final class ShellWatchdog {
    typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
    typealias SetTimeLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void

    /// How often a running script is checked, in seconds of CPU time.
    static let interval = 0.1

    static let setTimeLimit: SetTimeLimit? = {
        let path = "/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore"
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(path, RTLD_LAZY),
              let symbol = dlsym(handle, "JSContextGroupSetExecutionTimeLimit")
        else { return nil }
        return unsafeBitCast(symbol, to: SetTimeLimit.self)
    }()

    /// Whether interrupting can stop running JavaScript on this Mac.
    static var isAvailable: Bool { setTimeLimit != nil }

    /// The run the shell is in now; read by the callback, on the shell's thread.
    var token: ShellRunToken?

    /// Starts checking the scripts of `context`'s group. The watchdog must outlive the context.
    func install(on context: JSGlobalContextRef) {
        Self.setTimeLimit?(JSContextGetGroup(context), Self.interval, shellShouldTerminate, Unmanaged.passUnretained(self).toOpaque())
    }

    fileprivate func shouldTerminate() -> Bool {
        token?.isInterrupted == true
    }
}

/// The time limit's callback. JavaScriptCore doesn't restart its timer after a callback that lets the script go on, so
/// it's set again here for the next check.
private func shellShouldTerminate(_ context: JSContextRef?, _ info: UnsafeMutableRawPointer?) -> Bool {
    guard let info else { return false }
    let watchdog = Unmanaged<ShellWatchdog>.fromOpaque(info).takeUnretainedValue()
    if watchdog.shouldTerminate() { return true }
    if let context {
        ShellWatchdog.setTimeLimit?(JSContextGetGroup(context), ShellWatchdog.interval, shellShouldTerminate, info)
    }
    return false
}
