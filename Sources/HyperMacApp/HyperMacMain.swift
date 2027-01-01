import Foundation
import AppKit
import HyperMacLang
import HyperMacCore
import HyperMacMetal
import HyperMacUI

/// Invisible 1×1 keyable sink window that absorbs macOS keyboard focus whenever the active workspace is empty,
/// preventing parked windows on other workspaces from receiving accidental typing or Cmd+W keystrokes.
private final class EmptyWorkspaceKeySinkPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.alphaValue = 0.0
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.level = .normal
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        self.isReleasedWhenClosed = false
    }

    override func keyDown(with event: NSEvent) {
        // Swallow stray non-chord keystrokes silently on an empty workspace without system alert beep
    }
}

public final class AppCoordinator: NSObject, NSApplicationDelegate {
    private var config: HyperConfig = .withOmarchyDefaults()
    private let axService = LiveAXWindowService()
    private lazy var workspaceManager = WorkspaceManager(config: config, driver: axService)
    private lazy var inputTap = InputEventTap(config: config)
    private let metalCoordinator = MetalOverlayCoordinator()
    private let themeManager = UnifiedThemeManager(initialTheme: .tokyoNight)
    private lazy var topBarController = OmarchyTopBarController(themeManager: themeManager)
    private lazy var paletteController = OmarchyPaletteController(themeManager: themeManager)
    private lazy var toastController = ToastHUDController(themeManager: themeManager)
    private lazy var onboardingController = AccessibilityOnboardingController(themeManager: themeManager)
    private lazy var emptyWorkspaceKeySink = EmptyWorkspaceKeySinkPanel()
    private let chromeAutohide = SystemChromeAutohideManager()
    private var configWatcher: ConfigWatcher?
    private var ipcServer: UnixSocketServer?
    private var fastWindowListWatchTimer: DispatchSourceTimer?
    private var periodicWindowScanTimer: Timer?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?
    private var didCleanShutdown = false
    private var didRunExecOnce = false
    /// Incremented on every external focus change; invalidates a postponed workspace switch.
    private var activationToken = 0
    private var heldActivationPid: Int32?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("HyperMac Window Compositor")
        NSApp.setActivationPolicy(.accessory)
        installSignalHandlers()

        // 1. Bootstrap & parse ~/.config/hypermac/hypermac.conf
        try? HyprlangParser.ensureDefaultConfigExists()
        loadConfiguration(isInitialBoot: true)

        // Pre-warm installed application index so first Opt+Space open has all apps cached immediately
        paletteController.refreshInstalledAppsAsync()

        // Populate connected monitor descriptors early so `hypermacctl monitors / workspaces` works even pre-Accessibility
        workspaceManager.updateMonitors(collectMonitorDescriptors())

        // 2. Start Unix domain socket IPC immediately so `hypermacctl` always responds
        let server = UnixSocketServer { [weak self] request in
            guard let self else {
                return IPCResponse(ok: false, message: "Coordinator unavailable")
            }
            return self.handleIPC(request)
        }
        server.start()
        self.ipcServer = server

