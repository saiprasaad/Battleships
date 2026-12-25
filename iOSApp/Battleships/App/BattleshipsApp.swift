import SwiftUI
import UIKit

@main
struct BattleshipsApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    /// Whether the app was launched only to host its unit tests (Xcode sets these for the process
    /// it loads a test bundle into). The tests put up windows and models of their own, and the
    /// app's screens would go on animating underneath them: on a fresh simulator the welcome
    /// screen's ocean, radar and horizon, taking the main thread's time from whatever a test shows.
    private static let hostsTests = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
        .contains { ProcessInfo.processInfo.environment[$0] != nil }

    var body: some Scene {
        WindowGroup {
            if Self.hostsTests {
                Color.black.ignoresSafeArea()
            } else {
                RootView()
                    .environment(appDelegate.model)
            }
        }
        .onChange(of: scenePhase, initial: true) {
            // Motion follows the scene: everything holds still in the background, and the display's
            // refresh rate caps the effects once a window is up.
            let isActive = scenePhase == .active
            MotionPreferences.shared.isActive = isActive
            TiltSensor.shared.setPaused(!isActive)
            if isActive, let screen = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first?.screen {
                MotionPreferences.shared.noteScreen(maximumFramesPerSecond: screen.maximumFramesPerSecond)
            }
            switch scenePhase {
            case .active:
                appDelegate.model.appDidBecomeActive()
                appDelegate.checkAppleIDCredential()
            case .background:
                appDelegate.model.appDidEnterBackground()
            default:
                break
            }
        }
    }
}
