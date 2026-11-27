import Foundation

/// The shell's own thread: its JavaScript runs here, one job at a time, and blocks the thread while a database call
/// runs as a task elsewhere. A thread of its own rather than one from the Swift concurrency pool, so blocking it
/// starves nothing; with a large stack, so deep JavaScript recursion fails with a `RangeError` rather than a crash.
final class ShellThread: Sendable {
    typealias Job = @Sendable (ShellRuntime) -> Void

    static let stackSize = 16 << 20

    private let queue = JobQueue()

    /// Starts the thread; `makeRuntime` runs on it first.
    init(makeRuntime: @escaping @Sendable () -> ShellRuntime) {
        let queue = queue
        let thread = Thread {
            var runtime: ShellRuntime? = autoreleasepool { makeRuntime() }
            while let job = queue.next() {
                autoreleasepool {
                    if let runtime { job(runtime) }
                }
            }
            autoreleasepool {
                runtime?.tearDown()
                runtime = nil
            }
        }
        thread.name = "PuggleDB shell"
        thread.stackSize = Self.stackSize
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Queues a job after the ones already queued. False once the thread is stopping.
    @discardableResult
    func enqueue(_ job: @escaping Job) -> Bool {
        queue.append(job)
    }

    /// Lets the queued jobs finish, then ends the thread.
    func stop() {
        queue.stop()
    }

    private final class JobQueue: @unchecked Sendable {
        // Unchecked: `jobs` and `isStopped` are only touched while `condition` is locked.
        private let condition = NSCondition()
        private var jobs: [Job] = []
        private var isStopped = false

        func append(_ job: @escaping Job) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            guard !isStopped else { return false }
            jobs.append(job)
            condition.signal()
            return true
        }

        func stop() {
            condition.lock()
            isStopped = true
            condition.signal()
            condition.unlock()
        }

        /// The next job, waiting for one; nil once stopped with nothing left.
        func next() -> Job? {
            condition.lock()
            defer { condition.unlock() }
            while jobs.isEmpty, !isStopped { condition.wait() }
            return jobs.isEmpty ? nil : jobs.removeFirst()
        }
    }
}
