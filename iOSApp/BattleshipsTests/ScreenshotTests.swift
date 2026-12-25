#if canImport(UIKit)
import BattleshipAPI
import BattleshipCore
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import Battleships

/// Renders the main screens with sample data and saves them as PNGs, for reviewing the UI without
/// clicking through it. Only runs when `SCREENSHOT_DIR` is set; CI sets it (via
/// `TEST_RUNNER_SCREENSHOT_DIR`) and uploads the images as a build artifact.
///
/// Full-screen images come out at the simulator's native resolution, opaque and in sRGB: exactly
/// what App Store Connect accepts. The App Store screenshots workflow
/// (`.github/workflows/app-store-screenshots.yml`) runs this same test on 6.9-inch and 6.3-inch
/// iPhone and 13-inch iPad simulators, then picks out the screens to upload (docs/app-store.md).
@MainActor
@Suite("Screenshots", .serialized)
struct ScreenshotTests {
    nonisolated static let directory = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"]

    @Test(.enabled(if: directory != nil))
    func renderScreens() async throws {
        let output = URL(fileURLWithPath: try #require(Self.directory), isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let showcase = try Showcase()
        let app = showcase.app

        try await capture(RootView().environment(app), "01-lobby", to: output)
        try await capture(AuthSheet().environment(app), "02-sign-in", to: output)
        let aiming = BattleController(route: .solo(showcase.classicBattle), app: app)
        let perspective = try #require(aiming.perspective)
        let target = try #require(["F7", "G6", "E4", "H8"].compactMap { Coordinate($0) }.first { perspective.canTarget($0) })
        aiming.tapTarget(target)
        try await capture(
            NavigationStack { BattleView(controller: aiming) }.environment(app),
            "03-battle-vs-computer", to: output
        )
        try await capture(
            NavigationStack { FleetPlacementView(mode: .classic, confirmTitle: "Start Battle") { _ in } }.environment(app),
            "04-deploy-fleet", to: output
        )
        try await capture(NewGameSheet(draft: NewGameDraft()) { _ in }.environment(app), "05-new-battle", to: output)
        try await capture(
            NavigationStack { BattleView(route: .online(showcase.challenge), app: app) }.environment(app),
            "06-incoming-challenge", to: output
        )
        try await capture(
            ZStack {
                OceanBackdrop()
                // The landed card: the ceremony would be caught part-way, its numbers still rolling.
                GameOverOverlay(
                    summary: GameOverSummary(
                        didWin: true,
                        reason: .fleetDestroyed,
                        opponentName: "ahab",
                        stats: ShotStats(shotsFired: 41, hits: 17)
                    ),
                    presentation: .recap,
                    onRematch: {},
                    onClose: {}
                )
            },
            "07-victory", to: output
        )
        try await capture(ProfileView().environment(app), "08-profile", to: output)
        try await capture(
            NavigationStack { BattleView(route: .solo(showcase.quickBattle), app: app) }.environment(app),
            "09-quick-battle", to: output
        )
        // Both boards side by side, at the size of a landscape iPad, whatever the simulator. On an
        // iPad every screen here is already an iPad screen, so it's left out there.
        if UIDevice.current.userInterfaceIdiom != .pad {
            try await capture(
                NavigationStack { BattleView(route: .online(showcase.onlineBattle), app: app) }.environment(app),
                "10-online-battle-ipad", to: output,
                size: CGSize(width: 1180, height: 820),
                regularWidth: true
            )
        }
        try await capture(WelcomeView {}, "11-welcome", to: output)
        try await capture(
            ZStack {
                OceanBackdrop()
                GameOverOverlay(
                    summary: GameOverSummary(
                        didWin: false,
                        reason: .fleetDestroyed,
                        opponentName: "Computer (Admiral)",
                        stats: ShotStats(shotsFired: 52, hits: 14)
                    ),
                    presentation: .recap,
                    onRematch: {},
                    onClose: {}
                )
            },
            "12-defeat", to: output
        )
        try await capture(
            FleetSheet(controller: BattleController(route: .solo(showcase.classicBattle), app: app)).environment(app),
            "13-your-fleet", to: output
        )

        // The rankings come from the server, so this player's app talks to a stand-in for it.
        let ranked = try Showcase(urlSession: ShowcaseServer.session())
        try await capture(LeaderboardView().environment(ranked.app), "14-leaderboard", to: output)
    }

    /// Plays the moments that move for CI's recording of the simulator: each between a title card
    /// and an end card, with its timing in `filmstrips/timeline.txt`, so the video can be cut into one
    /// strip per moment and checked against the design spec.
    @Test(.enabled(if: directory != nil))
    func renderFilmstrips() async throws {
        let output = URL(fileURLWithPath: try #require(Self.directory), isDirectory: true).appendingPathComponent("filmstrips", isDirectory: true)
        let showcase = try Showcase()
        let app = showcase.app

        // The player's shot hits, misses and sinks; the computer's reply lands on the home board.
        let classic = try #require(app.solo.match(showcase.classicBattle))
        let enemy = classic.battle.fleet(of: ComputerMatch.computer)
        let known = Set(classic.perspective.myShots.map(\.target))
        let battleship = try #require(enemy.first { $0.kind == .battleship })
        let hitTarget = try #require(battleship.cells.first { !known.contains($0) })
        let water = try #require(Rules.classic.allCoordinates.first { cell in !known.contains(cell) && !enemy.contains { $0.contains(cell) } })
        let cruiser = try #require(enemy.first { $0.kind == .cruiser })
        let lastCruiserCells = cruiser.cells.filter { !known.contains($0) }

        try await filmstrip("battle-hit", to: output, seconds: 2.6) {
            // The game as the showcase left it: a strip before leaves the computer's turn pending.
            app.solo.update(classic)
            let controller = BattleController(route: .solo(showcase.classicBattle), app: app)
            controller.computerPause = 60_000...60_000
            return (AnyView(NavigationStack { BattleView(controller: controller) }.environment(app)), controller, { controller.tapTarget(hitTarget); Task { await controller.fire() } })
        }
        try await filmstrip("battle-miss", to: output, seconds: 2.2) {
            app.solo.update(classic)
            let controller = BattleController(route: .solo(showcase.classicBattle), app: app)
            controller.computerPause = 60_000...60_000
            return (AnyView(NavigationStack { BattleView(controller: controller) }.environment(app)), controller, { controller.tapTarget(water); Task { await controller.fire() } })
        }
        try await filmstrip("battle-sunk", to: output, seconds: 3.4) {
            var match = classic
            for cell in lastCruiserCells.dropLast() {
                try match.fire(at: cell)
                match.playComputerTurn()
            }
            app.solo.update(match)
            let controller = BattleController(route: .solo(showcase.classicBattle), app: app)
            controller.computerPause = 60_000...60_000
            let last = try #require(lastCruiserCells.last)
            return (AnyView(NavigationStack { BattleView(controller: controller) }.environment(app)), controller, { controller.tapTarget(last); Task { await controller.fire() } })
        }
        try await filmstrip("battle-incoming", to: output, seconds: 3.0) {
            app.solo.update(classic)
            let controller = BattleController(route: .solo(showcase.classicBattle), app: app)
            controller.computerPause = 400...400
            return (AnyView(NavigationStack { BattleView(controller: controller) }.environment(app)), controller, { controller.tapTarget(water); Task { await controller.fire() } })
        }

        // Screens whose entrance is the show.
        try await filmstrip("welcome", to: output, seconds: 3.0, settle: 0) {
            (AnyView(WelcomeView {}), nil, {})
        }
        try await filmstrip("lobby", to: output, seconds: 2.6, settle: 0) {
            (AnyView(RootView().environment(app)), nil, {})
        }
        try await filmstrip("challenge", to: output, seconds: 2.6, settle: 0) {
            (AnyView(NavigationStack { BattleView(route: .online(showcase.challenge), app: app) }.environment(app)), nil, {})
        }

        // The end of a game, from the moment the result is shown. Last, because on CI's simulator
        // the display has been seen to drop the app when this overlay appears (the app itself
        // carries on); the timeline's state column and the collected crash reports say whether
        // that happened.
        for (name, didWin, opponent) in [("victory", true, "ahab"), ("defeat", false, "Computer (Admiral)")] {
            try await filmstrip(name, to: output, seconds: 3.4) {
                let shows = ShowsOutcome()
                return (AnyView(OutcomeStrip(shows: shows, didWin: didWin, opponent: opponent)), nil, { shows.isOn = true })
            }
        }
    }

    /// Whether the stage has been warmed up in this process.
    private static var isStagePrepared = false

    /// The one window every filmstrip plays in, put up once and left up, black between strips. A
    /// window made for each strip reached the display late on CI: the card before it stayed on
    /// screen for up to a second and a half more, and six of twenty-seven title cards never showed
    /// at all, while whatever changed inside a window that was already up showed on time.
    private static var stage: UIWindow?

    private static func stageWindow() throws -> UIWindow {
        if let stage {
            return stage
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: scene.screen.bounds.size)
        window.overrideUserInterfaceStyle = .dark
        // Above the app's own window, which has been seen on top of a strip in CI's video, and
        // under the windows the screenshots and the shader tests put up for themselves.
        window.windowLevel = .alert
        window.rootViewController = restingController()
        window.makeKeyAndVisible()
        stage = window
        return window
    }

    /// What the stage shows between strips: black.
    private static func restingController() -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        return controller
    }

    /// Warms the stage once per process, as the app does at launch (`RootView`): every shader's
    /// pipeline is compiled and the warm-up view drawn, so the first battle on screen doesn't stall
    /// on compilation and the strips measure the app, not the first use of the GPU.
    static func prepareStage() async throws {
        guard !isStagePrepared else { return }
        isStagePrepared = true
        let window = try stageWindow()
        window.rootViewController = UIHostingController(rootView: ZStack {
            Color.black.ignoresSafeArea()
            ShaderWarmup()
        })
        let began = Date()
        await ShaderEffects.warmUp()
        let compiled = Date().timeIntervalSince(began)
        // Long enough for the warm-up to be drawn, and for the window, new with this call, to
        // have reached the display before the first card goes up in it.
        try await Task.sleep(for: .milliseconds(1500))
        window.rootViewController = restingController()
        // How long the compile took, for the timeline's readers (the strips' lines carry `start=`).
        let output = URL(fileURLWithPath: try #require(Self.directory), isDirectory: true).appendingPathComponent("filmstrips", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let timeline = output.appendingPathComponent("timeline.txt")
        let note = "stage warmup=\(compiled)s at=\(began.timeIntervalSince1970)\n"
        try ((try? String(contentsOf: timeline, encoding: .utf8)) ?? "").appending(note).write(to: timeline, atomically: true, encoding: .utf8)
    }

    /// Shows `make()`'s view, waits `settle` seconds, runs its action and holds the view for `seconds`
    /// for CI's recording of the simulator, between a magenta title card and a green end card that
    /// both carry the strip's number (`FilmstripCode`), so the strip can be found in the video
    /// whatever the recording did around it. Nothing is snapshotted meanwhile: a snapshot of the
    /// window takes the main thread for up to a second on CI's simulator, which would stall the very
    /// motion being recorded. A watchdog notes every stall of the main thread instead, and the
    /// timeline records the two cards, the action and the end (Unix time) with the stalls relative
    /// to the action, so the video is read knowing what the app was doing. Under those it says where
    /// the main thread was during any stall of a second or more, and what was written to standard
    /// error meanwhile, by kind (all of it is in `stderr.txt`). One still of the final frame is
    /// saved as `<name>/final.jpg` once the strip is over.
    /// Workstreams add their own strips as `@Test` methods in `extension ScreenshotTests` files.
    func filmstrip(
        _ name: String,
        to directory: URL,
        seconds: Double,
        settle: Double = 1.5,
        make: @MainActor () throws -> (view: AnyView, controller: BattleController?, action: @MainActor () -> Void)
    ) async throws {
        try await Self.prepareStage()
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Daylight, whatever the simulator's clock says, so strips compare run to run; the horizon
        // lives on its own clock here (the stills hold it).
        DayCycle.fixedPalette = .day
        HorizonLife.fixedTime = nil
        let (view, controller, action) = try make()
        let window = try Self.stageWindow()
        // A title card first, so the strip can be found in CI's video of the simulator: it and the
        // end card carry the strip's number in this run.
        Self.stripsPlayed += 1
        let number = FilmstripCode.numbers.contains(Self.stripsPlayed) ? Self.stripsPlayed : nil
        window.rootViewController = UIHostingController(rootView: FilmstripMarker(title: name, color: Color(red: 1, green: 0, blue: 1), number: number))
        window.makeKeyAndVisible()
        Self.handToDisplay(window)
        let card = Date()
        try await Task.sleep(for: .milliseconds(700))
        // Name, length, when its card went up and when the view did (Unix time, to line up with
        // CI's video), the app's state then (0 active, 1 inactive, 2 background), the number on
        // its cards, and how many timelines are ticking with only the card up, and where they
        // were started: none, unless something goes on animating off screen.
        let timeline = directory.appendingPathComponent("timeline.txt")
        let entry = "\(name) \(seconds)s card=\(card.timeIntervalSince1970) start=\(Date().timeIntervalSince1970) state=\(UIApplication.shared.applicationState.rawValue) scenes=\(UIApplication.shared.connectedScenes.count)\(number.map { " code=\($0)" } ?? "") timelines=\(MotionBudget.shared.liveTimelines) clocks=\(MotionBudget.shared.breakdown)\n"
        try ((try? String(contentsOf: timeline, encoding: .utf8)) ?? "").appending(entry).write(to: timeline, atomically: true, encoding: .utf8)
        // While the strip plays, what the frameworks log goes to a file instead of down the pipe to
        // Xcode, which has held the main thread for seconds at a time (`StandardErrorDiversion`).
        let diversion = StandardErrorDiversion(to: directory.appendingPathComponent("stderr.txt"))
        defer { diversion?.end() }
        let watchdog = MainThreadWatchdog()
        // The view appears as it does in the app: its own `onAppear` tells the controller.
        window.rootViewController = UIHostingController(rootView: view)
        // A moment for the first frame to reach the screen, whether or not the view is left to settle.
        try await Task.sleep(for: .seconds(max(settle, 0.05)))
        if settle > 0, let controller {
            await controller.load()
        }
        if settle > 0 {
            try await Self.outlastHang(watchdog, rest: settle)
        }

        let actionDate = Date()
        action()
        try await Task.sleep(for: .seconds(seconds))
        let stalls = watchdog.stop()
        let logged = diversion?.end()
        // With the stalls, how many timelines the screen has ticking as the strip ends (the
        // performance overlay's count, which has a budget for each screen) and which they are.
        var after = "  \(name) action=\(actionDate.timeIntervalSince1970) end=\(Date().timeIntervalSince1970) state=\(UIApplication.shared.applicationState.rawValue) timelines=\(MotionBudget.shared.liveTimelines) clocks=\(MotionBudget.shared.breakdown) stalls=\(MainThreadWatchdog.describe(stalls, from: actionDate))\n"
        // Where the main thread was during any stall of a second or more, and whether it stood
        // still alone.
        for hang in watchdog.hangsSeen {
            after += MainThreadWatchdog.describe(hang, in: name, from: actionDate)
        }
        // What the frameworks complained of meanwhile, by kind.
        if let logged {
            after += LogDigest.describe(logged, in: name)
        }
        try ((try? String(contentsOf: timeline, encoding: .utf8)) ?? "").appending(after).write(to: timeline, atomically: true, encoding: .utf8)
        // The final frame as a still, at 1x; the video holds that frame while this draws.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let still = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        try #require(still.jpegData(compressionQuality: 0.82)).write(to: folder.appendingPathComponent("final.jpg"))
        controller?.viewDidDisappear()
        // An end card, so the strip's last frame is unambiguous in the video, and when it went up:
        // a strip whose two cards are further apart in the video than they were on the clock, or
        // closer, was not recorded whole.
        window.rootViewController = UIHostingController(rootView: FilmstripMarker(title: "end", color: Color(red: 0, green: 1, blue: 0), number: number))
        Self.handToDisplay(window)
        let endCard = Date()
        try await Task.sleep(for: .milliseconds(400))
        try ((try? String(contentsOf: timeline, encoding: .utf8)) ?? "").appending("  \(name) endcard=\(endCard.timeIntervalSince1970)\n").write(to: timeline, atomically: true, encoding: .utf8)
        window.rootViewController = Self.restingController()
    }

    /// How many strips this process has played. Each strip's cards carry its number.
    private static var stripsPlayed = 0

    /// Waits until the main thread has been back for `rest` seconds from its last long stall: the
    /// screen's time to settle starts again. The simulator's first use of a symbol, a bar or a
    /// shader can hold a screen's first frame for most of that time or far beyond it, and the
    /// action would then land on a screen still arriving: in one run the lobby's did, the moment
    /// an 18 s hang let go, and a battle's whose board had yet to appear a second after a 0.6 s
    /// one. The short stalls a busy screen has all the time are not waited out, and a screen that
    /// goes on hanging is given up on after three more rests.
    private static func outlastHang(_ watchdog: MainThreadWatchdog, rest: TimeInterval) async throws {
        for _ in 0..<4 {
            // Behind the watchdog's probes waiting in the main queue, so a stall only just over is known.
            await Task.yield()
            guard let end = watchdog.lastStallEnd(atLeast: 0.5) else { return }
            let wait = rest - Date().timeIntervalSince(end)
            guard wait > 0 else { return }
            try await Task.sleep(for: .seconds(wait))
        }
    }

    /// Lays `window` out and hands what it shows to the display now rather than at the end of this
    /// turn of the run loop, so that the time noted next is the earliest the card can be on screen.
    /// A card has come up more than 0.4 s after the time the timeline gave it; this takes the main
    /// thread's share out of that delay.
    private static func handToDisplay(_ window: UIWindow) {
        window.layoutIfNeeded()
        CATransaction.flush()
    }

    func capture(
        _ view: some View,
        _ name: String,
        to directory: URL,
        style: UIUserInterfaceStyle = .dark,
        size: CGSize? = nil,
        regularWidth: Bool = false
    ) async throws {
        try await Self.prepareStage()
        DayCycle.fixedPalette = .day
        // The horizon at a moment with the ship, a flight of gulls and the lit lamp all in the picture.
        HorizonLife.fixedTime = 66
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size ?? scene.screen.bounds.size)
        window.overrideUserInterfaceStyle = style
        window.windowLevel = .alert + 1
        let host = UIHostingController(rootView: AnyView(view))
        if regularWidth {
            host.traitOverrides.horizontalSizeClass = .regular
        }
        window.rootViewController = host
        window.makeKeyAndVisible()

        // Let layout, data loading and entrance animations settle.
        try await Task.sleep(for: .seconds(2.5))

        // At the screen's own scale, so a full-screen capture has the device's native resolution,
        // and opaque 8-bit sRGB, because App Store Connect rejects screenshots with an alpha channel.
        let format = UIGraphicsImageRendererFormat()
        format.scale = scene.screen.scale
        format.opaque = true
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try #require(image.pngData()).write(to: directory.appendingPathComponent("\(name).png"))
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// A solid, unmistakable card between filmstrips, for finding them in a video of the simulator.
struct FilmstripMarker: View {
    let title: String
    let color: Color
    /// The strip's number, drawn as the row of cells a script reads (`FilmstripCode`); nil for none.
    var number: Int? = nil

    var body: some View {
        ZStack {
            color.ignoresSafeArea()
            if let cells = number.flatMap({ FilmstripCode.cells(for: $0) }) {
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        ForEach(cells.indices, id: \.self) { index in
                            Rectangle().fill(cells[index] ? Color.white : Color.black)
                        }
                    }
                    .frame(height: proxy.size.height * CGFloat(FilmstripCode.bottom - FilmstripCode.top))
                    .offset(y: proxy.size.height * CGFloat(FilmstripCode.top))
                }
                .ignoresSafeArea()
            }
            Text(title)
                .font(.system(size: 34, weight: .black, design: .monospaced))
                .foregroundStyle(.white)
        }
    }
}

/// A switch a filmstrip flips after its first frame, e.g. to bring in the game-over card.
@MainActor
@Observable
final class ShowsOutcome {
    var isOn = false
}

/// The end of a battle arriving over the ocean, for the victory and defeat filmstrips.
struct OutcomeStrip: View {
    let shows: ShowsOutcome
    let didWin: Bool
    let opponent: String

