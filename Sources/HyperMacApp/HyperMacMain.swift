import Foundation
import AppKit
import HyperMacLang
import HyperMacCore
import HyperMacMetal
import HyperMacUI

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
    private let chromeAutohide = SystemChromeAutohideManager()
    private var configWatcher: ConfigWatcher?
    private var ipcServer: UnixSocketServer?
    private var periodicWindowScanTimer: Timer?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?
    private var didCleanShutdown = false
    private var didRunExecOnce = false

    public func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("HyperMac Window Compositor")
        NSApp.setActivationPolicy(.accessory)
        installSignalHandlers()

        // 1. Bootstrap & parse ~/.config/hypermac/hypermac.conf
        try? HyprlangParser.ensureDefaultConfigExists()
        loadConfiguration(isInitialBoot: true)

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
        // Recover any leftover parked windows from a previous crash before taking over
        workspaceManager.recoverStaleParkedWindowsIfNeeded(liveService: axService)

        // Auto-hide macOS Menu Bar & Dock if configured
        chromeAutohide.activateAutoHideIfEnabled(config.bar.autoHideSystemChrome)

        // Wire workspace callbacks
        workspaceManager.onStateChanged = { [weak self] in
            guard let self else { return }
            self.topBarController.updateWorkspaceState(from: self.workspaceManager)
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

        // Wire Launcher focus jump
        paletteController.onFocusWindow = { [weak self] wid in
            self?.workspaceManager.focusSpecificWindow(wid)
        }

        // Wire AX window observer notifications
        axService.onWindowsChanged = { [weak self] in
            guard let self else { return }
            self.workspaceManager.reconcileWindows(self.axService.scanManageableWindows())
        }
        axService.onExternalWindowFocused = { [weak self] wid, pid in
            self?.workspaceManager.handleExternalWindowActivated(windowId: wid, pid: pid)
        }
        axService.startObservingWorkspaceNotifications()

        // Wire 120 Hz Metal border overlay in lockstep with WorkspaceManager's bezier tick
        metalCoordinator.frameProvider = { [weak self] now in
            guard let self else {
                return (nil, [], .withOmarchyDefaults(), false)
            }
            let frames = self.workspaceManager.tickAnimations(now: now)
            return (
                activeFrame: frames.activeWindowFrame,
                inactiveFrames: frames.inactiveTiledFrames,
                config: self.config,
                isAnimating: self.workspaceManager.animator.hasActiveAnimations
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

        // Wire global CGEventTap (Left-Option $mainMod + mouse drag + top-edge reveal yield)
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

        // Initial window scan & lightweight safety reconciliation every 2.5s (catches apps that omit AXWindowCreated)
        workspaceManager.reconcileWindows(axService.scanManageableWindows())
        topBarController.updateWorkspaceState(from: workspaceManager)

        periodicWindowScanTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.workspaceManager.reconcileWindows(self.axService.scanManageableWindows())
        }

        // Run exec-once commands on initial startup
        if !didRunExecOnce {
            didRunExecOnce = true
            for cmd in config.execOnce {
                TerminalResolver.execShellCommand(cmd)
            }
        }

        // Non-blocking toast if Stage Manager or Rectangle is active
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

    private func refreshConnectedMonitors() {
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

        workspaceManager.updateMonitors(descriptors)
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
            themeManager.applyTheme(theme, syncConfig: config.theme, applyToSystem: true)
        }

        inputTap.updateBindings(from: config)
        if !isInitialBoot {
            chromeAutohide.activateAutoHideIfEnabled(config.bar.autoHideSystemChrome)
            workspaceManager.applyConfig(config)
            topBarController.syncScreens(config: config)
            topBarController.updateWorkspaceState(from: workspaceManager)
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
            TerminalResolver.launchTerminal(preferredSpec: config.preferredTerminal)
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

    private func applyNamedOmarchyTheme(_ query: String) {
        guard let theme = OmarchyTheme.named(query) else {
            toastController.showToast(title: "Unknown Theme", message: "No Omarchy theme matching '\(query)'", isError: true)
            return
        }
        config.theme.activeThemeId = theme.id
        config.general.activeBorder = theme.activeBorder
        config.general.inactiveBorder = theme.inactiveBorder
        themeManager.applyTheme(theme, syncConfig: config.theme, applyToSystem: true)
        workspaceManager.applyConfig(config)
        persistThemeChoiceInConfigFile(themeId: theme.id)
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
        config.general.activeBorder = next.activeBorder
        config.general.inactiveBorder = next.inactiveBorder
        workspaceManager.applyConfig(config)
        persistThemeChoiceInConfigFile(themeId: next.id)
        toastController.showToast(
            title: "Theme → \(next.displayName)",
            message: "Updated bar, Metal borders, wallpaper & app hooks",
            isError: false,
            duration: 2.2
        )
    }

    private func persistThemeChoiceInConfigFile(themeId: String) {
        let url = HyprlangParser.defaultConfigURL()
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        var inThemeSection = false
        var updated = false
        for i in lines.indices {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("theme") && trimmed.hasSuffix("{") {
                inThemeSection = true
            } else if inThemeSection && trimmed == "}" {
                inThemeSection = false
            } else if inThemeSection && trimmed.hasPrefix("name") && trimmed.contains("=") {
                lines[i] = "    name = \(themeId)"
                updated = true
                break
            }
        }
        if updated {
            try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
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
                icon: "▬",
                title: "Toggle Top Bar Style",
                detail: config.bar.floatingPills ? "Floating → Edge" : "Edge → Floating",
                action: { [weak self] in
                    guard let self else { return }
                    self.config.bar.floatingPills.toggle()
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
                    self.workspaceManager.applyConfig(self.config)
                }
            )
        ]

        let layoutChildren = [
            OmarchyMenuItem(
                icon: "🌀",
                title: "Dwindle (Fibonacci Spiral)",
                action: { [weak self] in self?.workspaceManager.setActiveWorkspaceLayout(.dwindle) }
            ),
            OmarchyMenuItem(
                icon: "◫",
                title: "Master-Stack Layout",
                action: { [weak self] in self?.workspaceManager.setActiveWorkspaceLayout(.master) }
            ),
            OmarchyMenuItem(
                icon: "⛶",
                title: "Toggle Monocle (Opt+F)",
                action: { [weak self] in self?.workspaceManager.toggleMonocle(fullBleed: false) }
            ),
            OmarchyMenuItem(
                icon: "↺",
                title: "Unpark & Restore All Windows",
                action: { [weak self] in self?.workspaceManager.dispatch(.restoreParked) }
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

        let systemChildren = [
            OmarchyMenuItem(
                icon: "🔒",
                title: "Lock Screen",
                action: { TerminalResolver.execShellCommand("pmset displaysleepnow") }
            ),
            OmarchyMenuItem(
                icon: "⏻",
                title: "Quit HyperMac (Restore Windows & Menu Bar)",
                action: { NSApp.terminate(nil) }
            )
        ]

        let root = [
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
            let human = list.map { m in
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

        periodicWindowScanTimer?.invalidate()
        configWatcher?.stop()
        inputTap.stop()
        ipcServer?.stop()
        metalCoordinator.stop()
        topBarController.hideAll()
        paletteController.dismissAll()

        // Restore all off-viewport parked windows and native macOS Menu Bar & Dock prefs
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
