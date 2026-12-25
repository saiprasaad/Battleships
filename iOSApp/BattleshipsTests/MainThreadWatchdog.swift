import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Notes every stretch during which the main thread was too busy to serve its queue: a background
/// thread posts a probe to the main queue every `period` seconds, and a probe served `threshold` or
/// more late records a stall from when it was sent until it ran. Running through a filmstrip, it
/// says whether what CI's recording shows is the app's motion or the main thread standing still.
///
/// A stall of `hangThreshold` or more is a hang, and the watchdog also notes where the main thread
/// was that far into it (`MainThreadStack`) and whether its own thread kept its beat meanwhile, so
/// a long stall can be told from the whole process standing still.
final class MainThreadWatchdog: @unchecked Sendable {
    struct Stall: Sendable {
        let start: Date
        let length: TimeInterval
    }

    /// A stall long enough to ask what the main thread was doing.
    struct Hang: Sendable {
        let start: Date
        let length: TimeInterval
        /// The longest the watchdog's own thread went between two probes during the hang: near
        /// `period` when only the main thread stood still, near `length` when the process did (a
        /// suspended simulator, a starved machine).
        var watchdogGap: TimeInterval
        /// The main thread's call stack `hangThreshold` into the hang, innermost frame first; empty
        /// if it couldn't be taken.
        let stack: [String]
    }

    let threshold: TimeInterval
    let hangThreshold: TimeInterval
    private let lock = NSLock()
    private var isRunning = true
    private var stalls: [Stall] = []
    private var hangs: [Hang] = []
    /// The end of the last stall recorded: probes sent while it lasted are part of it, not new ones.
    private var coveredUntil = Date.distantPast
    /// When the main thread last served a probe.
    private var lastServed = Date()
    /// When the probe served before this one was sent. Probes are served in the order they were sent.
    private var previousSent: Date?
    /// The stack taken during the stall in progress; nil until one is wanted.
    private var stack: [String]?

    init(threshold: TimeInterval = 0.1, period: TimeInterval = 0.04, hangThreshold: TimeInterval = 2) {
        self.threshold = threshold
        self.hangThreshold = hangThreshold
        MainThreadStack.install()
        let thread = Thread { [weak self] in
            while let self, self.running {
                self.lookForHang()
                let sent = Date()
                DispatchQueue.main.async { [weak self] in
                    self?.serve(sentAt: sent)
                }
                Thread.sleep(forTimeInterval: period)
            }
        }
        thread.name = "MainThreadWatchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private var running: Bool {
        lock.withLock { isRunning }
    }

    /// On the watchdog's thread: once the main thread has served nothing for `hangThreshold`, its
    /// stack is taken, once per stall.
    private func lookForHang() {
        let isWanted = lock.withLock {
            guard stack == nil, Date().timeIntervalSince(lastServed) >= hangThreshold else { return false }
            stack = []
            return true
        }
        guard isWanted else { return }
        let frames = MainThreadStack.capture()
        lock.withLock {
            // Unless the stall ended while the stack was being taken.
            if stack != nil {
                stack = frames
            }
        }
    }

    private func serve(sentAt sent: Date) {
        let served = Date()
        let latency = served.timeIntervalSince(sent)
        lock.withLock {
            // A wide gap between two probes sent during a hang is the watchdog's own thread
            // standing still. The first probe sent after the hang counts too: it closes the gap.
            if let hang = hangs.last, let previousSent, previousSent >= hang.start, previousSent < hang.start.addingTimeInterval(hang.length) {
                hangs[hangs.count - 1].watchdogGap = max(hang.watchdogGap, sent.timeIntervalSince(previousSent))
            }
            previousSent = sent
            if latency >= threshold, sent >= coveredUntil {
                stalls.append(Stall(start: sent, length: latency))
                coveredUntil = served
                if latency >= hangThreshold {
                    hangs.append(Hang(start: sent, length: latency, watchdogGap: 0, stack: stack ?? []))
                }
            }
            lastServed = served
            stack = nil
        }
    }