    var body: some View {
        ZStack {
            OceanBackdrop()
            if shows.isOn {
                // The ceremony as the battle shows it: a win online with rating news, a loss to the computer.
                GameOverOverlay(
                    summary: GameOverSummary(
                        didWin: didWin,
                        reason: .fleetDestroyed,
                        opponentName: opponent,
                        stats: ShotStats(shotsFired: 41, hits: 17),
                        ratingBefore: didWin ? 1166 : nil,
                        ratingDelta: didWin ? 18 : nil,
                        isPersonalBest: didWin
                    ),
                    presentation: .ceremony,
                    onRematch: {},
                    onClose: {}
                )
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: shows.isOn)
    }
}

/// A signed-in player with a lobby full of games in different states.
@MainActor
struct Showcase {
    /// The player's account, fixed so that the sample leaderboard can mark their row as theirs.
    nonisolated static let playerID = UUID(uuidString: "C0FFEE00-5EA5-4B47-8B00-000000000001")!
    nonisolated static let playerName = "Captain_Sai"

    let app: AppModel
    let classicBattle: UUID
    let quickBattle: UUID
    let challenge: UUID
    let onlineBattle: UUID

    /// - Parameter urlSession: what the app talks to the server with. With the default there's no
    ///   server (`NoServer`), so screens show what they've cached.
    init(urlSession: URLSession = NoServer.session()) throws {
        let defaults = UserDefaults(suiteName: "Showcase-\(UUID().uuidString)")!
        let account = Account(
            id: Self.playerID,
            username: Self.playerName,
            createdAt: Date(timeIntervalSinceNow: -86_400 * 120),
            stats: PlayerStats(rating: 1184, wins: 23, losses: 9)
        )
        defaults.set(try APICoding.makeEncoder().encode(account), forKey: "cachedAccount")
        defaults.set(true, forKey: "hasSeenWelcome")
        app = AppModel(
            settings: AppSettings(defaults: defaults),
            tokenStorage: InMemoryTokenStorage(token: "showcase"),
            feedback: FeedbackRecorder(),
            soloDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true),
            defaults: defaults,
            urlSession: urlSession
        )

