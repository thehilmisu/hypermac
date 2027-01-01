import XCTest
import CoreGraphics
import Metal
@testable import HyperMacLang
@testable import HyperMacCore
@testable import HyperMacMetal
@testable import HyperMacUI

final class MockWindowDriver: WindowDriverProtocol {
    var windows: [WindowMetadata] = []
    var appliedFrames: [UInt32: CGRect] = [:]
    var liveDraggedFrames: [UInt32: CGRect] = [:]
    var liveScene: LiveVisibleWindowScene?
    var minimizedIds: Set<UInt32>?
    var parkedPositions: [UInt32: CGPoint] = [:]
    var closedWindows: [UInt32] = []
    var focusedWindowId: UInt32?

    func isAccessibilityTrusted(prompt: Bool) -> Bool { true }
    func scanManageableWindows() -> [WindowMetadata] { windows }
    func queryLiveWindowFrame(windowId: UInt32, pid: Int32) -> CGRect? { liveDraggedFrames[windowId] }
    func queryLiveVisibleScene() -> LiveVisibleWindowScene? { liveScene }
    func isWindowMinimized(windowId: UInt32, pid: Int32) -> Bool? {
        guard let minimizedIds else { return nil }
        return minimizedIds.contains(windowId)
    }

    func applyFrame(_ frame: CGRect, to windowId: UInt32, pid: Int32, isFinalSnap: Bool) {
        appliedFrames[windowId] = frame
        parkedPositions.removeValue(forKey: windowId)
    }

    func applyPositionOnly(_ origin: CGPoint, to windowId: UInt32, pid: Int32) {
        parkedPositions[windowId] = origin
    }

    func focusWindow(_ windowId: UInt32, pid: Int32, warpCursorTo center: CGPoint?) {
        focusedWindowId = windowId
    }

    func closeWindow(_ windowId: UInt32, pid: Int32) {
        closedWindows.append(windowId)
    }
}

final class HyperMacTests: XCTestCase {

    // MARK: - 1. Hyprlang Parser & Modifier Matching

    func testDefaultConfigTemplateParsesWithoutDiagnostics() {
        let parser = HyprlangParser()
        let result = parser.parse(source: HyperConfig.defaultConfigTemplate)
        XCTAssertTrue(result.diagnostics.isEmpty, "Unexpected diagnostics: \(result.diagnostics)")
        XCTAssertEqual(result.config.general.gapsIn, 6)
        XCTAssertEqual(result.config.general.gapsOut, 10)
        XCTAssertEqual(result.config.general.layout, .dwindle)
        XCTAssertEqual(result.config.theme.activeThemeId, "tokyo-night")
        XCTAssertFalse(result.config.keyBinds.isEmpty)
        XCTAssertEqual(result.config.mouseBinds.count, 2)
    }

    func testLeftOptionVsRightOptionSeparation() {
        let leftMod = ModifierMask.parse("LEFT_ALT")
        let leftShiftMod = ModifierMask.parse("LEFT_ALT SHIFT")

        // Left-Option matches LEFT_ALT, Right-Option does NOT (stays free for symbols/accents!)
        XCTAssertTrue(leftMod.matches(active: [.leftAlt]))
        XCTAssertFalse(leftMod.matches(active: [.rightAlt]))
        XCTAssertFalse(leftMod.matches(active: [.leftAlt, .shift]))
        XCTAssertTrue(leftShiftMod.matches(active: [.leftAlt, .shift]))
        XCTAssertFalse(leftShiftMod.matches(active: [.rightAlt, .shift]))
    }

    func testKeywordLiveMutation() {
        var cfg = HyperConfig.withOmarchyDefaults()
        let diag1 = HyprlangParser.applyKeyword("general:gaps_in 14", to: &cfg)
        XCTAssertNil(diag1)
        XCTAssertEqual(cfg.general.gapsIn, 14)

        let diag2 = HyprlangParser.applyKeyword("general:layout = master", to: &cfg)
        XCTAssertNil(diag2)
        XCTAssertEqual(cfg.general.layout, .master)
    }

    // MARK: - 2. Dwindle, Master & Aspect-Locked Side-Dock Layouts

    func testDwindleFibonacciSpiralAndSideDock() {
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.general.gapsOut = 10
        cfg.general.gapsIn = 5

        let screen = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        var tree: DwindleNode = .leaf(1)
        tree = tree.inserting(2, near: 1, in: screen)
        tree = tree.inserting(3, near: 2, in: screen)

        // Add an iPhone Simulator window (aspect ratio ~0.46) docked on the right
        let simItem = SideDockItem(windowId: 99, side: .right, aspectRatio: 0.46)
        let frames = LayoutSolver.solveWorkspace(
            usableBounds: screen,
            layoutKind: .dwindle,
            dwindleRoot: tree,
            orderedTiledIds: [1, 2, 3],
            sideDockItems: [simItem],
            config: cfg
        )

        XCTAssertEqual(frames.count, 4)
        let simRect = try! XCTUnwrap(frames[99])
        let tile1 = try! XCTUnwrap(frames[1])
        let tile2 = try! XCTUnwrap(frames[2])
        let tile3 = try! XCTUnwrap(frames[3])

        // Verify Simulator preserves ~0.46 aspect ratio without squishing and never overlaps main tiles
        let actualAspect = simRect.width / simRect.height
        XCTAssertEqual(actualAspect, 0.46, accuracy: 0.015)
        XCTAssertFalse(simRect.intersects(tile1))
        XCTAssertFalse(simRect.intersects(tile2))
        XCTAssertFalse(simRect.intersects(tile3))

        // Verify Fibonacci spiral: tile1 is left column, tile2 is top-middle, tile3 is bottom-middle
        XCTAssertLessThan(tile1.maxX, tile2.minX)
        XCTAssertLessThan(tile2.maxY, tile3.minY)
    }

    // MARK: - 3. Dev Window Rules (Xcode, Simulator, Android Emulator, Godot)