        // 3. Verify Accessibility permission (zero Screen Recording needed), then activate engine
        onboardingController.presentUntilTrusted(
            checkTrusted: { [weak self] in
                self?.axService.isAccessibilityTrusted(prompt: false) ?? false
            },
            promptTrust: { [weak self] in
                _ = self?.axService.isAccessibilityTrusted(prompt: true)
            },
            onGranted: { [weak self] in
                self?.activateCompositorEngine()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationWillTerminate(_ notification: Notification) {
        performCleanShutdown()
    }

    private func activateCompositorEngine() {
        workspaceManager.recoverStaleParkedWindowsIfNeeded(liveService: axService)
        chromeAutohide.activateAutoHideIfEnabled(config.bar.autoHideSystemChrome)

        // Wire workspace state updates -> Top Bar + demand-driven Metal border redraw
        workspaceManager.onStateChanged = { [weak self] in
            guard let self else { return }
            self.topBarController.updateWorkspaceState(from: self.workspaceManager)
            self.metalCoordinator.requestRender()
        }
        workspaceManager.onActiveWorkspaceBecameEmpty = { [weak self] in
            // Take genuine key focus onto HyperMac's invisible 1x1 sink window when the current workspace becomes empty
            // so parked windows on other workspaces cannot receive accidental Cmd+W keystrokes or resurrect minimized borders!
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.emptyWorkspaceKeySink.makeKeyAndOrderFront(nil)
        }
        workspaceManager.onRequestImmediateRescan = { [weak self] in
            guard let self else { return }
            self.axService.requestAsyncScan(debounceMs: 10) { [weak self] snapshot in
                self?.workspaceManager.reconcileWindows(snapshot)
            }
        }

        // Wire Top Bar interactions
        topBarController.onSelectWorkspace = { [weak self] ws in
            self?.workspaceManager.switchWorkspace(to: ws)
        }
        topBarController.onCycleLayout = { [weak self] in
            self?.workspaceManager.dispatch(.cycleLayout)
        }
        topBarController.onCycleTheme = { [weak self] in
            self?.cycleNextOmarchyTheme()
        }
        topBarController.onOpenOmarchyMenu = { [weak self] in
            self?.presentOmarchyMenu()
        }

        // Wire Launcher focus jump, Escape/dismiss focus restore, & smart new-window spawning on the current workspace
        paletteController.onFocusWindow = { [weak self] wid in
            self?.workspaceManager.focusSpecificWindow(wid)
        }
        paletteController.onLaunchOrSpawnApp = { [weak self] appURL in
            self?.launchOrSpawnNewWindow(at: appURL)
        }
        paletteController.onDismissWithoutFocusChange = { [weak self] in
            self?.workspaceManager.restoreKeyboardFocusToCurrentWindow()
        }

        // Wire off-main-thread AX window scans so slow/beachballing apps never block typing or UI
        axService.onWindowsChanged = { [weak self] in
            guard let self else { return }
            self.metalCoordinator.requestRender()
            self.axService.requestAsyncScan(debounceMs: 25) { [weak self] snapshot in
                self?.workspaceManager.reconcileWindows(snapshot)
            }
        }
        axService.onExternalWindowFocused = { [weak self] wid, pid, source in
            self?.handleExternalFocus(windowId: wid, pid: pid, source: source)
        }
        axService.onWindowMiniaturized = { [weak self] wid, pid in
            self?.workspaceManager.handleWindowMiniaturized(windowId: wid, pid: pid)
        }
        axService.onWindowDestroyed = { [weak self] wid, pid in
            self?.workspaceManager.handleWindowDestroyed(windowId: wid, pid: pid)
        }
        axService.onApplicationActivatedWithNoWindow = { [weak self] pid in
            self?.workspaceManager.handleApplicationActivatedWithNoWindow(pid: pid)
        }
        axService.onActualFrameCommitted = { [weak self] wid, requestedRect, actualRect in
            self?.workspaceManager.handleObservedActualFrame(windowId: wid, requestedFrame: requestedRect, actualFrame: actualRect)
        }
        workspaceManager.onExternalFocusSuppressed = { [weak self] remaining in
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining + 0.05) {
                guard let self,
                      let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      pid != ProcessInfo.processInfo.processIdentifier,
                      let wid = self.axService.focusedWindowId(for: pid) else { return }
                self.workspaceManager.syncFocus(toFrontmostWindow: wid)
            }
        }
        workspaceManager.onNewWindowsAdopted = { [weak self] in
            // Apps often restore their own window frame or title right after opening: check again once that is done
            for delay in [0.35, 1.0, 2.2] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.axService.onWindowsChanged?() }
            }
        }
        axService.startObservingWorkspaceNotifications()

        // Wire demand-driven Metal border overlay in lockstep with WorkspaceManager's bezier & native-drag tick
        metalCoordinator.frameProvider = { [weak self] now in
            guard let self else {
                return (nil, false, [], [], [], OmarchyTheme.tokyoNight.background, .withOmarchyDefaults(), false)
            }
            let frames = self.workspaceManager.tickAnimations(now: now)
            return (
                activeFrame: frames.activeWindowFrame,
                activeIsFloating: frames.activeIsFloating,
                inactiveFrames: frames.inactiveTiledFrames,
                floatingOccluders: frames.floatingOccluderFrames,
                activeOccluders: frames.activeOccluderFrames,
                themeBackground: self.themeManager.currentTheme.background,
                config: self.config,
                isAnimating: self.workspaceManager.animator.hasActiveAnimations || self.workspaceManager.isTrackingNativeMouseDrag
            )
        }