        var generator = SeededRandomNumberGenerator(seed: 2026)

        // A classic game against the computer, a dozen shots in: one ship sunk, one hit.
        var classic = try app.solo.start(mode: .classic, difficulty: .hard, fleet: Rules.classic.randomFleet(using: &generator))
        let enemy = classic.battle.fleet(of: ComputerMatch.computer)
        let occupied = Set(enemy.flatMap(\.cells))
        let destroyer = try #require(enemy.first { $0.kind == .destroyer })
        let cruiser = try #require(enemy.first { $0.kind == .cruiser })
        let water = Rules.classic.allCoordinates.filter { !occupied.contains($0) }.shuffled(using: &generator)
        for target in Array(water.prefix(4)) + destroyer.cells + Array(water.dropFirst(4).prefix(5)) + [cruiser.origin] {
            try classic.fire(at: target)
            classic.playComputerTurn(using: &generator)
        }
        app.solo.update(classic)
        classicBattle = classic.id

        // The original 5×5 rules.
        var quick = try app.solo.start(mode: .quick, difficulty: .medium, fleet: Rules.quick.randomFleet(using: &generator))
        for target in Rules.quick.allCoordinates.shuffled(using: &generator).prefix(5) {
            try quick.fire(at: target)
            quick.playComputerTurn(using: &generator)
        }
        app.solo.update(quick)
        quickBattle = quick.id