    func testBuiltInDevWindowRules() {
        let rules = HyperConfig.defaultDevWindowRules()

        // iOS Simulator -> sideDock(.right)
        let simMeta = WindowMetadata(
            windowId: 10, pid: 100,
            bundleId: "com.apple.iphonesimulator", appName: "Simulator",
            title: "iPhone 16 Pro", currentFrame: CGRect(x: 0, y: 0, width: 430, height: 932)
        )
        XCTAssertEqual(WindowRuleMatcher.resolve(for: simMeta, rules: rules).placement, .sideDock(.right))

        // Godot main editor -> tiled; Godot (DEBUG) game preview -> floating + centered
        let godotEditor = WindowMetadata(
            windowId: 20, pid: 200,
            bundleId: "org.godotengine.godot", appName: "Godot",
            executablePath: "/Users/thehilmisu/Downloads/Godot.app/Contents/MacOS/Godot",
            title: "Scene - HyperGame - Godot Engine",
            currentFrame: CGRect(x: 0, y: 0, width: 1600, height: 900)
        )
        XCTAssertEqual(WindowRuleMatcher.resolve(for: godotEditor, rules: rules).placement, .tiled)

        let godotPreview = WindowMetadata(
            windowId: 21, pid: 201,
            bundleId: "org.godotengine.godot", appName: "Godot",
            executablePath: "/Users/thehilmisu/Downloads/Godot.app/Contents/MacOS/Godot",
            title: "HyperGame (DEBUG)",
            currentFrame: CGRect(x: 0, y: 0, width: 1280, height: 720)
        )
        let previewPolicy = WindowRuleMatcher.resolve(for: godotPreview, rules: rules)
        XCTAssertEqual(previewPolicy.placement, .floating)
        XCTAssertTrue(previewPolicy.shouldCenter)

        // Xcode Open Quickly -> floating; Native macOS Fullscreen -> unmanaged
        let xcodeOpenQuickly = WindowMetadata(
            windowId: 30, pid: 300,
            bundleId: "com.apple.dt.Xcode", appName: "Xcode",
            title: "Open Quickly", subrole: "AXFloatingWindow",
            currentFrame: CGRect(x: 0, y: 0, width: 600, height: 80)
        )
        XCTAssertEqual(WindowRuleMatcher.resolve(for: xcodeOpenQuickly, rules: rules).placement, .floating)

        let nativeFS = WindowMetadata(
            windowId: 31, pid: 300,
            bundleId: "com.apple.dt.Xcode", appName: "Xcode",
            title: "Package.swift", isNativeFullscreen: true,
            currentFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080)
        )
        XCTAssertEqual(WindowRuleMatcher.resolve(for: nativeFS, rules: rules).placement, .unmanaged)
    }

    // MARK: - 4. Multi-Monitor Virtual Workspaces, 1px Parking, Crash Journal & External Focus

    func testMultiMonitorWorkspacesParkingAndExternalFocus() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let journalURL = tempDir.appendingPathComponent("parked.json")
        let sessionURL = tempDir.appendingPathComponent("session.json")
        let journal = ParkedWindowJournal(journalURL: journalURL)
        let sessionStore = WorkspaceSessionStore(sessionURL: sessionURL)
        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let manager = WorkspaceManager(config: cfg, driver: driver, parkedJournal: journal, sessionStore: sessionStore)
        let mon1 = MonitorDescriptor(id: 1, name: "Built-in Retina", frame: CGRect(x: 0, y: 0, width: 1512, height: 982), hasNotch: true, notchSafeTopInset: 32)
        let mon2 = MonitorDescriptor(id: 2, name: "Studio Display", frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440))
        manager.updateMonitors([mon1, mon2])

        XCTAssertEqual(manager.activeWorkspaceByMonitor[1], 1)
        XCTAssertEqual(manager.activeWorkspaceByMonitor[2], 2)

        let win1 = WindowMetadata(windowId: 101, pid: 500, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "zsh", currentFrame: CGRect(x: 100, y: 100, width: 800, height: 600))
        let win2 = WindowMetadata(windowId: 102, pid: 500, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "hx", currentFrame: CGRect(x: 200, y: 100, width: 800, height: 600))
        driver.windows = [win1, win2]
        manager.reconcileWindows(driver.windows)

        // Switch Monitor 1 to Workspace 3 -> win1 & win2 park at bottom-right 1px corner (1511, 981) and record in disk journal!
        manager.switchWorkspace(to: 3)
        XCTAssertEqual(manager.activeWorkspaceByMonitor[1], 3)
        XCTAssertEqual(driver.parkedPositions[101], CGPoint(x: 1511, y: 981))
        XCTAssertEqual(driver.parkedPositions[102], CGPoint(x: 1511, y: 981))
        XCTAssertEqual(journal.loadStaleRecords().count, 2)

        // Hyprland multi-monitor workspace swap: Monitor 1 switches to Workspace 2 (currently on Monitor 2) -> swaps 2 & 3!
        manager.switchWorkspace(to: 2)
        XCTAssertEqual(manager.activeWorkspaceByMonitor[1], 2)
        XCTAssertEqual(manager.activeWorkspaceByMonitor[2], 3)

        // External activation (Cmd+Tab to win1 on Workspace 1) switches display back to Workspace 1 and unparks win1 & win2!
        Thread.sleep(forTimeInterval: 0.26)
        manager.handleExternalWindowActivated(windowId: 101, pid: 500)
        XCTAssertTrue(manager.isWorkspaceVisible(1))
        XCTAssertTrue(journal.currentParkedRecords().isEmpty)
        XCTAssertNil(driver.parkedPositions[101])
    }

    // MARK: - 5. Cubic-Bezier Overshoot & Metal Pipeline + Wallpaper + Theme Hooks

    func testCubicBezierOvershootAndMetalPipeline() throws {
        let overshoot = UnitBezier(curve: .snappyHypr)
        XCTAssertEqual(overshoot.evaluate(at: 0.0), 0.0, accuracy: 1e-5)
        XCTAssertEqual(overshoot.evaluate(at: 1.0), 1.0, accuracy: 1e-5)
        XCTAssertGreaterThan(overshoot.evaluate(at: 0.65), 1.0, "Overshoot curve should exceed 1.0 mid-transition")

        // Verify GPU buffer alignment & stride match Metal float4 alignment rules (96 bytes, 16-byte aligned)
        XCTAssertEqual(MemoryLayout<BorderInstanceGPU>.stride, 96)
        XCTAssertEqual(MemoryLayout<BorderInstanceGPU>.alignment, 16)
        XCTAssertTrue(HyperMacShaders.borderMSL.contains("vertex VertexOut borderVertex"))
        XCTAssertTrue(HyperMacShaders.borderMSL.contains("fragment float4 borderFragment"))
        XCTAssertTrue(HyperMacShaders.borderMSL.contains("spandrelMask"))

        // When running outside headless sandbox with IOKit GPU access, verify live Metal pipeline compilation
        if MTLCreateSystemDefaultDevice() != nil {
            XCTAssertNotNil(MetalBorderRenderer(), "Metal SDF squircle border shader must compile cleanly on MTLDevice")
        }
    }

    func testUnifiedThemeHooksAndProceduralWallpaper() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Test non-destructive JSONC-preserving Cursor settings.json update (preserves comments, key order & trailing commas)
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let initialJSONC = """
        {
          // Keep my custom editor comments & exact ordering!
          "zeta.lastKeyFirst": true,
          "editor.fontSize": 14,
          "workbench.colorTheme": "Old Theme",
          "vim.useSystemClipboard": true,
        }
        """
        try initialJSONC.write(to: settingsURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(UnifiedThemeManager.safelyUpdateJSONThemeKey(at: settingsURL, themeName: "Catppuccin Mocha"))

        let updatedText = try String(contentsOf: settingsURL, encoding: .utf8)
        XCTAssertTrue(updatedText.contains("// Keep my custom editor comments & exact ordering!"))
        XCTAssertTrue(updatedText.contains("\"workbench.colorTheme\": \"Catppuccin Mocha\""))
        let zetaPos = try XCTUnwrap(updatedText.range(of: "zeta.lastKeyFirst")?.lowerBound)
        let editorPos = try XCTUnwrap(updatedText.range(of: "editor.fontSize")?.lowerBound)
        XCTAssertLessThan(zetaPos, editorPos, "Original key ordering must be preserved without sorting")

        // 2. Test Ghostty, Kitty & Helix include snippet generation
        let themeMgr = UnifiedThemeManager(initialTheme: .tokyoNight, baseConfigDir: tempDir)
        let written = themeMgr.applyTheme(.catppuccinMocha, syncConfig: ThemeSyncConfig(), applyToSystem: false)
        XCTAssertTrue(written.contains(where: { $0.hasSuffix("ghostty.conf") }))
        XCTAssertTrue(written.contains(where: { $0.hasSuffix("kitty.conf") }))
        XCTAssertTrue(written.contains(where: { $0.hasSuffix("helix.toml") }))

        // 3. Test Procedural HiDPI PNG Wallpaper rendering
        let wallURL = tempDir.appendingPathComponent("tokyo-night.png")
        XCTAssertTrue(ProceduralWallpaperGenerator.renderWallpaperPNG(
            for: .tokyoNight,
            size: CGSize(width: 640, height: 400),
            to: wallURL
        ))
        let pngData = try Data(contentsOf: wallURL)
        XCTAssertGreaterThan(pngData.count, 1024)
    }

    func testIPCWireRoundTripAndFuzzyScorer() throws {
        let req = IPCRequest(command: .dispatch(dispatcher: "workspace", argument: "4"), jsonOutput: true)
        let encoded = try JSONEncoder().encode(req)
        let decoded = try JSONDecoder().decode(IPCRequest.self, from: encoded)
        XCTAssertEqual(decoded, req)

        // Verify FuzzyScorer prioritizes prefix & word-boundary matches (e.g. Ghostty, Godot)
        let ghosttyScore = try XCTUnwrap(FuzzyScorer.score(query: "gho", candidate: "Ghostty"))
        let godotScore = try XCTUnwrap(FuzzyScorer.score(query: "gd", candidate: "Godot"))
        XCTAssertGreaterThan(ghosttyScore, 30)
        XCTAssertGreaterThan(godotScore, 10)
        XCTAssertNil(FuzzyScorer.score(query: "xyz", candidate: "Ghostty"))
    }

    func testWorkspaceSessionMemoryAcrossRestartsAndArrowKeyBinds() throws {
        // 1. Verify default config template includes Left/Down/Up/Right arrow binds
        let parsed = HyprlangParser().parse(source: HyperConfig.defaultConfigTemplate)
        XCTAssertTrue(parsed.config.keyBinds.contains(where: { $0.key == "left" && $0.action == .moveFocus(.left) }))
        XCTAssertTrue(parsed.config.keyBinds.contains(where: { $0.key == "right" && $0.action == .moveFocus(.right) }))
        XCTAssertTrue(parsed.config.keyBinds.contains(where: { $0.key == "up" && $0.action == .moveFocus(.up) }))
        XCTAssertTrue(parsed.config.keyBinds.contains(where: { $0.key == "down" && $0.action == .moveFocus(.down) }))

        // 2. Verify WorkspaceSessionStore remembers window workspaces across full restart (even after shutdown unpark!)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let journalURL = tempDir.appendingPathComponent("parked.json")
        let sessionURL = tempDir.appendingPathComponent("session.json")
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mon = MonitorDescriptor(id: 1, name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let w1 = WindowMetadata(windowId: 501, pid: 10, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "cli", currentFrame: CGRect(x: 20, y: 40, width: 700, height: 800))
        let w2 = WindowMetadata(windowId: 502, pid: 20, bundleId: "com.apple.Safari", appName: "Safari", title: "GitHub", currentFrame: CGRect(x: 20, y: 40, width: 700, height: 800))
        let w3 = WindowMetadata(windowId: 503, pid: 30, bundleId: "com.google.Chrome", appName: "Google Chrome", title: "Mail", currentFrame: CGRect(x: 20, y: 40, width: 700, height: 800))

        // First run: move w2 -> Workspace 2, w3 -> Workspace 4, keep active workspace = 1, then shut down cleanly
        do {
            let driver1 = MockWindowDriver()
            driver1.windows = [w1, w2, w3]
            let mgr1 = WorkspaceManager(
                config: cfg,
                driver: driver1,
                parkedJournal: ParkedWindowJournal(journalURL: journalURL),
                sessionStore: WorkspaceSessionStore(sessionURL: sessionURL)
            )
            mgr1.updateMonitors([mon])
            mgr1.reconcileWindows(driver1.windows)

            mgr1.focusSpecificWindow(502)
            mgr1.moveFocusedWindow(toWorkspace: 2, followFocus: false)

            mgr1.focusSpecificWindow(503)
            mgr1.moveFocusedWindow(toWorkspace: 4, followFocus: false)

            mgr1.restoreAllParkedWindowsOnExit()
        }

        // Second run (restart!): all 3 windows appear on screen, session memory restores w1->1, w2->2 (parked!), w3->4 (parked!)
        let driver2 = MockWindowDriver()
        driver2.windows = [w1, w2, w3]
        let mgr2 = WorkspaceManager(
            config: cfg,
            driver: driver2,
            parkedJournal: ParkedWindowJournal(journalURL: journalURL),
            sessionStore: WorkspaceSessionStore(sessionURL: sessionURL)
        )
        mgr2.updateMonitors([mon])
        mgr2.reconcileWindows(driver2.windows)

        XCTAssertEqual(mgr2.windows[501]?.workspaceId, 1)
        XCTAssertEqual(mgr2.windows[502]?.workspaceId, 2)
        XCTAssertEqual(mgr2.windows[503]?.workspaceId, 4)
        XCTAssertFalse(mgr2.windows[501]?.isParked ?? true)
        XCTAssertTrue(mgr2.windows[502]?.isParked ?? false, "Restored inactive workspace window must auto-park on startup")
        XCTAssertTrue(mgr2.windows[503]?.isParked ?? false, "Restored inactive workspace window must auto-park on startup")

        // Privacy check: raw window titles must never appear in session.json on disk, and permissions must be 0600
        let rawSessionText = try String(contentsOf: sessionURL, encoding: .utf8)
        XCTAssertFalse(rawSessionText.contains("GitHub"))
        XCTAssertFalse(rawSessionText.contains("Mail"))
        let attrs = try FileManager.default.attributesOfItem(atPath: sessionURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    // MARK: - 6. Regression Suite for All 9 QA-Reported Bugs & Static Findings

    func testBug1_HiddenOrBusyAppPreservesWorkspaceAndParkedJournal() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let journal = ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("parked.json"))
        let session = WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("session.json"))
        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(config: cfg, driver: driver, parkedJournal: journal, sessionStore: session)
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        let w1 = WindowMetadata(windowId: 11, pid: 100, bundleId: "app.one", appName: "One", title: "One", currentFrame: CGRect(x: 0, y: 30, width: 700, height: 800))
        let w2 = WindowMetadata(windowId: 22, pid: 200, bundleId: "app.two", appName: "Two", title: "Secret Subject", currentFrame: CGRect(x: 0, y: 30, width: 700, height: 800))
        mgr.reconcileWindows([w1, w2])

        // Move w2 to Workspace 3 (parked) while viewing Workspace 1
        mgr.focusSpecificWindow(22)
        mgr.moveFocusedWindow(toWorkspace: 3, followFocus: false)
        XCTAssertEqual(mgr.windows[22]?.workspaceId, 3)
        XCTAssertNotNil(journal.parkedRecord(for: 22))

        // App 200 is busy/unresponsive for one scan -> w2 must NOT be dropped or lose its parked journal!
        mgr.reconcileWindows(WindowScanResult(windows: [w1], hiddenPids: [], unresponsivePids: [200]))
        XCTAssertEqual(mgr.windows[22]?.workspaceId, 3)
        XCTAssertNotNil(journal.parkedRecord(for: 22))

        // App 200 is hidden via Cmd+H -> w2 must STILL remember Workspace 3 and keep its parked rescue record!
        mgr.reconcileWindows(WindowScanResult(windows: [w1], hiddenPids: [200], unresponsivePids: []))
        XCTAssertEqual(mgr.windows[22]?.workspaceId, 3)
        XCTAssertNotNil(journal.parkedRecord(for: 22))

        // App 200 unhides while user is still on Workspace 1 -> w2 stays on Workspace 3 (parked), NOT dumped onto Workspace 1!
        mgr.reconcileWindows(WindowScanResult(windows: [w1, w2], hiddenPids: [], unresponsivePids: []))
        XCTAssertEqual(mgr.windows[22]?.workspaceId, 3)
        XCTAssertTrue(mgr.windows[22]?.isParked ?? false)
    }

    func testBug2_AnimationsDisabledStillAppliesWindowFramesImmediately() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        let w1 = WindowMetadata(windowId: 1, pid: 10, bundleId: "a", appName: "A", title: "A", currentFrame: CGRect(x: 50, y: 50, width: 400, height: 400))
        mgr.reconcileWindows([w1])
        let fullWidthRect = try XCTUnwrap(driver.appliedFrames[1])
        XCTAssertGreaterThan(fullWidthRect.width, 1300)

        // Add second window with animations OFF -> w1 MUST shrink to left half immediately via driver.applyFrame!
        let w2 = WindowMetadata(windowId: 2, pid: 20, bundleId: "b", appName: "B", title: "B", currentFrame: CGRect(x: 80, y: 80, width: 400, height: 400))
        mgr.reconcileWindows([w1, w2])
        let splitRect1 = try XCTUnwrap(driver.appliedFrames[1])
        let splitRect2 = try XCTUnwrap(driver.appliedFrames[2])
        XCTAssertLessThan(splitRect1.width, 750, "Existing window must receive updated half-screen position even with animations off")
        XCTAssertGreaterThan(splitRect2.minX, splitRect1.maxX)
    }

    func testBug3_MonocleNewTiledWindowAndFloatingDialogNeverVanish() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        let w1 = WindowMetadata(windowId: 1, pid: 10, bundleId: "a", appName: "A", title: "A", currentFrame: CGRect(x: 0, y: 30, width: 600, height: 600))
        mgr.reconcileWindows([w1])
        mgr.toggleMonocle(fullBleed: false)
        XCTAssertEqual(mgr.workspaces[1]?.monocleMode, .barVisible)

        // Open a floating dialog + a new tiled window while in monocle mode
        let dialog = WindowMetadata(windowId: 2, pid: 10, bundleId: "a", appName: "A", title: "Save", subrole: "AXDialog", isResizable: false, currentFrame: CGRect(x: 300, y: 200, width: 420, height: 260))
        let w3 = WindowMetadata(windowId: 3, pid: 30, bundleId: "c", appName: "C", title: "New Terminal", currentFrame: CGRect(x: 100, y: 100, width: 600, height: 500))
        mgr.reconcileWindows([w1, dialog, w3])

        XCTAssertFalse(mgr.windows[2]?.isParked ?? true, "Floating dialog must stay visible above monocle window")
        XCTAssertFalse(mgr.windows[3]?.isParked ?? true, "Newly opened tiled window must promote to monocle stage instead of parking")
        XCTAssertEqual(mgr.workspaces[1]?.monocleWindowId, 3)
    }

    func testBug4And5_MonitorUnplugParksOrphansAndCrossMonitorMoveNeverSwapsWorkspaces() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        let mon1 = MonitorDescriptor(id: 1, name: "Left", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let mon2 = MonitorDescriptor(id: 2, name: "Right", frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        mgr.updateMonitors([mon1, mon2])

        let w1 = WindowMetadata(windowId: 1, pid: 10, bundleId: "a", appName: "A", title: "A", currentFrame: CGRect(x: 100, y: 100, width: 600, height: 600))
        let w2 = WindowMetadata(windowId: 2, pid: 20, bundleId: "b", appName: "B", title: "B", currentFrame: CGRect(x: 200, y: 100, width: 600, height: 600))
        mgr.reconcileWindows([w1, w2])

        // Bug 5A: Move w2 right onto EMPTY Monitor 2 -> w2 must physically tile onto Monitor 2 (x >= 1440)!
        mgr.focusSpecificWindow(2)
        mgr.swapFocusedWindow(in: .right)
        XCTAssertEqual(mgr.windows[2]?.workspaceId, 2)
        XCTAssertGreaterThanOrEqual(driver.appliedFrames[2]?.minX ?? 0, 1440)
        XCTAssertEqual(mgr.activeWorkspaceByMonitor[1], 1)
        XCTAssertEqual(mgr.activeWorkspaceByMonitor[2], 2)

        // Bug 5B: Move w1 right onto OCCUPIED Monitor 2 -> w1 joins Monitor 2 WITHOUT swapping Monitor 1 & 2 workspaces!
        mgr.focusSpecificWindow(1)
        mgr.swapFocusedWindow(in: .right)
        XCTAssertEqual(mgr.windows[1]?.workspaceId, 2)
        XCTAssertEqual(mgr.activeWorkspaceByMonitor[1], 1, "Monitor 1 must stay on Workspace 1")
        XCTAssertEqual(mgr.activeWorkspaceByMonitor[2], 2, "Monitor 2 must stay on Workspace 2")

        // Bug 4: Unplug Monitor 2 -> windows on Workspace 2 must immediately park at Monitor 1's 1px corner!
        mgr.updateMonitors([mon1])
        XCTAssertTrue(mgr.windows[1]?.isParked ?? false)
        XCTAssertTrue(mgr.windows[2]?.isParked ?? false)
        XCTAssertEqual(driver.parkedPositions[1], CGPoint(x: 1439, y: 899))
        XCTAssertEqual(driver.parkedPositions[2], CGPoint(x: 1439, y: 899))
    }

    func testBug6_7_8_9_AndHysteresis() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        let sessionURL = tempDir.appendingPathComponent("s.json")
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        // Bug 7: Zero monitors before Accessibility granted must never crash on DTO queries or dispatches
        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: sessionURL)
        )
        XCTAssertEqual(mgr.workspaceDTOs().count, 9)
        XCTAssertTrue(mgr.monitorDTOs().isEmpty)
        mgr.dispatch(.workspace(2))
        mgr.dispatch(.cycleLayout)

        // Bug 8: Duplicate window IDs in scan must never trap
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])
        let w1 = WindowMetadata(windowId: 7, pid: 10, bundleId: "a", appName: "A", title: "A", currentFrame: CGRect(x: 50, y: 50, width: 500, height: 500))
        let w2 = WindowMetadata(windowId: 8, pid: 20, bundleId: "b", appName: "B", title: "B", currentFrame: CGRect(x: 50, y: 50, width: 500, height: 500))
        mgr.reconcileWindows([w1, w1, w2, w2])
        XCTAssertEqual(mgr.windows.count, 2)

        // Bug 6: Rescue parked windows brings hidden-workspace windows onto current workspace WITHOUT freezing sessionStore
        mgr.focusSpecificWindow(8)
        mgr.moveFocusedWindow(toWorkspace: 4, followFocus: false)
        XCTAssertTrue(mgr.windows[8]?.isParked ?? false)
        mgr.dispatch(.restoreParked)
        XCTAssertFalse(mgr.windows[8]?.isParked ?? true)
        XCTAssertEqual(mgr.windows[8]?.workspaceId, 1)

        // Session store must still record subsequent moves!
        mgr.focusSpecificWindow(8)
        mgr.moveFocusedWindow(toWorkspace: 5, followFocus: false)
        let savedAfterRescue = WorkspaceSessionStore(sessionURL: sessionURL).initialSnapshot
        XCTAssertEqual(savedAfterRescue?.windows.first(where: { $0.windowId == 8 })?.workspaceId, 5)

        // Bug 9 & ConfigFileUpdater: Theme change updates default config borders across reloads & persists toggles
        let confURL = tempDir.appendingPathComponent("hypermac.conf")
        try HyperConfig.defaultConfigTemplate.write(to: confURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(ConfigFileUpdater.updateSectionKey(section: "theme", key: "name", value: "gruvbox", in: confURL))
        XCTAssertTrue(ConfigFileUpdater.updateSectionKey(section: "bar", key: "floating_pills", value: "true", in: confURL))
        let reparsed = HyprlangParser().parseFile(at: confURL)
        XCTAssertEqual(reparsed.config.general.activeBorder, OmarchyTheme.gruvbox.activeBorder)
        XCTAssertTrue(reparsed.config.bar.floatingPills)

        // Top-edge menu bar hysteresis: enters at y <= 3, stays yielding at y = 20, exits only past y > 44
        let frames = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let enter = InputEventTap.evaluateTopEdgeHysteresis(currentlyYielding: false, cursorQuartz: CGPoint(x: 200, y: 2), monitorFrames: frames)
        XCTAssertTrue(enter)
        let holdMenu = InputEventTap.evaluateTopEdgeHysteresis(currentlyYielding: true, cursorQuartz: CGPoint(x: 200, y: 22), monitorFrames: frames)
        XCTAssertTrue(holdMenu, "Top bar must remain hidden while user interacts with Mac menu bar at y=22")
        let exitMenu = InputEventTap.evaluateTopEdgeHysteresis(currentlyYielding: true, cursorQuartz: CGPoint(x: 200, y: 50), monitorFrames: frames)
        XCTAssertFalse(exitMenu)
    }

    // MARK: - 7. Second-Round QA Regression Suite (All 6 Remaining Edge Cases)

    func testRound2_1_UnplugMonitorClampsFloatingAndQuitRestoredWindowsOntoConnectedDisplay() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        let mon1 = MonitorDescriptor(id: 1, name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let mon2 = MonitorDescriptor(id: 2, name: "External", frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        mgr.updateMonitors([mon1, mon2])

        // Place a tiled window + a floating window on Monitor 2 (Workspace 2, x >= 1440)
        let wTiled = WindowMetadata(windowId: 201, pid: 10, bundleId: "a", appName: "A", title: "TiledOnExt", currentFrame: CGRect(x: 1600, y: 100, width: 900, height: 700))
        let wFloat = WindowMetadata(windowId: 202, pid: 20, bundleId: "b", appName: "B", title: "FloatOnExt", subrole: "AXDialog", isResizable: false, currentFrame: CGRect(x: 1900, y: 220, width: 500, height: 360))
        mgr.reconcileWindows([wTiled, wFloat])
        XCTAssertEqual(mgr.windows[201]?.workspaceId, 2)
        XCTAssertEqual(mgr.windows[202]?.workspaceId, 2)

        // Unplug Monitor 2 -> both windows park on Monitor 1, and their saved restore/floating coordinates clamp onto Monitor 1!
        mgr.updateMonitors([mon1])
        XCTAssertTrue(mgr.windows[201]?.isParked ?? false)
        XCTAssertTrue(mgr.windows[202]?.isParked ?? false)

        // Switch Monitor 1 to Workspace 2 -> floating window must open ON Monitor 1 (0..1440), NOT off-screen at x=1900!
        mgr.switchWorkspace(to: 2)
        let floatApplied = try XCTUnwrap(driver.appliedFrames[202])
        XCTAssertTrue(mon1.frame.contains(CGPoint(x: floatApplied.midX, y: floatApplied.midY)), "Floating window must clamp onto connected display, got \(floatApplied)")

        // Switch back to Workspace 1 (parking Workspace 2) and quit HyperMac -> restored frames must lie ON Monitor 1!
        mgr.switchWorkspace(to: 1)
        mgr.restoreAllParkedWindowsOnExit()
        let restoredTiled = try XCTUnwrap(driver.appliedFrames[201])
        let restoredFloat = try XCTUnwrap(driver.appliedFrames[202])
        XCTAssertTrue(mon1.frame.contains(CGPoint(x: restoredTiled.midX, y: restoredTiled.midY)), "Quit-restored tiled window must be on Monitor 1, got \(restoredTiled)")
        XCTAssertTrue(mon1.frame.contains(CGPoint(x: restoredFloat.midX, y: restoredFloat.midY)), "Quit-restored floating window must be on Monitor 1, got \(restoredFloat)")
    }

    func testRound2_2_ReopenMinimizedWindowFromAnotherWorkspaceInBothEventOrders() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false
        let mon1 = MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))

        // Order A: `reconcileWindows` arrives FIRST when un-minimizing (simulated driver omits minimized window)
        do {
            let driver = MockWindowDriver()
            let mgr = WorkspaceManager(
                config: cfg,
                driver: driver,
                parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("pA.json")),
                sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("sA.json"))
            )
            mgr.updateMonitors([mon1])
            let w1 = WindowMetadata(windowId: 10, pid: 100, bundleId: "app.a", appName: "A", title: "Doc", currentFrame: CGRect(x: 50, y: 50, width: 600, height: 600))
            let w5 = WindowMetadata(windowId: 50, pid: 500, bundleId: "app.b", appName: "B", title: "Term", currentFrame: CGRect(x: 50, y: 50, width: 600, height: 600))
            driver.windows = [w1, w5]
            mgr.reconcileWindows(driver.windows)
            mgr.focusSpecificWindow(50)
            mgr.moveFocusedWindow(toWorkspace: 5, followFocus: false)

            // Minimize w1 on Workspace 1, then go to Workspace 5
            driver.windows = [w5]
            mgr.reconcileWindows(driver.windows)
            mgr.switchWorkspace(to: 5)
            XCTAssertEqual(mgr.currentActiveWorkspaceId(), 5)

            // Reopen w1: reconcileWindows arrives FIRST
            driver.windows = [w1, w5]
            mgr.reconcileWindows(driver.windows)
            XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1, "Reopening minimized window must bring user back to Workspace 1")
            XCTAssertFalse(mgr.windows[10]?.isParked ?? true)
            XCTAssertEqual(mgr.focusedWindowId, 10)
        }

        // Order B: `handleExternalWindowActivated` arrives FIRST (immediately after switchWorkspace with zero sleep!)
        do {
            let driver = MockWindowDriver()
            let mgr = WorkspaceManager(
                config: cfg,
                driver: driver,
                parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("pB.json")),
                sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("sB.json"))
            )
            mgr.updateMonitors([mon1])
            let w1 = WindowMetadata(windowId: 11, pid: 101, bundleId: "app.a", appName: "A", title: "Doc", currentFrame: CGRect(x: 50, y: 50, width: 600, height: 600))
            let w5 = WindowMetadata(windowId: 51, pid: 501, bundleId: "app.b", appName: "B", title: "Term", currentFrame: CGRect(x: 50, y: 50, width: 600, height: 600))
            driver.windows = [w1, w5]
            mgr.reconcileWindows(driver.windows)
            mgr.focusSpecificWindow(51)
            mgr.moveFocusedWindow(toWorkspace: 5, followFocus: false)

            // Minimize w1, switch to Workspace 5, then fire handleExternalWindowActivated FIRST
            driver.windows = [w5]
            mgr.reconcileWindows(driver.windows)
            mgr.switchWorkspace(to: 5)

            driver.windows = [w1, w5]
            mgr.handleExternalWindowActivated(windowId: 11, pid: 101)
            XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1, "External focus before scan must switch to Workspace 1 and unpark")
            XCTAssertFalse(mgr.windows[11]?.isParked ?? true)
            XCTAssertEqual(mgr.focusedWindowId, 11)
        }

        // Order C: Explicit AX `minimizedWindowIds` tracking path
        do {
            let driver = MockWindowDriver()
            let mgr = WorkspaceManager(
                config: cfg,
                driver: driver,
                parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("pC.json")),
                sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("sC.json"))
            )
            mgr.updateMonitors([mon1])
            let w1 = WindowMetadata(windowId: 12, pid: 102, bundleId: "app.a", appName: "A", title: "Doc", currentFrame: CGRect(x: 50, y: 50, width: 600, height: 600))
            mgr.reconcileWindows([w1])
            mgr.reconcileWindows(WindowScanResult(windows: [], minimizedWindowIds: [12]))
            XCTAssertTrue(mgr.windows[12]?.isMinimized ?? false)

            mgr.switchWorkspace(to: 5)
            mgr.reconcileWindows(WindowScanResult(windows: [w1], minimizedWindowIds: []))
            XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1)
            XCTAssertFalse(mgr.windows[12]?.isMinimized ?? true)
            XCTAssertFalse(mgr.windows[12]?.isParked ?? true)
        }
    }

    func testRound2_3_ChoosingWorkspaceLayoutDoesNotChangeOtherWorkspaces() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        // Pick Master on Workspace 1, then toggle dimming / applyConfig
        mgr.setActiveWorkspaceLayout(.master)
        XCTAssertEqual(mgr.workspaces[1]?.layoutKind, .master)
        XCTAssertEqual(mgr.workspaces[2]?.layoutKind, .dwindle)

        cfg.decoration.dimInactive = true
        mgr.applyConfig(cfg)

        XCTAssertEqual(mgr.workspaces[1]?.layoutKind, .master)
        for wsId in 2...9 {
            XCTAssertEqual(mgr.workspaces[wsId]?.layoutKind, .dwindle, "Workspace \(wsId) must stay dwindle")
        }
    }

    func testRound2_4_SwitchingBrowserTabUpdatesTopBarWindowTitleImmediately() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        var tab1 = WindowMetadata(windowId: 77, pid: 300, bundleId: "com.apple.Safari", appName: "Safari", title: "Tab One", currentFrame: CGRect(x: 10, y: 40, width: 1420, height: 850))
        mgr.reconcileWindows([tab1])
        XCTAssertEqual(mgr.focusedClientDTO()?.title, "Tab One")

        var stateChangedCalls = 0
        mgr.onStateChanged = { stateChangedCalls += 1 }

        tab1.title = "Tab Two — PR Review"
        mgr.reconcileWindows([tab1])

        XCTAssertEqual(stateChangedCalls, 1, "onStateChanged must fire when window title changes so Top Bar updates immediately")
        XCTAssertEqual(mgr.focusedClientDTO()?.title, "Tab Two — PR Review")
    }

    func testRound2_5_AllDisplaysBrieflyDisappearPreservesActiveWorkspace() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        let mgr = WorkspaceManager(
            config: .withOmarchyDefaults(),
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        let mon1 = MonitorDescriptor(id: 1, name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        mgr.updateMonitors([mon1])
        mgr.switchWorkspace(to: 5)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 5)

        // All displays briefly vanish (e.g. sleep/wake or DisplayPort link reset), then reconnect
        mgr.updateMonitors([])
        mgr.updateMonitors([mon1])
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 5, "Display must resume on Workspace 5 after transient 0-display state")
    }

    func testRound2_6_MidScanWindowTimeoutPreservesWindowAndParkedRescueRecord() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let journal = ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json"))
        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: journal,
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        // Two windows of the SAME app (PID 500); move wB to Workspace 3 (parked)
        let wA = WindowMetadata(windowId: 901, pid: 500, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "A", currentFrame: CGRect(x: 10, y: 40, width: 700, height: 800))
        let wB = WindowMetadata(windowId: 902, pid: 500, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "B", currentFrame: CGRect(x: 720, y: 40, width: 700, height: 800))
        mgr.reconcileWindows([wA, wB])
        mgr.focusSpecificWindow(902)
        mgr.moveFocusedWindow(toWorkspace: 3, followFocus: false)
        XCTAssertNotNil(journal.parkedRecord(for: 902))

        // Mid-scan timeout: wA succeeded, wB timed out on readFrame (`unresponsiveWindowIds: [902]`)
        mgr.reconcileWindows(WindowScanResult(windows: [wA], unresponsiveWindowIds: [902]))
        XCTAssertEqual(mgr.windows[902]?.workspaceId, 3)
        XCTAssertNotNil(journal.parkedRecord(for: 902), "Mid-scan window timeout must preserve parked rescue record")
    }

    func testLauncherListsNewWindowActionAboveExistingWindowsAndSpawnsOnCurrentWorkspace() throws {
        // 1. Verify LauncherViewModel shows "Ghostty — New Window" (+ NEW) at #1 above existing WS 1 Ghostty windows
        let vm = LauncherViewModel()
        let openClients = [
            ClientInfoDTO(windowId: 101, pid: 500, appName: "Ghostty", bundleId: "com.mitchellh.ghostty", title: "Antigravity CLI", workspaceId: 1, floating: false, sideDocked: false, focused: false, x: 0, y: 0, width: 600, height: 800),
            ClientInfoDTO(windowId: 102, pid: 500, appName: "Ghostty", bundleId: "com.mitchellh.ghostty", title: "Server Logs", workspaceId: 1, floating: false, sideDocked: false, focused: false, x: 600, y: 0, width: 600, height: 800)
        ]
        let apps = [
            URL(fileURLWithPath: "/Applications/Ghostty.app"),
            URL(fileURLWithPath: "/Applications/Safari.app")
        ]
        vm.reloadEntries(openClients: openClients, cachedApps: apps)
        vm.query = "ghostty"

        XCTAssertEqual(vm.filtered.count, 3)
        XCTAssertEqual(vm.filtered[0].title, "Ghostty")
        XCTAssertEqual(vm.filtered[0].badge, "APP")
        XCTAssertEqual(vm.filtered[1].badge, "WS 1")
        XCTAssertEqual(vm.filtered[2].badge, "WS 1")

        // 2. Verify `prepareForNewWindowSpawn(pid:)` keeps user on Workspace 2 and lands the newly spawned window on Workspace 2
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        let g1 = WindowMetadata(windowId: 101, pid: 500, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "One", currentFrame: CGRect(x: 10, y: 40, width: 700, height: 800))
        let browser = WindowMetadata(windowId: 201, pid: 600, bundleId: "com.apple.Safari", appName: "Safari", title: "Docs", currentFrame: CGRect(x: 10, y: 40, width: 1400, height: 800))
        mgr.reconcileWindows([g1, browser])
        mgr.focusSpecificWindow(201)
        mgr.moveFocusedWindow(toWorkspace: 2, followFocus: true)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 2)

        // User spawns a new Ghostty window from Workspace 2: activating PID 500 must NOT yank back to Workspace 1,
        // and the new Ghostty window (103) must tile right onto Workspace 2!
        mgr.prepareForNewWindowSpawn(pid: 500)
        mgr.handleExternalWindowActivated(windowId: 101, pid: 500)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 2, "Must not yank user back to Workspace 1 while spawning new window")

        let gNew = WindowMetadata(windowId: 103, pid: 500, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "New Shell", currentFrame: CGRect(x: 100, y: 100, width: 700, height: 600))
        mgr.reconcileWindows([g1, browser, gNew])
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 2)
        XCTAssertEqual(mgr.windows[103]?.workspaceId, 2, "Newly spawned Ghostty window must tile onto Workspace 2")
        XCTAssertEqual(mgr.focusedWindowId, 103)
    }

    func testClosingWindowWithCmdWNeverJumpsToSameAppOnAnotherWorkspace() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))])

        // Setup: Ghostty (101) on WS 1, Chrome A (301) on WS 3 (parked), Chrome B (302) opened & focused on WS 1
        let ghostty = WindowMetadata(windowId: 101, pid: 500, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "Shell", currentFrame: CGRect(x: 10, y: 40, width: 700, height: 800))
        let chromeWS3 = WindowMetadata(windowId: 301, pid: 700, bundleId: "com.google.Chrome", appName: "Google Chrome", title: "AdMob", currentFrame: CGRect(x: 10, y: 40, width: 700, height: 800))
        driver.windows = [ghostty, chromeWS3]
        mgr.reconcileWindows(driver.windows)
        mgr.focusSpecificWindow(301)
        mgr.moveFocusedWindow(toWorkspace: 3, followFocus: false)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1)

        // Open new Chrome B (302) on WS 1 and focus it
        let chromeWS1 = WindowMetadata(windowId: 302, pid: 700, bundleId: "com.google.Chrome", appName: "Google Chrome", title: "New Tab", currentFrame: CGRect(x: 700, y: 40, width: 700, height: 800))
        driver.windows = [ghostty, chromeWS3, chromeWS1]
        mgr.reconcileWindows(driver.windows)
        mgr.focusSpecificWindow(302)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1)
        XCTAssertEqual(mgr.focusedWindowId, 302)

        // User closes Chrome B (302) with Cmd+W:
        // Step 1: Chrome immediately fires kAXFocusedWindowChanged for parked Chrome A (301) on WS 3 BEFORE/AS 302 disappears!
        Thread.sleep(forTimeInterval: 0.46)
        mgr.handleExternalWindowActivated(windowId: 301, pid: 700, source: .axFocusedWindowChanged)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1, "Closing Chrome on WS 1 must NOT jump to parked Chrome on WS 3")

        // Step 2: Reconcile removes closed Chrome B (302) -> stays on WS 1 and focuses Ghostty (101) on WS 1!
        driver.windows = [ghostty, chromeWS3]
        mgr.reconcileWindows(driver.windows)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1)
        XCTAssertEqual(mgr.focusedWindowId, 101, "Remaining window on WS 1 should receive focus")
        XCTAssertEqual(driver.focusedWindowId, 101)
        XCTAssertTrue(mgr.windows[301]?.isParked ?? false, "WS 3 Chrome must remain parked on WS 3")

        // Even if `.appActivation` echoes for Chrome PID 700 right after closing, stay on WS 1!
        mgr.handleExternalWindowActivated(windowId: 301, pid: 700, source: .appActivation)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1)

        // Genuine Cmd+Tab from Ghostty (PID 500) to Chrome (PID 700) >1s later MUST still switch to WS 3!
        Thread.sleep(forTimeInterval: 1.05)
        mgr.handleExternalWindowActivated(windowId: 301, pid: 700, source: .appActivation)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 3, "Intentional Cmd+Tab to Chrome from another app must still switch to WS 3")
    }

    func testFloatingGameWindowNativeDragAndSystemSettingsMinWidthAdaptation() throws {
        // 1. Verify System Settings auto-floats centered by default so its ~715pt minimum width never overflows a 660pt half-tile
        let rules = HyperConfig.defaultDevWindowRules()
        let sysSettings = WindowMetadata(
            windowId: 40, pid: 400,
            bundleId: "com.apple.systempreferences", appName: "System Settings",
            title: "Accessibility",
            currentFrame: CGRect(x: 0, y: 0, width: 715, height: 620)
        )
        let settingsPolicy = WindowRuleMatcher.resolve(for: sysSettings, rules: rules)
        XCTAssertEqual(settingsPolicy.placement, .floating)
        XCTAssertTrue(settingsPolicy.shouldCenter)

        // 2. Verify dragging a floating Godot/Rotorworks game window by its native titlebar updates the yellow focus border at 120 Hz!
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: tempDir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: tempDir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors([MonitorDescriptor(id: 1, name: "Retina", frame: CGRect(x: 0, y: 0, width: 1352, height: 878))])

        let rotorworks = WindowMetadata(
            windowId: 777, pid: 900,
            bundleId: "org.godotengine.godot", appName: "Godot",
            title: "Rotorworks (DEBUG)",
            currentFrame: CGRect(x: 200, y: 120, width: 960, height: 540)
        )
        mgr.reconcileWindows([rotorworks])
        XCTAssertEqual(mgr.windows[777]?.placement, .floating)

        // Simulate user dragging Rotorworks natively by its macOS titlebar to (340, 210)
        let draggedRect = CGRect(x: 340, y: 210, width: 960, height: 540)
        driver.liveDraggedFrames[777] = draggedRect
        mgr.setNativeMouseDragActive(true)
        let frameTick = mgr.tickAnimations()
        XCTAssertEqual(frameTick.activeWindowFrame, draggedRect, "Focus border must track floating game window live during native titlebar drag")
        mgr.setNativeMouseDragActive(false)
        XCTAssertEqual(mgr.windows[777]?.floatingFrame, draggedRect)

        // Also verify programmatic game window move/resize via AXWindowMoved / reconcileWindows updates focus border immediately
        var movedGame = rotorworks
        movedGame.currentFrame = CGRect(x: 80, y: 60, width: 1100, height: 640)
        mgr.reconcileWindows([movedGame])
        XCTAssertEqual(mgr.tickAnimations().activeWindowFrame, movedGame.currentFrame)

        // 3. Verify 3-pane layout (Left Ghostty + Top-Right Ghostty + Bottom-Right Preview with 725pt minimum toolbar width)
        // widens the entire right column AND moves Preview left so Top-Right and Bottom-Right share exact flush minX & maxX!
        let leftTerm = WindowMetadata(windowId: 801, pid: 910, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "Left", currentFrame: CGRect(x: 10, y: 40, width: 660, height: 800))
        let topRightTerm = WindowMetadata(windowId: 802, pid: 910, bundleId: "com.mitchellh.ghostty", appName: "Ghostty", title: "TopRight", currentFrame: CGRect(x: 682, y: 40, width: 660, height: 400))
        let bottomRightPreview = WindowMetadata(windowId: 803, pid: 930, bundleId: "com.apple.Preview", appName: "Preview", title: "void_siege.png", currentFrame: CGRect(x: 682, y: 450, width: 725, height: 400))
        mgr.reconcileWindows([leftTerm, topRightTerm, bottomRightPreview])

        let initialPreviewTarget = try XCTUnwrap(mgr.windows[803]?.targetFrame)
        XCTAssertLessThan(initialPreviewTarget.width, 680) // Initially ~660pt half-screen column on 1352pt screen

        // Preview refuses to shrink narrower than 725pt at its old X=682 (which stuck off-screen to X=1407!):
        let clampedPreview = CGRect(x: initialPreviewTarget.minX, y: initialPreviewTarget.minY, width: 725, height: initialPreviewTarget.height)
        mgr.handleObservedActualFrame(windowId: 803, actualFrame: clampedPreview)

        let adjustedLeft = try XCTUnwrap(mgr.windows[801]?.targetFrame)
        let adjustedTopRight = try XCTUnwrap(mgr.windows[802]?.targetFrame)
        let adjustedBottomRight = try XCTUnwrap(mgr.windows[803]?.targetFrame)

        XCTAssertGreaterThanOrEqual(adjustedBottomRight.width, 725, "Right column must widen to accommodate Preview's 725pt min width")
        XCTAssertEqual(adjustedTopRight.minX, adjustedBottomRight.minX, "Top-Right and Bottom-Right must align flush on left edge")
        XCTAssertEqual(adjustedTopRight.maxX, adjustedBottomRight.maxX, "Top-Right and Bottom-Right must align flush on right edge")
        XCTAssertLessThanOrEqual(adjustedBottomRight.maxX, 1342, "Bottom-Right Preview must stay inside 10pt outer screen margin")
        XCTAssertLessThan(adjustedLeft.maxX, adjustedBottomRight.minX, "Left pane must shrink cleanly without overlap")
    }

    // MARK: - New & externally opened windows

    private func makeManager(
        _ driver: MockWindowDriver,
        monitors: [MonitorDescriptor] = [MonitorDescriptor(id: 1, name: "Main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))]
    ) -> WorkspaceManager {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false
        let mgr = WorkspaceManager(
            config: cfg,
            driver: driver,
            parkedJournal: ParkedWindowJournal(journalURL: dir.appendingPathComponent("p.json")),
            sessionStore: WorkspaceSessionStore(sessionURL: dir.appendingPathComponent("s.json"))
        )
        mgr.updateMonitors(monitors)
        return mgr
    }

    private func window(
        _ id: UInt32, pid: Int32, app: String = "App", title: String = "", subrole: String = "AXStandardWindow",
        frame: CGRect = CGRect(x: 100, y: 100, width: 700, height: 500)
    ) -> WindowMetadata {
        WindowMetadata(windowId: id, pid: pid, bundleId: "test.\(app)", appName: app, title: title, subrole: subrole, currentFrame: frame)
    }

    /// A snapshot taken `offset` seconds from now.
    private func scan(_ windows: [WindowMetadata], offset: TimeInterval = 0, otherSpace: Set<UInt32> = []) -> WindowScanResult {
        WindowScanResult(windows: windows, otherSpaceWindowIds: otherSpace, capturedAt: ProcessInfo.processInfo.systemUptime + offset)
    }

    func testNewWindowReceivesRealKeyboardFocusButHelperPanelsDoNot() {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)
        let term = window(1, pid: 10), tool = window(2, pid: 20)
        mgr.reconcileWindows([term])
        mgr.reconcileWindows([term, tool])
        XCTAssertEqual(mgr.focusedWindowId, 2)
        XCTAssertEqual(driver.focusedWindowId, 2, "Keyboard focus must follow the border to a window opened from a CLI")

        mgr.reconcileWindows([term, tool, window(3, pid: 30, subrole: "AXFloatingWindow")])
        XCTAssertEqual(mgr.focusedWindowId, 2)
        XCTAssertEqual(driver.focusedWindowId, 2)
    }

    func testBackgroundWindowClosingDoesNotStealFocus() {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)
        let a = window(1, pid: 10), b = window(2, pid: 20)
        mgr.reconcileWindows([a, b])
        mgr.focusSpecificWindow(1)
        driver.focusedWindowId = nil
        mgr.reconcileWindows([a])
        XCTAssertEqual(mgr.focusedWindowId, 1)
        XCTAssertNil(driver.focusedWindowId, "Focus did not change, so nothing may be raised")
    }

    func testTiledWindowThatRestoresItsOwnFrameIsPutBackButNotForever() throws {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)
        let stubborn = window(1, pid: 10)
        mgr.reconcileWindows(scan([stubborn]))
        let target = try XCTUnwrap(mgr.windows[1]?.targetFrame)

        driver.appliedFrames = [:]
        mgr.reconcileWindows(scan([stubborn], offset: 0.1))
        XCTAssertNil(driver.appliedFrames[1], "A snapshot this fresh may predate our own move")

        var corrections = 0
        for step in 1...8 {
            driver.appliedFrames = [:]
            mgr.reconcileWindows(scan([stubborn], offset: Double(step)))
            if let applied = driver.appliedFrames[1] {
                XCTAssertEqual(applied, target)
                corrections += 1
            }
        }
        XCTAssertEqual(corrections, 3)
    }

    func testOutdatedOrInvalidSnapshotNeverDropsWindows() {
        let mgr = makeManager(MockWindowDriver())
        let a = window(1, pid: 10), b = window(2, pid: 20)
        mgr.reconcileWindows(scan([a, b]))
        mgr.reconcileWindows(scan([a], offset: -1))
        mgr.reconcileWindows(WindowScanResult(windows: [], isValid: false))
        XCTAssertEqual(Set(mgr.windows.keys), [1, 2])
    }

    func testLateTitleStillTriggersWindowRuleUnlessUserChoseOtherwise() {
        let mgr = makeManager(MockWindowDriver())
        let editor = window(1, pid: 10)
        var game = window(2, pid: 20, app: "Godot"), game2 = window(3, pid: 20, app: "Godot")
        mgr.reconcileWindows([editor, game, game2])
        XCTAssertEqual(mgr.windows[2]?.placement, .tiled)
        mgr.focusSpecificWindow(3)
        mgr.toggleFocusedFloating()
        mgr.toggleFocusedFloating()

        game.title = "Game (DEBUG)"
        game2.title = "Game (DEBUG)"
        mgr.reconcileWindows([editor, game, game2])
        XCTAssertEqual(mgr.windows[2]?.placement, .floating)
        XCTAssertEqual(mgr.windows[2]?.targetFrame.size, CGSize(width: 700, height: 500))
        XCTAssertEqual(mgr.windows[3]?.placement, .tiled)
        XCTAssertEqual(mgr.workspaces[1]?.dwindleTree?.contains(2), false)
    }

    func testSwitchingNativeTabsKeepsTheTileInPlace() {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)
        let windows = [window(1, pid: 10), window(2, pid: 20), window(3, pid: 30)]
        mgr.reconcileWindows(windows)
        let before = mgr.windows.mapValues(\.targetFrame)

        var newTab = window(99, pid: 10)
        newTab.currentFrame = before[1]!
        mgr.reconcileWindows([newTab, windows[1], windows[2]])
        XCTAssertNil(mgr.windows[1])
        XCTAssertEqual(mgr.windows[99]?.targetFrame, before[1])
        XCTAssertEqual(mgr.windows[2]?.targetFrame, before[2])
        XCTAssertEqual(mgr.windows[3]?.targetFrame, before[3])

        var oldTab = windows[0]
        oldTab.currentFrame = before[1]!
        mgr.reconcileWindows([oldTab, windows[1], windows[2]])
        XCTAssertEqual(mgr.windows.mapValues(\.targetFrame), before)
    }

    func testSwitchingMacOSSpaceKeepsLayoutAndWorkspaces() {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)
        let windows = [window(1, pid: 10), window(2, pid: 20), window(3, pid: 30)]
        mgr.reconcileWindows(windows)
        mgr.focusSpecificWindow(3)
        mgr.moveFocusedWindow(toWorkspace: 4, followFocus: false)
        let before = mgr.windows.mapValues(\.targetFrame)
        var becameEmpty = false
        mgr.onActiveWorkspaceBecameEmpty = { becameEmpty = true }

        mgr.reconcileWindows(scan([], otherSpace: [1, 2, 3]))
        XCTAssertFalse(becameEmpty, "Must not steal focus from a fullscreen app")
        XCTAssertNil(mgr.tickAnimations().activeWindowFrame)

        mgr.reconcileWindows(scan(windows, offset: 1))
        XCTAssertEqual(mgr.windows.mapValues(\.targetFrame), before)
        XCTAssertEqual(mgr.windows[3]?.workspaceId, 4)
        XCTAssertEqual(mgr.currentActiveWorkspaceId(), 1)
    }

    func testSizeReportForAnOutdatedFrameDoesNotSkewTheSplit() throws {
        let mgr = makeManager(MockWindowDriver())
        let a = window(1, pid: 10), b = window(2, pid: 20)
        mgr.reconcileWindows([a])
        let fullSize = try XCTUnwrap(mgr.windows[1]?.targetFrame)
        mgr.reconcileWindows([a, b])
        let before = mgr.windows.mapValues(\.targetFrame)
        mgr.handleObservedActualFrame(windowId: 1, requestedFrame: fullSize, actualFrame: fullSize)
        XCTAssertEqual(mgr.windows.mapValues(\.targetFrame), before)
    }

    func testNewTiledWindowOpensOnFocusedMonitor() {
        let mgr = makeManager(MockWindowDriver(), monitors: [
            MonitorDescriptor(id: 1, name: "Left", frame: CGRect(x: 0, y: 0, width: 1440, height: 900)),
            MonitorDescriptor(id: 2, name: "Right", frame: CGRect(x: 1440, y: 0, width: 1440, height: 900))
        ])
        let term = window(1, pid: 10)
        mgr.reconcileWindows([term])
        let onRight = CGRect(x: 1600, y: 100, width: 700, height: 500)
        mgr.reconcileWindows([
            term,
            window(2, pid: 20, frame: onRight),
            window(3, pid: 30, subrole: "AXDialog", frame: onRight)
        ])
        XCTAssertEqual(mgr.windows[2]?.workspaceId, 1)
        XCTAssertEqual(mgr.windows[3]?.workspaceId, 2, "Dialogs stay where their parent window is")
    }

    // MARK: - 8. Minimize Ghost-Border Prevention, WindowServer Z-Order & Hyprland MRU Focus Invariants

    func testMinimizeNeverLeavesStaleFocusBorderAndRefocusesMRU() {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)

        // 1. Single window on workspace: minimizing immediately clears activeWindowFrame and refuses stale AX focus echoes!
        let safari = window(100, pid: 50, app: "Safari", title: "Stats")
        driver.windows = [safari]
        mgr.reconcileWindows([safari])
        XCTAssertNotNil(mgr.tickAnimations().activeWindowFrame)

        var emptyFires = 0
        mgr.onActiveWorkspaceBecameEmpty = { emptyFires += 1 }

        driver.minimizedIds = [100]
        mgr.handleWindowMiniaturized(windowId: 100, pid: 50)
        XCTAssertTrue(mgr.windows[100]?.isMinimized ?? false)
        XCTAssertNil(mgr.focusedWindowId)
        XCTAssertNil(mgr.tickAnimations().activeWindowFrame, "Yellow focus border must disappear immediately on minimize")
        XCTAssertEqual(emptyFires, 1)

        // Companion AXFocusedWindowChanged & didActivateApplication echoes from Safari while 100 is still minimized
        // must NEVER resurrect `isMinimized = false` or put the yellow border back on screen!
        mgr.handleExternalWindowActivated(windowId: 100, pid: 50, source: .axFocusedWindowChanged)
        mgr.handleExternalWindowActivated(windowId: 100, pid: 50, source: .appActivation)
        XCTAssertTrue(mgr.windows[100]?.isMinimized ?? false)
        XCTAssertNil(mgr.focusedWindowId)
        XCTAssertNil(mgr.tickAnimations().activeWindowFrame, "Minimized window border must stay hidden despite AX focus echoes")

        // 2. Three tiled windows with MRU focus order 101 -> 103 -> 102: minimizing 102 must return focus to 103 (not 101),
        // and minimizing 103 must return focus to 101!
        driver.minimizedIds = []
        let w1 = window(101, pid: 10), w2 = window(102, pid: 20), w3 = window(103, pid: 30)
        driver.windows = [w1, w2, w3]
        mgr.reconcileWindows([w1, w2, w3])
        mgr.focusSpecificWindow(101)
        mgr.focusSpecificWindow(103)
        mgr.focusSpecificWindow(102)
        XCTAssertEqual(mgr.focusedWindowId, 102)

        driver.minimizedIds = [102]
        mgr.handleWindowMiniaturized(windowId: 102, pid: 20)
        XCTAssertEqual(mgr.focusedWindowId, 103, "MRU focus stack must refocus 103 (used right before 102)")
        XCTAssertEqual(driver.focusedWindowId, 103)
    }

    func testDeminiaturizeAndUnhideOnCurrentWorkspaceRetilesSiblingsWithoutOverlap() throws {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)

        let left = window(1, pid: 10, app: "Ghostty"), right = window(2, pid: 20, app: "Safari")
        driver.windows = [left, right]
        mgr.reconcileWindows([left, right])
        let initialHalfWidth = try XCTUnwrap(driver.appliedFrames[1]?.width)
        XCTAssertLessThan(initialHalfWidth, 800)

        // Minimize `right` while staying on Workspace 1 -> `left` expands to full workspace width
        mgr.handleWindowMiniaturized(windowId: 2, pid: 20)
        let fullWidth = try XCTUnwrap(driver.appliedFrames[1]?.width)
        XCTAssertGreaterThan(fullWidth, 1300)

        // Un-minimize `right` on ALREADY-VISIBLE Workspace 1 where `.windowDeminiaturized` arrives BEFORE `reconcileWindows`:
        // `left` MUST immediately shrink back to half width so `right` does not overlap on top of a full-screen `left`!
        mgr.handleExternalWindowActivated(windowId: 2, pid: 20, source: .windowDeminiaturized)
        let retiledLeft = try XCTUnwrap(driver.appliedFrames[1])
        let retiledRight = try XCTUnwrap(driver.appliedFrames[2])
        XCTAssertEqual(retiledLeft.width, initialHalfWidth, accuracy: 2.0, "Existing tile must shrink back when sibling un-minimizes on same workspace")
        XCTAssertFalse(retiledLeft.intersects(retiledRight))
        XCTAssertEqual(mgr.focusedWindowId, 2)
    }

    func testLiveWindowServerSceneBorderTruthAndZOrderOcclusion() {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)

        let tiled = window(10, pid: 100, app: "Ghostty", title: "Shell")
        let floatingSettings = window(20, pid: 200, app: "System Settings", title: "General")
        driver.windows = [tiled, floatingSettings]
        mgr.reconcileWindows([tiled, floatingSettings])
        mgr.focusSpecificWindow(10)

        // Case A: Ghostty (10) is raised IN FRONT OF floating System Settings (20), and Ghostty's character-cell grid
        // snapped its real WindowServer height 6pt shorter than targetFrame -> border hugs real pixels AND has ZERO fake occluders!
        let snappedGhosttyRect = CGRect(x: 10, y: 40, width: 1420, height: 844)
        let settingsRect = CGRect(x: 360, y: 160, width: 715, height: 600)
        driver.liveScene = LiveVisibleWindowScene(entries: [
            .init(windowId: 10, pid: 100, layer: 0, bounds: snappedGhosttyRect),
            .init(windowId: 20, pid: 200, layer: 0, bounds: settingsRect)
        ])
        let tickFront = mgr.tickAnimations(now: ProcessInfo.processInfo.systemUptime + 1.0)
        XCTAssertEqual(tickFront.activeWindowFrame, snappedGhosttyRect, "Stationary border must hug real WindowServer bounds")
        XCTAssertTrue(tickFront.activeOccluderFrames.isEmpty, "A floating window BEHIND the raised active tile must never punch a hole in its border")

        // Case B: An unmanaged system dialog (e.g. Problem Reporter wid=999) sits IN FRONT OF Ghostty -> clips Ghostty's border!
        let crashDialogRect = CGRect(x: 400, y: 120, width: 640, height: 480)
        driver.liveScene = LiveVisibleWindowScene(entries: [
            .init(windowId: 999, pid: 999, layer: 0, bounds: crashDialogRect),
            .init(windowId: 10, pid: 100, layer: 0, bounds: snappedGhosttyRect),
            .init(windowId: 20, pid: 200, layer: 0, bounds: settingsRect)
        ])
        let tickOccluded = mgr.tickAnimations(now: ProcessInfo.processInfo.systemUptime + 1.0)
        XCTAssertEqual(tickOccluded.activeOccluderFrames, [crashDialogRect])

        // Case C: Ghostty disappears from WindowServer on-screen list (frame 0 of minimize / close / orderOut) -> border drops immediately!
        driver.liveScene = LiveVisibleWindowScene(entries: [
            .init(windowId: 20, pid: 200, layer: 0, bounds: settingsRect)
        ])
        let tickGone = mgr.tickAnimations(now: ProcessInfo.processInfo.systemUptime + 1.0)
        XCTAssertNil(tickGone.activeWindowFrame, "Off-screen window in WindowServer must never have an active border drawn")
    }

    func testMouseTextSelectionDesktopFocusScratchpadHideAndPaletteFocusRestore() throws {
        let driver = MockWindowDriver()
        let mgr = makeManager(driver)

        let term = window(1, pid: 10, app: "Ghostty")
        driver.windows = [term]
        mgr.reconcileWindows([term])
        let tiledRect = try XCTUnwrap(mgr.windows[1]?.targetFrame)
        driver.liveDraggedFrames[1] = tiledRect

        // 1. Selecting text with the mouse (window did not move!) must NOT re-apply AX frames to tiled windows
        driver.appliedFrames = [:]
        mgr.setNativeMouseDragActive(true)
        mgr.setNativeMouseDragActive(false)
        XCTAssertTrue(driver.appliedFrames.isEmpty, "Plain mouse text selection must not trigger workspace relayout")

        // 2. Clicking Desktop (Finder activates with 0 windows) hides active border until focus returns (e.g. Launcher Escape)
        Thread.sleep(forTimeInterval: 0.22)
        mgr.handleApplicationActivatedWithNoWindow(pid: 777)
        XCTAssertTrue(mgr.isUnmanagedAppFrontmost)
        XCTAssertNil(mgr.tickAnimations().activeWindowFrame, "Desktop focus must hide active window border")

        driver.focusedWindowId = nil
        mgr.restoreKeyboardFocusToCurrentWindow()
        XCTAssertFalse(mgr.isUnmanagedAppFrontmost)
        XCTAssertEqual(driver.focusedWindowId, 1, "Closing Launcher/Menu with Escape must restore real keyboard focus to current window")
        XCTAssertNotNil(mgr.tickAnimations().activeWindowFrame)

        // 3. Moving the only window to scratchpad & hiding scratchpad over an empty workspace must clear `focusedWindowId`
        var emptyCalls = 0
        mgr.onActiveWorkspaceBecameEmpty = { emptyCalls += 1 }
        mgr.moveFocusedWindow(toWorkspace: WorkspaceManager.scratchpadWorkspaceId, followFocus: false)
        XCTAssertNil(mgr.focusedWindowId)
        XCTAssertEqual(emptyCalls, 1)

        mgr.toggleScratchpad() // show
        XCTAssertEqual(mgr.focusedWindowId, 1)
        mgr.toggleScratchpad() // hide over empty WS 1
        XCTAssertNil(mgr.focusedWindowId, "Hiding scratchpad over an empty workspace must clear focusedWindowId")
        XCTAssertEqual(emptyCalls, 2)
    }
}