    /// Stops probing and returns the stalls seen, oldest first.
    func stop() -> [Stall] {
        lock.withLock {
            isRunning = false
            return stalls
        }
    }

    /// The hangs seen so far, oldest first.
    var hangsSeen: [Hang] {
        lock.withLock { hangs }
    }

    /// The stalls as one line for the timeline: each as its start relative to `origin` and its
    /// length, e.g. `+0.12s:0.43s`, or `none`.
    static func describe(_ stalls: [Stall], from origin: Date) -> String {
        guard !stalls.isEmpty else { return "none" }
        return stalls.map { String(format: "%+.2fs:%.2fs", $0.start.timeIntervalSince(origin), $0.length) }.joined(separator: ",")
    }

    /// A hang as lines for the timeline, under the strip's own two: when it began relative to
    /// `origin`, how long it lasted, the watchdog's own longest gap, then the main thread's stack,
    /// one frame a line. Long stacks keep their innermost `Self.innerFrames` frames and their
    /// outermost `Self.outerFrames`.
    static func describe(_ hang: Hang, in strip: String, from origin: Date) -> String {
        let times = String(
            format: "at=%+.2fs for=%.2fs watchdog-gap=%.2fs",
            hang.start.timeIntervalSince(origin), hang.length, hang.watchdogGap
        )
        var lines = ["  hang \(strip) \(times) frames=\(hang.stack.count)"]
        var frames = hang.stack
        if frames.count > innerFrames + outerFrames + 1 {
            let skipped = frames.count - innerFrames - outerFrames
            frames = Array(frames.prefix(innerFrames)) + ["… \(skipped) frames …"] + Array(frames.suffix(outerFrames))
        }
        lines += frames.map { "    | \($0)" }
        return lines.map { $0 + "\n" }.joined()
    }

    private static let innerFrames = 40
    private static let outerFrames = 10
}

/// The main thread's call stack, taken from another thread: a signal has the main thread write
/// down its own frames wherever it is, even blocked in the kernel, and then carry on. For the
/// tests' watchdog only: a diagnosis, not something an app should do.
enum MainThreadStack {
    private static let capacity: Int32 = 128
    /// Buffers the signal handler writes into, allocated once and never freed. Plain memory, not
    /// Swift properties, so the handler touches nothing that could take a lock.
    nonisolated(unsafe) private static let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(capacity))
    nonisolated(unsafe) private static let count = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    nonisolated(unsafe) private static var mainThread: pthread_t?
    private static let lock = NSLock()

    /// Sets the handler up; on the main thread, or it does nothing. `SIGURG` because nothing in the
    /// app sends it and, left unhandled, it is ignored rather than fatal.
    static func install() {
        guard Thread.isMainThread else { return }
        lock.withLock {
            guard mainThread == nil else { return }
            count.pointee = 0
            // Once here, so the handler's own call has nothing left to bind.
            _ = backtrace(frames, capacity)
            signal(SIGURG) { _ in
                MainThreadStack.count.pointee = backtrace(MainThreadStack.frames, MainThreadStack.capacity)
            }
            mainThread = pthread_self()
        }
    }

    /// The main thread's stack now, innermost frame first: the handler's own frames, then where
    /// the thread was. Empty if `install()` hasn't run or the thread didn't answer within `timeout`.
    static func capture(timeout: TimeInterval = 0.5) -> [String] {
        lock.withLock {
            guard let mainThread else { return [] }
            count.pointee = 0
            guard pthread_kill(mainThread, SIGURG) == 0 else { return [] }
            let deadline = Date().addingTimeInterval(timeout)
            while count.pointee == 0, Date() < deadline {
                usleep(2_000)
            }
            let found = count.pointee
            guard found > 0, let symbols = backtrace_symbols(frames, found) else { return [] }
            defer { free(symbols) }
            return (0..<Int(found)).map { index in
                symbols[index].map { String(cString: $0) } ?? "?"
            }
        }
    }
}