        // Online games in every state.
        let invite = Self.game(mode: .classic, status: .invited, you: .two, opponent: "nemo", rating: 1240, minutesAgo: 3)
        app.online.apply(invite)
        challenge = invite.id

        var duel = try Battle(mode: .classic, fleetOne: Rules.classic.randomFleet(using: &generator), fleetTwo: Rules.classic.randomFleet(using: &generator))
        let duelTargets = duel.fleet(of: .two).flatMap(\.cells).prefix(6)
        for (index, target) in duelTargets.enumerated() {
            try duel.fire(.one, at: target)
            try duel.fire(.two, at: Coordinate(row: index, column: (index * 3) % 10))
        }
        let ahab = Self.game(battle: duel, you: .one, opponent: "ahab", rating: 1210, minutesAgo: 12)
        app.online.apply(ahab)
        onlineBattle = ahab.id

        var quickDuel = try Battle(mode: .quick, fleetOne: Rules.quick.randomFleet(using: &generator), fleetTwo: Rules.quick.randomFleet(using: &generator))
        try quickDuel.fire(.one, at: Coordinate("C3")!)
        app.online.apply(Self.game(battle: quickDuel, you: .one, opponent: "drake", rating: 1088, minutesAgo: 47))

        app.online.apply(Self.game(mode: .classic, status: .matchmaking, you: .one, opponent: nil, rating: 0, minutesAgo: 90))

