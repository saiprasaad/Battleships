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
/// A stall of `hangThreshold` or more is a hang. That far into one the watchdog asks the main
/// thread for its call stack (`MainThreadStack`), and again every `sampleSpacing` while it lasts,
/// without waiting for an answer: a thread held where no signal reaches it answers as it comes out.
/// It also notes whether its own thread kept its beat meanwhile, so a long stall can be told from
/// the whole process standing still.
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
        /// The main thread's call stacks during the hang, oldest first; none if it never answered.
        let stacks: [Sample]
    }

    /// One call stack of the main thread: when the watchdog had it, and its return addresses,
    /// innermost frame first.
    struct Sample: Sendable {
        let date: Date
        let frames: [UInt]
    }

    let threshold: TimeInterval
    let hangThreshold: TimeInterval
    /// How long after one stack the next is asked for, while the hang lasts.
    let sampleSpacing: TimeInterval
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
    /// The stacks taken during the stall in progress.
    private var samples: [Sample] = []
    /// Whether a stack has been asked for and not yet had.
    private var isAsking = false

    /// The most stacks kept of one hang.
    private static let maxSamples = 3

    init(threshold: TimeInterval = 0.1, period: TimeInterval = 0.04, hangThreshold: TimeInterval = 1, sampleSpacing: TimeInterval = 1) {
        self.threshold = threshold
        self.hangThreshold = hangThreshold
        self.sampleSpacing = sampleSpacing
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

    /// On the watchdog's thread: takes the stack asked for last time round if the main thread has
    /// given it, and asks for the next once the main thread has served nothing for long enough.
    private func lookForHang() {
        lock.withLock {
            let now = Date()
            collect(at: now)
            let due = hangThreshold + Double(samples.count) * sampleSpacing
            guard !isAsking, samples.count < Self.maxSamples, now.timeIntervalSince(lastServed) >= due else { return }
            isAsking = true
            MainThreadStack.ask()
        }
    }

    /// With the lock held: the main thread's answer, if it has given one.
    private func collect(at date: Date) {
        guard isAsking, let frames = MainThreadStack.answer() else { return }
        isAsking = false
        samples.append(Sample(date: date, frames: frames))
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
            // An answer the main thread could only give as it came back.
            collect(at: served)
            if latency >= threshold, sent >= coveredUntil {
                stalls.append(Stall(start: sent, length: latency))
                coveredUntil = served
                if latency >= hangThreshold {
                    hangs.append(Hang(start: sent, length: latency, watchdogGap: 0, stacks: samples))
                }
            }
            lastServed = served
            samples = []
            isAsking = false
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

    /// When the last stall of `length` or more came to its end, if there has been one.
    func lastStallEnd(atLeast length: TimeInterval) -> Date? {
        lock.withLock {
            stalls.last { $0.length >= length }.map { $0.start.addingTimeInterval($0.length) }
        }
    }

    /// The stalls as one line for the timeline: each as its start relative to `origin` and its
    /// length, e.g. `+0.12s:0.43s`, or `none`.
    static func describe(_ stalls: [Stall], from origin: Date) -> String {
        guard !stalls.isEmpty else { return "none" }
        return stalls.map { String(format: "%+.2fs:%.2fs", $0.start.timeIntervalSince(origin), $0.length) }.joined(separator: ",")
    }

    /// A hang as lines for the timeline, under the strip's own two: when it began relative to
    /// `origin`, how long it lasted and the watchdog's own longest gap, then each stack with how
    /// far into the hang it is from, one frame a line. A stack no different from the one before is
    /// only said to be the same; long ones keep their innermost `Self.innerFrames` frames and
    /// their outermost `Self.outerFrames`.
    static func describe(_ hang: Hang, in strip: String, from origin: Date) -> String {
        let times = String(
            format: "at=%+.2fs for=%.2fs watchdog-gap=%.2fs",
            hang.start.timeIntervalSince(origin), hang.length, hang.watchdogGap
        )
        var lines = ["  hang \(strip) \(times) stacks=\(hang.stacks.count)"]
        var previous: [UInt]?
        for (index, sample) in hang.stacks.enumerated() {
            let into = String(format: "%.2fs", sample.date.timeIntervalSince(hang.start))
            let title = "    stack \(index + 1) of \(hang.stacks.count), \(into) in"
            if sample.frames == previous {
                lines.append("\(title): the same")
                continue
            }
            previous = sample.frames
            var frames = MainThreadStack.describe(sample.frames)
            lines.append("\(title), \(frames.count) frames")
            if frames.count > innerFrames + outerFrames + 1 {
                let skipped = frames.count - innerFrames - outerFrames
                frames = Array(frames.prefix(innerFrames)) + ["… \(skipped) frames …"] + Array(frames.suffix(outerFrames))
            }
            lines += frames.map { "    | \($0)" }
        }
        return lines.map { $0 + "\n" }.joined()
    }

    private static let innerFrames = 40
    private static let outerFrames = 10
}

/// The main thread's call stack, taken from another thread: a signal has the main thread write
/// down its own frames wherever it is and then carry on. Blocked where a signal reaches (a lock, a
/// message, a write to a full pipe) it answers at once; held in the kernel where none does (a page
/// being read in) it answers as it comes out, still inside the call that held it. For the tests'
/// watchdog only: a diagnosis, not something an app should do.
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

    /// Asks the main thread for its stack and returns at once; `answer()` has it once it is given.
    /// An answer not yet taken is dropped.
    static func ask() {
        lock.withLock {
            guard let mainThread else { return }
            count.pointee = 0
            _ = pthread_kill(mainThread, SIGURG)
        }
    }

    /// The main thread's answer to the last `ask()`, once: its return addresses, innermost frame
    /// first (the handler's own, then where the thread was). Nil until it has answered.
    static func answer() -> [UInt]? {
        lock.withLock {
            // The handler writes the count last, so a count means the frames are all there.
            let found = Int(count.pointee)
            guard found > 0 else { return nil }
            count.pointee = 0
            return (0..<found).map { UInt(bitPattern: frames[$0]) }
        }
    }

    /// `frames` as lines to read: the image, then the function with Swift's names spelled out, and
    /// how far into it. The handler's own frames are left off.
    static func describe(_ frames: [UInt]) -> [String] {
        let pointers = frames.map { UnsafeMutableRawPointer(bitPattern: $0) }
        var lines: [String] = pointers.withUnsafeBufferPointer { buffer in
            guard let symbols = backtrace_symbols(buffer.baseAddress, Int32(buffer.count)) else { return [] }
            defer { free(symbols) }
            return (0..<buffer.count).map { index in
                symbols[index].map { String(cString: $0) } ?? "?"
            }
        }
        // The signal's trampoline is the last of the handler's frames.
        if let trampoline = lines.prefix(6).firstIndex(where: { $0.contains("_sigtramp") }) {
            lines.removeFirst(trampoline + 1)
        }
        return lines.map(readable)
    }

    /// One line of `backtrace_symbols` ("3   SwiftUICore   0x00000001d3fa6b58 $s7SwiftUI… + 400")
    /// without its number and address and with a Swift name demangled, cut to a line's length.
    /// A line of any other shape is returned as it is.
    static func readable(_ line: String) -> String {
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        guard words.count >= 6, words[2].hasPrefix("0x"), words[words.count - 2] == "+" else { return line }
        let symbol = words[3..<(words.count - 2)].joined(separator: " ")
        let name = String((demangled(symbol) ?? symbol).prefix(maxNameLength))
        return "\(words[1]) \(name) + \(words[words.count - 1])"
    }

    private static let maxNameLength = 220

    /// A mangled Swift symbol as its declaration reads, or nil if it isn't one.
    static func demangled(_ symbol: String) -> String? {
        guard symbol.hasPrefix("$s") || symbol.hasPrefix("_$s") || symbol.hasPrefix("$S") || symbol.hasPrefix("_$S") else { return nil }
        return symbol.withCString { mangled -> String? in
            guard let name = swiftDemangle(mangled, UInt(strlen(mangled)), nil, nil, 0) else { return nil }
            defer { free(name) }
            return String(cString: name)
        }
    }
}

/// The Swift runtime's own demangler: a `malloc`ed string for the caller to free, or nil.
@_silgen_name("swift_demangle")
private func swiftDemangle(
    _ mangledName: UnsafePointer<CChar>?,
    _ mangledNameLength: UInt,
    _ outputBuffer: UnsafeMutablePointer<CChar>?,
    _ outputBufferSize: UnsafeMutablePointer<UInt>?,
    _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?