        // Sync connected displays, bars, and Metal overlays
        refreshConnectedMonitors()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshConnectedMonitors()
        }

        // Wire dedicated real-time CGEventTap thread
        inputTap.onActionDispatched = { [weak self] action in
            self?.executeAction(action)
        }
        inputTap.onMouseHoverQuartz = { [weak self] pt in
            self?.workspaceManager.handleMouseHover(at: pt)
        }
        inputTap.onMouseDragBegan = { [weak self] dragAction, pt in
            self?.workspaceManager.beginMouseDrag(action: dragAction, at: pt)
        }
        inputTap.onMouseDragMoved = { [weak self] pt in
            self?.workspaceManager.updateMouseDrag(at: pt)
        }
        inputTap.onMouseDragEnded = { [weak self] in
            self?.workspaceManager.endMouseDrag()
        }
        inputTap.onTopScreenEdgeHoverChanged = { [weak self] hoveringTop in
            self?.topBarController.setYieldingToNativeMenuBar(hoveringTop)
        }
        inputTap.onNativeMouseDragStateChanged = { [weak self] dragging in
            self?.workspaceManager.setNativeMouseDragActive(dragging)
        }
        if !inputTap.start() {
            toastController.showToast(
                title: "Event Tap Warning",
                message: "Could not attach CGEventTap. Re-toggle HyperMac in System Settings → Accessibility.",
                isError: true
            )
        }

        // Start FSEvents live hot-reload on ~/.config/hypermac/hypermac.conf
        let watcher = ConfigWatcher { [weak self] _ in
            DispatchQueue.main.async {
                self?.loadConfiguration(isInitialBoot: false)
            }
        }
        watcher.start()
        self.configWatcher = watcher

        // Initial async window scan & lightweight background safety reconciliation every 5.0s
        axService.requestAsyncScan(debounceMs: 0) { [weak self] snapshot in
            guard let self else { return }
            self.workspaceManager.reconcileWindows(snapshot)
            self.topBarController.updateWorkspaceState(from: self.workspaceManager)
            self.metalCoordinator.requestRender()
        }

        // Ultra-lightweight 350ms WindowServer layer-0 ID watcher (~50µs, zero AX IPC unless window count/IDs change)
        // so background-opened windows (e.g. Claude running `open screenshot.png` in Preview) dock immediately without clicking!
        let fastTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        fastTimer.schedule(deadline: .now() + .milliseconds(350), repeating: .milliseconds(350))
        fastTimer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.axService.hasLayer0WindowSetChanged() {
                DispatchQueue.main.async { [weak self] in
                    self?.metalCoordinator.requestRender()
                }
                self.axService.requestAsyncScan(debounceMs: 15) { [weak self] snapshot in
                    self?.workspaceManager.reconcileWindows(snapshot)
                }
            }
        }
        fastTimer.resume()
        self.fastWindowListWatchTimer = fastTimer

        periodicWindowScanTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.axService.requestAsyncScan(debounceMs: 0) { [weak self] snapshot in
                self?.workspaceManager.reconcileWindows(snapshot)
            }
        }

        if !didRunExecOnce {
            didRunExecOnce = true
            for cmd in config.execOnce {
                TerminalResolver.execShellCommand(cmd)
            }
        }

        let conflicts = ToastHUDController.detectEnvironmentConflicts()
        if !conflicts.isEmpty {
            toastController.showToast(
                title: "Window Manager Coexistence",
                message: conflicts.joined(separator: " • ") + ". Consider pausing them to avoid tiling conflicts.",
                isError: false,
                duration: 5.0
            )
        }
    }

    /// `open file.png` in a terminal activates the app before its new window exists, while its focused window is still an
    /// old one on another workspace. Following that activation at once would drag the user (and the new window) there.
    /// Activations the user clearly made themselves (Cmd+Tab, Dock click) are followed immediately.
    private func handleExternalFocus(windowId: UInt32, pid: Int32, source: ExternalFocusSource) {
        // Companion event of an activation that is still being held back
        if source == .axFocusedWindowChanged, pid == heldActivationPid,
           workspaceManager.activationWouldSwitchWorkspace(windowId: windowId) {
            return
        }
        activationToken += 1
        heldActivationPid = nil
        guard source == .appActivation,
              workspaceManager.activationWouldSwitchWorkspace(windowId: windowId),
              !Self.userJustSwitchedApps() else {
            workspaceManager.handleExternalWindowActivated(windowId: windowId, pid: pid, source: source)
            return
        }

        let token = activationToken
        heldActivationPid = pid
        let workspaceBefore = workspaceManager.currentActiveWorkspaceId()
        axService.onWindowsChanged?()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            guard let self, self.activationToken == token else { return }
            self.heldActivationPid = nil
            guard self.workspaceManager.currentActiveWorkspaceId() == workspaceBefore,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            let current = self.axService.focusedWindowId(for: pid) ?? windowId
            self.workspaceManager.handleExternalWindowActivated(windowId: current, pid: pid, source: source)
        }
    }

    private static func userJustSwitchedApps() -> Bool {
        [CGEventType.leftMouseDown, .leftMouseUp, .flagsChanged].contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < 0.6
        }
    }

    private func collectMonitorDescriptors() -> [MonitorDescriptor] {
        let primaryH = ScreenCoordinateConverter.primaryDisplayHeight()
        var descriptors: [MonitorDescriptor] = []

        for (index, screen) in NSScreen.screens.enumerated() {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let qFrame = ScreenCoordinateConverter.appKitToQuartz(screen.frame, primaryHeight: primaryH)
            let topInset = screen.safeAreaInsets.top
            descriptors.append(MonitorDescriptor(
                id: num.uint32Value,
                name: screen.localizedName.isEmpty ? "Display-\(index + 1)" : screen.localizedName,
                frame: qFrame,
                hasNotch: topInset > 0,
                notchSafeTopInset: topInset
            ))
        }
        return descriptors
    }

    private func refreshConnectedMonitors() {
        let descriptors = collectMonitorDescriptors()
        workspaceManager.updateMonitors(descriptors)
        inputTap.updateMonitors(descriptors)
        topBarController.syncScreens(config: config)
        topBarController.updateWorkspaceState(from: workspaceManager)
        metalCoordinator.rebuildDisplayOverlays()
    }

    // MARK: - Config Hot-Reload & Action Execution

    private func loadConfiguration(isInitialBoot: Bool) {
        let parser = HyprlangParser()
        let result = parser.parseFile(at: HyprlangParser.defaultConfigURL())
        self.config = result.config

        if let theme = OmarchyTheme.named(config.theme.activeThemeId) {
            if !config.general.hasCustomActiveBorder {
                config.general.activeBorder = theme.activeBorder
            }
            if !config.general.hasCustomInactiveBorder {
                config.general.inactiveBorder = theme.inactiveBorder
            }
            themeManager.applyTheme(theme, syncConfig: config.theme, applyToSystem: true)
        }

        inputTap.updateBindings(from: config)
        if !isInitialBoot {
            chromeAutohide.activateAutoHideIfEnabled(config.bar.autoHideSystemChrome)
            workspaceManager.applyConfig(config)
            topBarController.syncScreens(config: config)
            topBarController.updateWorkspaceState(from: workspaceManager)
            metalCoordinator.requestRender()
        }

        if !result.diagnostics.isEmpty {
            let preview = result.diagnostics.prefix(2).map(\.formatted).joined(separator: "\n")
            toastController.showToast(
                title: "hypermac.conf Syntax Warning",
                message: preview,
                isError: true,
                duration: 5.0
            )
        } else if !isInitialBoot {
            toastController.showToast(
                title: "Config Reloaded",
                message: "Applied ~/.config/hypermac/hypermac.conf",
                isError: false,
                duration: 2.0
            )
        }
    }

    public func executeAction(_ action: DispatchAction) {
        switch action {
        case .terminal:
            paletteController.dismissAll()
            let trimmed = config.preferredTerminal.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.lowercased() == "auto" || trimmed.lowercased() == "$terminal" {
                launchOrSpawnNewWindow(at: TerminalResolver.detectDefaultTerminalAppURL())
            } else if trimmed.hasSuffix(".app"), FileManager.default.fileExists(atPath: trimmed) {
                launchOrSpawnNewWindow(at: URL(fileURLWithPath: trimmed))
            } else {
                TerminalResolver.launchTerminal(preferredSpec: trimmed)
            }
        case .finder:
            paletteController.dismissAll()
            if let finderRun = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
                workspaceManager.prepareForNewWindowSpawn(pid: finderRun.processIdentifier)
            }
            TerminalResolver.openFinderWindow()
        case .exec(let cmd):
            paletteController.dismissAll()
            TerminalResolver.execShellCommand(cmd)
        case .launcher:
            paletteController.toggleLauncher(openClients: workspaceManager.clientDTOs())
        case .omarchyMenu:
            presentOmarchyMenu()
        case .setTheme(let name):
            applyNamedOmarchyTheme(name)
        case .cycleTheme:
            cycleNextOmarchyTheme()
        case .reloadConfig:
            loadConfiguration(isInitialBoot: false)
        case .quit:
            NSApp.terminate(nil)
        default:
            workspaceManager.dispatch(action)
        }
    }

    private func persistConfigSetting(section: String, key: String, value: String) {
        if ConfigFileUpdater.updateSectionKey(section: section, key: key, value: value) {
            configWatcher?.recordSelfWrite()
        }
    }

    /// Launches an app if not yet running, OR spawns a brand-new window inside the existing running process
    /// right onto the current workspace (without yanking focus back to another workspace!).
    private func launchOrSpawnNewWindow(at appURL: URL) {
        if appURL.lastPathComponent.lowercased() == "finder.app" {
            if let finderRun = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
                workspaceManager.prepareForNewWindowSpawn(pid: finderRun.processIdentifier)
            }
            TerminalResolver.openFinderWindow()
            return
        }

        let targetBundleId = Bundle(url: appURL)?.bundleIdentifier
        let stdPath = appURL.standardizedFileURL.path
        let running = NSWorkspace.shared.runningApplications.first { app in
            guard !app.isTerminated else { return false }
            if let bid = targetBundleId, !bid.isEmpty, app.bundleIdentifier == bid {
                return true
            }
            return app.bundleURL?.standardizedFileURL.path == stdPath
        }

        if let running {
            let pid = running.processIdentifier
            workspaceManager.prepareForNewWindowSpawn(pid: pid)
            running.activate()
            axService.triggerNewWindowMenuAction(for: pid)
            // Trigger an immediate follow-up async scan so the newly spawned window tiles onto the current workspace promptly
            axService.requestAsyncScan(debounceMs: 90) { [weak self] snapshot in
                self?.workspaceManager.reconcileWindows(snapshot)
            }
            return
        }

        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: cfg, completionHandler: nil)
    }

    private func applyNamedOmarchyTheme(_ query: String) {
        guard let theme = OmarchyTheme.named(query) else {
            toastController.showToast(title: "Unknown Theme", message: "No Omarchy theme matching '\(query)'", isError: true)
            return
        }
        config.theme.activeThemeId = theme.id
        if !config.general.hasCustomActiveBorder {
            config.general.activeBorder = theme.activeBorder
        }
        if !config.general.hasCustomInactiveBorder {
            config.general.inactiveBorder = theme.inactiveBorder
        }
        themeManager.applyTheme(theme, syncConfig: config.theme, applyToSystem: true)
        workspaceManager.applyConfig(config)
        metalCoordinator.requestRender()
        persistConfigSetting(section: "theme", key: "name", value: theme.id)
        toastController.showToast(
            title: "Theme → \(theme.displayName)",
            message: "Updated bar, Metal borders, wallpaper & app hooks",
            isError: false,
            duration: 2.2
        )
    }

    private func cycleNextOmarchyTheme() {
        let next = themeManager.cycleNextTheme(syncConfig: config.theme, applyToSystem: true)
        config.theme.activeThemeId = next.id
        if !config.general.hasCustomActiveBorder {
            config.general.activeBorder = next.activeBorder
        }
        if !config.general.hasCustomInactiveBorder {
            config.general.inactiveBorder = next.inactiveBorder
        }
        workspaceManager.applyConfig(config)
        metalCoordinator.requestRender()
        persistConfigSetting(section: "theme", key: "name", value: next.id)
        toastController.showToast(
            title: "Theme → \(next.displayName)",
            message: "Updated bar, Metal borders, wallpaper & app hooks",
            isError: false,
            duration: 2.2
        )
    }

    private func presentOmarchyMenu() {
        let themeChildren = OmarchyTheme.allThemes.map { t in
            OmarchyMenuItem(
                icon: t.id == themeManager.currentTheme.id ? "●" : "○",
                title: t.displayName,
                detail: t.id,
                action: { [weak self] in self?.applyNamedOmarchyTheme(t.id) }
            )
        }

        let styleChildren = [
            OmarchyMenuItem(
                icon: "⌜",
                title: "Toggle 90° Square Omarchy Corners",
                detail: config.decoration.squareCorners ? "90° Square → Rounded" : "Rounded → 90° Square",
                action: { [weak self] in
                    guard let self else { return }
                    self.config.decoration.squareCorners.toggle()
                    let newRounding = self.config.decoration.squareCorners ? 0.0 : self.config.decoration.nativeWindowRounding
                    self.config.decoration.rounding = newRounding
                    self.persistConfigSetting(section: "decoration", key: "square_corners", value: self.config.decoration.squareCorners ? "true" : "false")
                    self.persistConfigSetting(section: "decoration", key: "rounding", value: String(format: "%.1f", newRounding))
                    self.workspaceManager.applyConfig(self.config)
                }
            ),
            OmarchyMenuItem(
                icon: "▬",
                title: "Toggle Top Bar Style",
                detail: config.bar.floatingPills ? "Floating → Edge" : "Edge → Floating",
                action: { [weak self] in
                    guard let self else { return }
                    self.config.bar.floatingPills.toggle()
                    self.persistConfigSetting(section: "bar", key: "floating_pills", value: self.config.bar.floatingPills ? "true" : "false")
                    self.topBarController.syncScreens(config: self.config)
                }
            ),
            OmarchyMenuItem(
                icon: "▢",
                title: "Toggle Inactive Window Borders",
                detail: config.general.showInactiveBorder ? "ON → OFF" : "OFF → ON",
                action: { [weak self] in
                    guard let self else { return }
                    self.config.general.showInactiveBorder.toggle()
                    self.persistConfigSetting(section: "general", key: "show_inactive_border", value: self.config.general.showInactiveBorder ? "true" : "false")
                    self.workspaceManager.applyConfig(self.config)
                }
            ),
            OmarchyMenuItem(
                icon: "◐",
                title: "Toggle Dim Inactive Windows",
                detail: config.decoration.dimInactive ? "ON → OFF" : "OFF → ON",
                action: { [weak self] in
                    guard let self else { return }
                    self.config.decoration.dimInactive.toggle()
                    self.persistConfigSetting(section: "decoration", key: "dim_inactive", value: self.config.decoration.dimInactive ? "true" : "false")
                    self.workspaceManager.applyConfig(self.config)
                }
            )
        ]

        let layoutChildren = [
            OmarchyMenuItem(
                icon: "🌀",
                title: "Dwindle (Fibonacci Spiral — Current Workspace)",
                action: { [weak self] in
                    self?.workspaceManager.setActiveWorkspaceLayout(.dwindle)
                }
            ),
            OmarchyMenuItem(
                icon: "◫",
                title: "Master-Stack (Current Workspace)",
                action: { [weak self] in
                    self?.workspaceManager.setActiveWorkspaceLayout(.master)
                }
            ),
            OmarchyMenuItem(
                icon: "⛶",
                title: "Toggle Monocle (Opt+F)",
                action: { [weak self] in self?.workspaceManager.toggleMonocle(fullBleed: false) }
            ),
            OmarchyMenuItem(
                icon: "↺",
                title: "Rescue All Windows to Current Workspace",
                action: { [weak self] in self?.workspaceManager.rescueAllParkedWindows() }
            )
        ]

        let configChildren = [
            OmarchyMenuItem(
                icon: "↻",
                title: "Reload hypermac.conf",
                detail: "Opt+Shift+R",
                action: { [weak self] in self?.loadConfiguration(isInitialBoot: false) }
            ),
            OmarchyMenuItem(
                icon: "✎",
                title: "Edit hypermac.conf",
                action: {
                    let path = HyprlangParser.defaultConfigURL().path
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
            )
        ]

        let loginEnabled = LoginItemManager.isEnabled()
        let systemChildren = [
            OmarchyMenuItem(
                icon: "🚀",
                title: "Start HyperMac at Login",
                detail: loginEnabled ? "ON → OFF" : "OFF → ON",
                action: { [weak self] in
                    let next = !LoginItemManager.isEnabled()
                    LoginItemManager.setEnabled(next)
                    self?.toastController.showToast(
                        title: next ? "Start at Login Enabled" : "Start at Login Disabled",
                        message: next
                            ? "HyperMac will launch automatically when you log into macOS."
                            : "Removed ~/Library/LaunchAgents/com.hypermac.app.plist",
                        isError: false,
                        duration: 2.8
                    )
                }
            ),
            OmarchyMenuItem(
                icon: "🔒",
                title: "Lock Screen",
                action: { TerminalResolver.lockScreenImmediately() }
            ),
            OmarchyMenuItem(
                icon: "🌙",
                title: "Sleep Display",
                action: { TerminalResolver.execShellCommand("pmset displaysleepnow") }
            ),
            OmarchyMenuItem(
                icon: "⏻",
                title: "Quit HyperMac (Restore Windows & Menu Bar)",
                action: { NSApp.terminate(nil) }
            )
        ]

        let root = [
            OmarchyMenuItem(icon: "📁", title: "Open Finder (Files)", detail: "Opt+N", action: { [weak self] in self?.executeAction(.finder) }),
            OmarchyMenuItem(icon: "🎨", title: "Theme", detail: themeManager.currentTheme.displayName, children: themeChildren),
            OmarchyMenuItem(icon: "✨", title: "Style & Decorations", children: styleChildren),
            OmarchyMenuItem(icon: "⊞", title: "Tiling Layout", detail: config.general.layout.rawValue, children: layoutChildren),
            OmarchyMenuItem(icon: "⚙", title: "Configuration", children: configChildren),
            OmarchyMenuItem(icon: "", title: "System", children: systemChildren)
        ]

        paletteController.toggleOmarchyMenu(rootItems: root)
    }

    // MARK: - `hypermacctl` IPC Handler

    private func handleIPC(_ req: IPCRequest) -> IPCResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        switch req.command {
        case .version:
            let payload = req.jsonOutput ? "{\"version\":\"\(IPCSocketConfig.versionString)\"}" : nil
            return IPCResponse(ok: true, message: IPCSocketConfig.versionString, jsonPayload: payload)

        case .monitors:
            let list = workspaceManager.monitorDTOs()
            let json = (try? encoder.encode(list)).flatMap { String(data: $0, encoding: .utf8) }
            let human = list.isEmpty
                ? "No monitors initialized yet"
                : list.map { m in
                    "Monitor \(m.name) (ID \(m.id)): \(Int(m.width))x\(Int(m.height)) @ \(Int(m.x)),\(Int(m.y)) | active workspace: \(m.activeWorkspaceId) | focused: \(m.focused) | notch: \(m.hasNotch)"
                }.joined(separator: "\n")
            return IPCResponse(ok: true, message: human, jsonPayload: req.jsonOutput ? json : nil)

        case .workspaces:
            let list = workspaceManager.workspaceDTOs()
            let json = (try? encoder.encode(list)).flatMap { String(data: $0, encoding: .utf8) }
            let human = list.map { w in
                "workspace ID \(w.id) on monitor \(w.monitorId): windows=\(w.windowCount) layout=\(w.layout) monocle=\(w.hasMonocle)"
            }.joined(separator: "\n")
            return IPCResponse(ok: true, message: human, jsonPayload: req.jsonOutput ? json : nil)

        case .activeWindow:
            let active = workspaceManager.focusedClientDTO()
            let json = (try? encoder.encode(active)).flatMap { String(data: $0, encoding: .utf8) }
            if let a = active {
                let human = "Window \(a.windowId) -> \(a.appName): \"\(a.title)\" (ws \(a.workspaceId), [\(Int(a.x)),\(Int(a.y)) \(Int(a.width))x\(Int(a.height))])"
                return IPCResponse(ok: true, message: human, jsonPayload: req.jsonOutput ? json : nil)
            }
            return IPCResponse(ok: true, message: "Invalid / no active window", jsonPayload: req.jsonOutput ? "null" : nil)

        case .clients:
            let list = workspaceManager.clientDTOs()
            let json = (try? encoder.encode(list)).flatMap { String(data: $0, encoding: .utf8) }
            let human = list.isEmpty
                ? "No managed windows"
                : list.map { c in
                    "Window \(c.windowId) [ws \(c.workspaceId)] \(c.appName) (\(c.bundleId)) \"\(c.title)\" float=\(c.floating) sideDock=\(c.sideDocked) focused=\(c.focused)"
                }.joined(separator: "\n")
            return IPCResponse(ok: true, message: human, jsonPayload: req.jsonOutput ? json : nil)

        case .themes:
            let activeId = themeManager.currentTheme.id
            let names = OmarchyTheme.allThemes.map { t in
                (t.id == activeId ? "* " : "  ") + "\(t.id) (\(t.displayName))"
            }.joined(separator: "\n")
            let ids = OmarchyTheme.allThemes.map(\.id)
            let json = (try? encoder.encode(ids)).flatMap { String(data: $0, encoding: .utf8) }
            return IPCResponse(ok: true, message: names, jsonPayload: req.jsonOutput ? json : nil)

        case .setTheme(let arg):
            if arg.isEmpty || arg.lowercased() == "next" || arg.lowercased() == "cycle" {
                cycleNextOmarchyTheme()
                return IPCResponse(ok: true, message: "ok (theme: \(themeManager.currentTheme.id))")
            }
            guard let matched = OmarchyTheme.named(arg) else {
                return IPCResponse(ok: false, message: "Unknown theme '\(arg)'")
            }
            applyNamedOmarchyTheme(matched.id)
            return IPCResponse(ok: true, message: "ok (theme: \(matched.id))")

        case .dispatch(let dispatcher, let argument):
            guard let action = DispatchAction.parse(dispatcher: dispatcher, argument: argument) else {
                return IPCResponse(ok: false, message: "Unknown dispatcher '\(dispatcher)' or invalid argument '\(argument)'")
            }
            executeAction(action)
            return IPCResponse(ok: true, message: "ok")

        case .keyword(let directive):
            if let diag = HyprlangParser.applyKeyword(directive, to: &config) {
                return IPCResponse(ok: false, message: diag.message)
            }
            inputTap.updateBindings(from: config)
            workspaceManager.applyConfig(config)
            topBarController.syncScreens(config: config)
            metalCoordinator.requestRender()
            return IPCResponse(ok: true, message: "ok")

        case .reload:
            loadConfiguration(isInitialBoot: false)
            return IPCResponse(ok: true, message: "ok")
        }
    }

    // MARK: - Shutdown & Signal Safety

    private func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { [weak self] in
            self?.performCleanShutdown()
            exit(0)
        }
        intSrc.resume()
        self.sigIntSource = intSrc

        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { [weak self] in
            self?.performCleanShutdown()
            exit(0)
        }
        termSrc.resume()
        self.sigTermSource = termSrc
    }

    private func performCleanShutdown() {
        guard !didCleanShutdown else { return }
        didCleanShutdown = true

        fastWindowListWatchTimer?.cancel()
        fastWindowListWatchTimer = nil
        periodicWindowScanTimer?.invalidate()
        configWatcher?.stop()
        inputTap.stop()
        ipcServer?.stop()
        metalCoordinator.stop()
        topBarController.hideAll()
        paletteController.dismissAll()
        emptyWorkspaceKeySink.orderOut(nil)

        workspaceManager.restoreAllParkedWindowsOnExit(liveService: axService)
        chromeAutohide.restoreOriginalSettings()
    }
}

@main
enum HyperMacMain {
    static func main() {
        let app = NSApplication.shared
        let coordinator = AppCoordinator()
        app.delegate = coordinator
        app.run()
    }
}