        var won = try Battle(mode: .classic, fleetOne: Rules.classic.randomFleet(using: &generator), fleetTwo: Rules.classic.randomFleet(using: &generator))
        try won.resign(.two)
        app.online.apply(Self.game(battle: won, you: .one, opponent: "hornblower", rating: 1302, minutesAgo: 60 * 26))
    }

    private static func game(
        mode: GameMode,
        status: GameStatus,
        you: Player,
        opponent: String?,
        rating: Int,
        minutesAgo: Double
    ) -> GameDetail {
        let date = Date(timeIntervalSinceNow: -minutesAgo * 60)
        let summary = GameSummary(
            id: UUID(),
            mode: mode,
            status: status,
            you: you,
            opponent: opponent.map { PlayerSummary(id: UUID(), username: $0, rating: rating) },
            turn: nil,
            outcome: nil,
            yourShipsRemaining: mode.rules.fleet.count,
            opponentShipsRemaining: mode.rules.fleet.count,
            createdAt: date,
            updatedAt: date
        )
        let fleet = status == .invited && you == .two ? [] : mode.rules.randomFleet()
        return GameDetail(summary: summary, yourFleet: fleet, knownOpponentShips: [], moves: [])
    }

    private static func game(battle: Battle, you: Player, opponent: String, rating: Int, minutesAgo: Double) -> GameDetail {
        let date = Date(timeIntervalSinceNow: -minutesAgo * 60)
        let summary = GameSummary(
            id: UUID(),
            mode: battle.mode,
            status: battle.isOver ? .finished : .active,
            you: you,
            opponent: PlayerSummary(id: UUID(), username: opponent, rating: rating),
            turn: battle.turn,
            outcome: battle.outcome,
            yourShipsRemaining: battle.remainingShips(of: you),
            opponentShipsRemaining: battle.remainingShips(of: you.opponent),
            createdAt: date,
            updatedAt: date
        )
        return GameDetail(
            summary: summary,
            yourFleet: battle.fleet(of: you),
            knownOpponentShips: battle.isOver ? battle.fleet(of: you.opponent) : battle.sunkShips(of: you.opponent),
            moves: battle.moves
        )
    }
}

/// Stands in for the game server, so screens that load from it can be shown without one. It
/// answers with sample rankings, an empty list of blocked players, and otherwise as if the server
/// were down.
final class ShowcaseServer: URLProtocol {
    /// A session whose requests are all answered here, so none leave the device.
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ShowcaseServer.self]
        return URLSession(configuration: configuration)
    }

    /// The top ten, with the showcased player in fifth place. Opponents from the showcase lobby
    /// have the same ratings here.
    private static let leaderboard: Data = {
        let captains: [(name: String, rating: Int, wins: Int, losses: Int)] = [
            ("aubrey", 1355, 41, 17),
            ("hornblower", 1302, 36, 18),
            ("nemo", 1240, 30, 19),
            ("ahab", 1210, 27, 20),
            (Showcase.playerName, 1184, 23, 9),
            ("queequeg", 1150, 19, 16),
            ("drake", 1088, 15, 15),
            ("marlow", 1061, 12, 13),
            ("bowline", 1032, 9, 10),
            ("seawolf", 1004, 6, 8),
        ]
        let entries = captains.enumerated().map { index, captain in
            LeaderboardEntry(
                rank: index + 1,
                player: PlayerSummary(
                    id: captain.name == Showcase.playerName ? Showcase.playerID : UUID(),
                    username: captain.name,
                    rating: captain.rating
                ),
                wins: captain.wins,
                losses: captain.losses
            )
        }
        return (try? APICoding.makeEncoder().encode(entries)) ?? Data("[]".utf8)
    }()

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let body: Data? = if path.hasSuffix("/v1/leaderboard") {
            Self.leaderboard
        } else if path.hasSuffix("/v1/me/blocked") {
            Data("[]".utf8)
        } else {
            nil
        }
        guard let url = request.url, let body,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// No server at all: every request fails at once, as it does with nothing listening, and none
/// leaves the process. The showcase's default. With the shared session its screens asked the
/// server the build points at (`localhost:8080`, unless it sets `BattleshipsAPIBaseURL`) for their
/// games and blocked players: whatever was running there answered, and on CI each refused
/// connection had the frameworks write a dozen lines to the log, which is all a strip's log digest
/// then had room for.
final class NoServer: URLProtocol {
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NoServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }

    override func stopLoading() {}
}
#endif
