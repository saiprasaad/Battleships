#if canImport(UIKit)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Battleships

/// The welcome screen is a cover over the root, and a cover reads its environment from where it is
/// attached. Attached outside `motionPolicy(settings:)` it never heard of Reduce Motion, VoiceOver
/// or the Effects setting, and moved in full whatever the player had asked for: with Effects at
/// Minimal its five clocks went on ticking, and the lobby's five turned underneath it besides.
extension ScreenshotTests {
    @Test
    func welcomeFollowsTheEffectsSetting() async throws {
        DayCycle.fixedPalette = .day
        HorizonLife.fixedTime = nil
        let showcase = try Showcase()
        let app = showcase.app
        app.settings.hasSeenWelcome = false
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: scene.screen.bounds.size)
        window.overrideUserInterfaceStyle = .dark
        window.windowLevel = .alert + 1
        let host = UIHostingController(rootView: RootView().environment(app))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            // The cover first: a window that drops its root with something presented keeps it.
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        // In full, the welcome screen's sea, radar and horizon turn.
        try await Task.sleep(for: .seconds(3))
        #expect(host.presentedViewController != nil, "the welcome screen should be up over the lobby")
        let full = MotionBudget.shared.liveTimelines
        let fullClocks = MotionBudget.shared.breakdown
        #expect(full > 0, "nothing ticks on the welcome screen in the full tier")
        // The lobby underneath shares the welcome screen's sea, radar, horizon and halo, so a
        // clock counted twice is the lobby's, still turning where nobody can see it.
        let doubled = fullClocks.split(separator: ",").filter { $0.range(of: #":\d+x\d+$"#, options: .regularExpression) != nil }
        #expect(doubled.isEmpty, "the lobby is turning under the welcome screen: \(fullClocks)")

        // With Effects at Minimal nothing does, there or in the lobby underneath.
        app.settings.effectsLevel = .minimal
        try await Task.sleep(for: .seconds(1))
        let minimal = MotionBudget.shared.liveTimelines
        let minimalClocks = MotionBudget.shared.breakdown
        #expect(minimal == 0, "still ticking with Effects at Minimal: \(minimalClocks)")

        // For the review sheets' log: what turns with the welcome screen over the lobby.
        if let directory = Self.directory {
            let folder = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent("filmstrips", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let timeline = folder.appendingPathComponent("timeline.txt")
            let note = "welcome-over-lobby full=\(full) clocks=\(fullClocks) minimal=\(minimal) clocks-minimal=\(minimalClocks)\n"
            try ((try? String(contentsOf: timeline, encoding: .utf8)) ?? "").appending(note).write(to: timeline, atomically: true, encoding: .utf8)
        }
    }
}
#endif
