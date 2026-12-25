import QuartzCore
import SwiftUI

/// Counts the timelines ticking right now, and where each was started. `LoopClock`, `OneShot`,
/// `CuePlayer` (and the boards' effects layer) register while their timeline is live and unregister
/// when it pauses or leaves the screen, through `motionBudgeted(isLive:)`. The debug overlay shows
/// the count against the per-screen budgets; the filmstrip tests write the count and what it is
/// made of into their timeline.
@MainActor
@Observable
final class MotionBudget {
    static let shared = MotionBudget()

    private(set) var liveTimelines = 0
    /// How many of them each place in the code has ticking, by file and line. No view reads it.
    @ObservationIgnored private var sources: [String: Int] = [:]

    func register(_ source: String) {
        liveTimelines += 1
        sources[source, default: 0] += 1
    }

    func unregister(_ source: String) {
        liveTimelines = max(0, liveTimelines - 1)
        let left = (sources[source] ?? 0) - 1
        sources[source] = left > 0 ? left : nil
    }

    /// What the count is made of, for a log: "Ocean:60,Scenery:217x2,WaterView:67", or "none".
    var breakdown: String {
        guard !sources.isEmpty else { return "none" }
        return sources.keys.sorted().map { source in
            let count = sources[source] ?? 0
            return count > 1 ? "\(source)x\(count)" : source
        }.joined(separator: ",")
    }

    /// "Clocks:36" for a timeline started on line 36 of Clocks.swift.
    nonisolated static func source(file: String, line: Int) -> String {
        let name = file.split(separator: "/").last.map(String.init) ?? file
        return "\(name.hasSuffix(".swift") ? String(name.dropLast(6)) : name):\(line)"
    }
}

extension View {
    /// Counts this view's timeline in `MotionBudget.shared` while it is on screen and `isLive`,
    /// under the place that started it: the caller's file and line, unless the caller is a clock
    /// others build on, which passes on its own caller's.
    func motionBudgeted(isLive: Bool, file: String = #fileID, line: Int = #line) -> some View {
        modifier(MotionBudgeted(isLive: isLive, file: file, line: line))
    }
}

private struct MotionBudgeted: ViewModifier {
    let isLive: Bool
    let file: String
    let line: Int
    @State private var isVisible = false
    /// What this timeline is counted under while it is counted.
    @State private var registered: String?

    func body(content: Content) -> some View {
        content
            .onAppear {
                isVisible = true
                sync()
            }
            .onDisappear {
                isVisible = false
                sync()
            }
            .onChange(of: isLive) { sync() }
    }

    private func sync() {
        let wanted = isVisible && isLive
        if wanted, registered == nil {
            let source = MotionBudget.source(file: file, line: line)
            registered = source
            MotionBudget.shared.register(source)
        } else if !wanted, let source = registered {
            registered = nil
            MotionBudget.shared.unregister(source)
        }
    }
}

/// Frame time and dropped frames over the last second (from a `CADisplayLink`), the thermal state,
/// the motion tier, the screen's refresh rate and the live timelines. Compiled into every build and
/// shown by `RootView` when `AppSettings.showsPerformanceOverlay`, so TestFlight testers can read it.
struct MotionDebugOverlay: View {
    @State private var sampler = FrameSampler()
    @Environment(\.motionPolicy) private var policy

    var body: some View {
        let preferences = MotionPreferences.shared
        let budget = MotionBudget.shared
        VStack(alignment: .leading, spacing: 2) {
            Text(String(format: "%.1f ms avg · %.0f ms worst", sampler.averageMilliseconds, sampler.worstMilliseconds))
                .foregroundStyle(sampler.droppedFrames > 0 ? Theme.amber : .white)
            Text("dropped \(sampler.droppedFrames)/s · \(budget.liveTimelines) timelines")
            Text("\(tierName) tier · \(thermalName) · \(preferences.maxFramesPerSecond) Hz screen")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { sampler.start() }
        .onDisappear { sampler.stop() }
    }

    private var tierName: String {
        switch policy.tier {
        case .full: "full"
        case .reduced: "reduced"
        case .still: "still"
        }
    }

    private var thermalName: String {
        switch MotionPreferences.shared.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}

/// Reads the display link once a frame and publishes a summary once a second, so the overlay
/// itself costs one redraw a second.
@MainActor
@Observable
final class FrameSampler {
    /// The average frame interval over the last second, in milliseconds.
    private(set) var averageMilliseconds: Double = 0
    /// The longest frame in the last second, in milliseconds.
    private(set) var worstMilliseconds: Double = 0
    /// Frames in the last second that took over 1.5× the display's interval.
    private(set) var droppedFrames = 0

    @ObservationIgnored private var target: FrameLinkTarget?
    @ObservationIgnored private var lastTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var windowStart: CFTimeInterval = 0
    @ObservationIgnored private var frames = 0
    @ObservationIgnored private var worst: CFTimeInterval = 0
    @ObservationIgnored private var dropped = 0

    nonisolated init() {}

    func start() {
        guard target == nil else { return }
        let target = FrameLinkTarget { [weak self] link in
            self?.record(link)
        }
        target.start()
        self.target = target
    }

    func stop() {
        target?.stop()
        target = nil
        lastTimestamp = 0
    }

    private func record(_ link: CADisplayLink) {
        let now = link.timestamp
        defer { lastTimestamp = now }
        guard lastTimestamp > 0 else {
            windowStart = now
            return
        }
        let interval = now - lastTimestamp
        let expected = link.duration > 0 ? link.duration : 1 / 60
        frames += 1
        worst = max(worst, interval)
        if interval > expected * 1.5 {
            dropped += 1
        }
        if now - windowStart >= 1 {
            averageMilliseconds = frames > 0 ? (now - windowStart) / Double(frames) * 1000 : 0
            worstMilliseconds = worst * 1000
            droppedFrames = dropped
            frames = 0
            worst = 0
            dropped = 0
            windowStart = now
        }
    }
}

/// The display link's target: an `NSObject` for the selector, on the main run loop.
@MainActor
private final class FrameLinkTarget: NSObject {
    private let onFrame: (CADisplayLink) -> Void
    private var link: CADisplayLink?

    init(onFrame: @escaping (CADisplayLink) -> Void) {
        self.onFrame = onFrame
        super.init()
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        onFrame(link)
    }
}
