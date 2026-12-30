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
    var parkedPositions: [UInt32: CGPoint] = [:]
    var closedWindows: [UInt32] = []
    var focusedWindowId: UInt32?

    func isAccessibilityTrusted(prompt: Bool) -> Bool { true }
    func scanManageableWindows() -> [WindowMetadata] { windows }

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
        let journal = ParkedWindowJournal(journalURL: journalURL)
        let driver = MockWindowDriver()
        var cfg = HyperConfig.withOmarchyDefaults()
        cfg.animationsEnabled = false

        let manager = WorkspaceManager(config: cfg, driver: driver, parkedJournal: journal)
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

        // Verify GPU buffer alignment & stride match Metal float4 alignment rules (80 bytes, 16-byte aligned)
        XCTAssertEqual(MemoryLayout<BorderInstanceGPU>.stride, 80)
        XCTAssertEqual(MemoryLayout<BorderInstanceGPU>.alignment, 16)
        XCTAssertTrue(HyperMacShaders.borderMSL.contains("vertex VertexOut borderVertex"))
        XCTAssertTrue(HyperMacShaders.borderMSL.contains("fragment float4 borderFragment"))

        // When running outside headless sandbox with IOKit GPU access, verify live Metal pipeline compilation
        if MTLCreateSystemDefaultDevice() != nil {
            XCTAssertNotNil(MetalBorderRenderer(), "Metal SDF squircle border shader must compile cleanly on MTLDevice")
        }
    }

    func testUnifiedThemeHooksAndProceduralWallpaper() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Test non-destructive Cursor settings.json update
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let initialJSON = """
        {
          "editor.fontSize": 14,
          "vim.useSystemClipboard": true,
          "workbench.colorTheme": "Old Theme"
        }
        """
        try initialJSON.write(to: settingsURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(UnifiedThemeManager.safelyUpdateJSONThemeKey(at: settingsURL, themeName: "Catppuccin Mocha"))

        let updatedData = try Data(contentsOf: settingsURL)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: updatedData) as? [String: Any])
        XCTAssertEqual(parsed["editor.fontSize"] as? Int, 14)
        XCTAssertEqual(parsed["vim.useSystemClipboard"] as? Bool, true)
        XCTAssertEqual(parsed["workbench.colorTheme"] as? String, "Catppuccin Mocha")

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
}
