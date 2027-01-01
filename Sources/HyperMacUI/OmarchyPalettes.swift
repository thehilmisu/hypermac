import Foundation
import AppKit
import SwiftUI
import HyperMacLang
import HyperMacCore

public enum TerminalResolver {
    private static let candidateAppPaths: [String] = [
        "/Applications/Ghostty.app",
        "\(NSHomeDirectory())/Applications/Ghostty.app",
        "/Applications/kitty.app",
        "\(NSHomeDirectory())/Applications/kitty.app",
        "/System/Applications/Utilities/Terminal.app"
    ]

    public static func detectDefaultTerminalAppURL() -> URL {
        for path in candidateAppPaths {
            if FileManager.default.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
    }

    public static func launchTerminal(preferredSpec: String) {
        let trimmed = preferredSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "auto" || trimmed.lowercased() == "$terminal" {
            let appURL = detectDefaultTerminalAppURL()
            let appName = appURL.deletingPathExtension().lastPathComponent.lowercased()
            // For Ghostty / Kitty / Terminal, `open -na` or `NSWorkspace.openApplication` spawns/activates cleanly
            if appName == "kitty" || appName == "ghostty" {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                proc.arguments = ["-na", appURL.path]
                try? proc.run()
                return
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            cfg.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: appURL, configuration: cfg, completionHandler: nil)
            return
        }

        // Custom terminal command or bundle name
        if trimmed.hasSuffix(".app"), FileManager.default.fileExists(atPath: trimmed) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = ["-na", trimmed]
            try? proc.run()
        } else {
            execShellCommand(trimmed)
        }
    }

    public static func execShellCommand(_ command: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-lc", command]
        try? proc.run()
    }

    /// Opens or focuses a visible Finder file-browser window at `directoryPath` (default `~`) so Finder
    /// tiles onto the current workspace even when Finder previously had zero open windows.
    public static func openFinderWindow(at directoryPath: String = NSHomeDirectory()) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [directoryPath]
        try? proc.run()
    }

    /// Immediately engages the macOS Lock Screen regardless of display-sleep password delay settings.
    public static func lockScreenImmediately() {
        typealias SACLockScreenFn = @convention(c) () -> Void
        if let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let sym = dlsym(handle, "SACLockScreenImmediate") {
            let lockFn = unsafeBitCast(sym, to: SACLockScreenFn.self)
            lockFn()
            return
        }
        // Fallback: synthesize macOS global Lock Screen shortcut (Ctrl + Cmd + Q)
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: true), // 12 = kVK_ANSI_Q
           let up = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: false) {
            down.flags = [.maskControl, .maskCommand]
            up.flags = [.maskControl, .maskCommand]
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - Fuzzy Matcher & App/Window Launcher (`Opt + Space`)

public struct LauncherEntry: Identifiable, Equatable {
    public enum Kind: Equatable {
        case openWindow(windowId: UInt32, workspaceId: Int)
        case application(url: URL, isAlreadyRunning: Bool)
    }

    public var id: String
    public var title: String
    public var matchText: String
    public var subtitle: String
    public var badge: String
    public var kind: Kind
}

public enum FuzzyScorer {
    /// Fast subsequence + word-boundary fuzzy scorer returning `nil` if `query` does not match `candidate`.
    public static func score(query: String, candidate: String) -> Int? {
        if query.isEmpty { return 1 }
        let qChars = Array(query.lowercased())
        let cChars = Array(candidate.lowercased())
        guard !cChars.isEmpty else { return nil }

        var qIdx = 0
        var totalScore = 0
        var consecutiveBonus = 0

        for (cIdx, ch) in cChars.enumerated() {
            guard qIdx < qChars.count else { break }
            if ch == qChars[qIdx] {
                var points = 10
                if cIdx == 0 {
                    points += 25
                } else {
                    let prev = cChars[cIdx - 1]
                    if prev == " " || prev == "-" || prev == "_" || prev == "." || prev == "/" {
                        points += 20
                    }
                }
                points += consecutiveBonus
                consecutiveBonus = min(consecutiveBonus + 12, 36)
                totalScore += points
                qIdx += 1
            } else {
                consecutiveBonus = 0
            }
        }

        guard qIdx == qChars.count else { return nil }
        return max(1, totalScore - max(0, cChars.count - qChars.count))
    }
}

final class KeyableFloatingPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onArrowUp: (() -> Void)?
    var onArrowDown: (() -> Void)?
    var onEnterKey: (() -> Void)?
    var onBackspaceWhenEmpty: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch Int(event.keyCode) {
            case 53: // Escape
                onEscape?()
                return
            case 126: // Up arrow
                onArrowUp?()
                return
            case 125: // Down arrow
                onArrowDown?()
                return
            case 36, 76: // Return / Enter
                onEnterKey?()
                return
            default:
                if mods == .control {
                    if event.charactersIgnoringModifiers == "k" || event.charactersIgnoringModifiers == "p" {
                        onArrowUp?()
                        return
                    } else if event.charactersIgnoringModifiers == "j" || event.charactersIgnoringModifiers == "n" {
                        onArrowDown?()
                        return
                    }
                }
            }
        }
        super.sendEvent(event)
    }
}

final class LauncherViewModel: ObservableObject {
    @Published var query: String = "" {
        didSet { recomputeFiltered() }
    }
    @Published var filtered: [LauncherEntry] = []
    @Published var selectedIndex: Int = 0

    var allEntries: [LauncherEntry] = []
    private var lastOpenClients: [ClientInfoDTO] = []

    func reloadEntries(openClients: [ClientInfoDTO], cachedApps: [URL], preserveQuery: Bool = false) {
        self.lastOpenClients = openClients
        var entries: [LauncherEntry] = []

        let runningAppNamesLower = Set(openClients.map { $0.appName.lowercased() })

        // Plain app name ("Ghostty", "Safari", "Finder") -> selecting opens a new window in the current workspace
        for url in cachedApps {
            let name = url.deletingPathExtension().lastPathComponent
            let isOpen = runningAppNamesLower.contains(name.lowercased())
            entries.append(LauncherEntry(
                id: "app-\(url.path)",
                title: name,
                matchText: name,
                subtitle: url.deletingLastPathComponent().path,
                badge: "APP",
                kind: .application(url: url, isAlreadyRunning: isOpen)
            ))
        }

        // Open windows ("Ghostty — <window title>" [WS 1]) -> selecting jumps to that workspace & focuses that window
        for client in openClients {
            let label = client.title.isEmpty ? client.appName : "\(client.appName) — \(client.title)"
            let wsLabel = client.workspaceId == 0 ? "SCRATCH" : "WS \(client.workspaceId)"
            entries.append(LauncherEntry(
                id: "win-\(client.windowId)",
                title: label,
                matchText: label,
                subtitle: client.bundleId,
                badge: wsLabel,
                kind: .openWindow(windowId: client.windowId, workspaceId: client.workspaceId)
            ))
        }

        self.allEntries = entries
        if !preserveQuery {
            self.query = ""
        }
        recomputeFiltered()
    }

    func updateCachedAppsIfOpen(_ cachedApps: [URL]) {
        reloadEntries(openClients: lastOpenClients, cachedApps: cachedApps, preserveQuery: true)
    }

    func recomputeFiltered() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let openWins = allEntries.filter {
                if case .openWindow = $0.kind { return true }
                return false
            }
            let apps = allEntries.filter {
                if case .application = $0.kind { return true }
                return false
            }
            filtered = Array((openWins + apps).prefix(35))
        } else {
            let scored: [(LauncherEntry, Int)] = allEntries.compactMap { item in
                var s1 = FuzzyScorer.score(query: trimmed, candidate: item.matchText) ?? 0
                if case .application = item.kind, s1 > 0 {
                    // Keep the plain App entry ("Ghostty") ranked cleanly at the top above long window titles
                    s1 += 12
                }
                let s2 = FuzzyScorer.score(query: trimmed, candidate: item.title) ?? 0
                let s3 = (FuzzyScorer.score(query: trimmed, candidate: item.subtitle) ?? 0) / 2
                let best = max(s1, max(s2, s3))
                return best > 0 ? (item, best) : nil
            }
            filtered = scored.sorted(by: { $0.1 > $1.1 }).prefix(30).map(\.0)
        }
        selectedIndex = 0
    }

    func moveSelection(_ delta: Int) {
        guard !filtered.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + filtered.count) % filtered.count
    }
}

struct OmarchyLauncherView: View {
    @ObservedObject var vm: LauncherViewModel
    @ObservedObject var themeManager: UnifiedThemeManager
    var onCommit: (LauncherEntry) -> Void
    @FocusState private var searchFocused: Bool

    private var theme: OmarchyTheme { themeManager.currentTheme }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("❯")
                    .font(.omarchyMono(size: 15, weight: .bold))
                    .foregroundColor(Color(rgba: theme.accent))
                TextField("Launch app or jump to window…", text: $vm.query)
                    .textFieldStyle(.plain)
                    .font(.omarchyMono(size: 14, weight: .medium))
                    .foregroundColor(Color(rgba: theme.foreground))
                    .focused($searchFocused)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(Color(rgba: theme.surface))

            Rectangle()
                .fill(Color(rgba: theme.surfaceElevated))
                .frame(height: 1)

            ScrollViewReader { proxy in
                ScrollView {
                    // Eager VStack + stable item.id (never `.id(idx)` inside LazyVStack, which freezes recycled row labels!)
                    VStack(spacing: 3) {
                        ForEach(Array(vm.filtered.enumerated()), id: \.element.id) { idx, item in
                            let isSelected = (idx == vm.selectedIndex)
                            Button(action: { onCommit(item) }) {
                                HStack(spacing: 10) {
                                    Text(item.title)
                                        .font(.omarchyMono(size: 12.5, weight: isSelected ? .bold : .medium))
                                        .foregroundColor(isSelected ? Color(rgba: theme.background) : Color(rgba: theme.foreground))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(item.badge)
                                        .font(.omarchyMono(size: 10, weight: .bold))
                                        .foregroundColor(isSelected ? Color(rgba: theme.background) : Color(rgba: theme.accentSecondary))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                .fill(isSelected ? Color(rgba: theme.background).opacity(0.18) : Color(rgba: theme.surfaceElevated))
                                        )
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? Color(rgba: theme.accent) : Color.clear)
                                )
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: vm.selectedIndex) { _, newIdx in
                    if vm.filtered.indices.contains(newIdx) {
                        proxy.scrollTo(vm.filtered[newIdx].id, anchor: .center)
                    }
                }
            }
        }
        .frame(width: 580, height: 360)
        .background(Color(rgba: theme.background).opacity(0.97))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color(rgba: theme.activeBorder.primary), Color(rgba: theme.activeBorder.secondary)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 2
                )
        )
        .onAppear { searchFocused = true }
    }
}

// MARK: - Nested Omarchy Command Menu (`Opt + Shift + Space`)

public struct OmarchyMenuItem: Identifiable {
    public let id = UUID()
    public let icon: String
    public let title: String
    public let detail: String
    public let children: [OmarchyMenuItem]?
    public let action: (() -> Void)?

    public init(
        icon: String,
        title: String,
        detail: String = "",
        children: [OmarchyMenuItem]? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.children = children
        self.action = action
    }
}

final class OmarchyMenuViewModel: ObservableObject {
    @Published var stack: [(title: String, items: [OmarchyMenuItem])] = []
    @Published var selectedIndex: Int = 0

    var currentTitle: String { stack.last?.title ?? "Omarchy" }
    var currentItems: [OmarchyMenuItem] { stack.last?.items ?? [] }

    func reset(rootItems: [OmarchyMenuItem]) {
        stack = [("Omarchy Menu", rootItems)]
        selectedIndex = 0
    }

    func moveSelection(_ delta: Int) {
        let items = currentItems
        guard !items.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + items.count) % items.count
    }

    /// Returns `true` if leaf action ran and menu should dismiss.
    func activateSelected() -> Bool {
        let items = currentItems
        guard items.indices.contains(selectedIndex) else { return false }
        let chosen = items[selectedIndex]
        if let sub = chosen.children, !sub.isEmpty {
            stack.append((chosen.title, sub))
            selectedIndex = 0
            return false
        }
        chosen.action?()
        return true
    }

    /// Returns `true` if popped a submenu; `false` if already at root (should close).
    func popOrClose() -> Bool {
        if stack.count > 1 {
            stack.removeLast()
            selectedIndex = 0
            return true
        }
        return false
    }
}

struct OmarchyMenuView: View {
    @ObservedObject var vm: OmarchyMenuViewModel
    @ObservedObject var themeManager: UnifiedThemeManager
    var onSelectRow: (Int) -> Void
    var onBack: () -> Void

    private var theme: OmarchyTheme { themeManager.currentTheme }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if vm.stack.count > 1 {
                    Button(action: onBack) {
                        Text("←")
                            .font(.omarchyMono(size: 13, weight: .bold))
                            .foregroundColor(Color(rgba: theme.accent))
                    }
                    .buttonStyle(.plain)
                }
                Text("❖ \(vm.currentTitle)")
                    .font(.omarchyMono(size: 13, weight: .bold))
                    .foregroundColor(Color(rgba: theme.foreground))
                Spacer()
                Text("↑↓ Enter Esc")
                    .font(.omarchyMono(size: 10, weight: .regular))
                    .foregroundColor(Color(rgba: theme.muted))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(rgba: theme.surface))

            Rectangle()
                .fill(Color(rgba: theme.surfaceElevated))
                .frame(height: 1)

            ScrollView {
                VStack(spacing: 4) {
                    ForEach(Array(vm.currentItems.enumerated()), id: \.element.id) { idx, item in
                        let isSelected = (idx == vm.selectedIndex)
                        Button(action: { onSelectRow(idx) }) {
                            HStack(spacing: 10) {
                                Text(item.icon)
                                    .font(.omarchyMono(size: 13))
                                Text(item.title)
                                    .font(.omarchyMono(size: 12.5, weight: isSelected ? .bold : .medium))
                                Spacer()
                                if !item.detail.isEmpty {
                                    Text(item.detail)
                                        .font(.omarchyMono(size: 10.5))
                                        .opacity(0.8)
                                }
                                if item.children != nil {
                                    Text("›")
                                        .font(.omarchyMono(size: 13, weight: .bold))
                                }
                            }
                            .foregroundColor(isSelected ? Color(rgba: theme.background) : Color(rgba: theme.foreground))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color(rgba: theme.accent) : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
            }
        }
        .frame(width: 420, height: 320)
        .background(Color(rgba: theme.background).opacity(0.97))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color(rgba: theme.activeBorder.primary), Color(rgba: theme.activeBorder.secondary)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 2
                )
        )
    }
}

/// Manages both the `Opt + Space` Fuzzy Launcher and `Opt + Shift + Space` Omarchy Command Menu panels.
public final class OmarchyPaletteController {
    private let themeManager: UnifiedThemeManager
    private var launcherPanel: KeyableFloatingPanel?
    private let launcherVM = LauncherViewModel()

    private var menuPanel: KeyableFloatingPanel?
    private let menuVM = OmarchyMenuViewModel()

    private var cachedAppURLs: [URL] = []
    private var lastAppScanTime: TimeInterval = 0

    public var onFocusWindow: ((UInt32) -> Void)?
    public var onLaunchOrSpawnApp: ((URL) -> Void)?
    /// Fired when a palette closes via Escape, toggle-off, or an internal setting action without focusing another app.
    public var onDismissWithoutFocusChange: (() -> Void)?
    private var didTransferFocusOnClose = false

    public init(themeManager: UnifiedThemeManager) {
        self.themeManager = themeManager
        refreshInstalledAppsAsync()
    }

    public func refreshInstalledAppsAsync() {
        let now = ProcessInfo.processInfo.systemUptime
        guard cachedAppURLs.isEmpty || (now - lastAppScanTime) > 60 else { return }
        lastAppScanTime = now

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let dirs = [
                "/Applications",
                "/System/Applications",
                "/System/Applications/Utilities",
                "/System/Library/CoreServices/Applications",
                "\(NSHomeDirectory())/Applications",
                "\(NSHomeDirectory())/Downloads"
            ]
            var found: [URL] = []
            var seenNames = Set<String>()
            let fm = FileManager.default

            // Always include Finder.app explicitly (/System/Library/CoreServices/Finder.app)
            let finderPath = "/System/Library/CoreServices/Finder.app"
            if fm.fileExists(atPath: finderPath) {
                seenNames.insert("finder.app")
                found.append(URL(fileURLWithPath: finderPath))
            }

            for dir in dirs {
                guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for item in items where item.hasSuffix(".app") {
                    if seenNames.insert(item.lowercased()).inserted {
                        found.append(URL(fileURLWithPath: dir).appendingPathComponent(item))
                    }
                }
            }
            found.sort { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.cachedAppURLs = found
                if self.launcherPanel?.isVisible == true {
                    self.launcherVM.updateCachedAppsIfOpen(found)
                }
            }
        }
    }

    public func toggleLauncher(openClients: [ClientInfoDTO]) {
        if let panel = launcherPanel, panel.isVisible {
            dismissAndRestoreFocus(panel)
            return
        }
        didTransferFocusOnClose = false
        menuPanel?.orderOut(nil)
        refreshInstalledAppsAsync()
        launcherVM.reloadEntries(openClients: openClients, cachedApps: cachedAppURLs)

        let panel = ensureLauncherPanel()
        // Mount a fresh NSHostingView on open so TextField focus & SwiftUI row state are crisp every time
        panel.contentView = NSHostingView(rootView: OmarchyLauncherView(
            vm: launcherVM,
            themeManager: themeManager,
            onCommit: { [weak self] entry in self?.commitLauncherEntry(entry) }
        ))
        centerPanelOnActiveScreen(panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    public func toggleOmarchyMenu(rootItems: [OmarchyMenuItem]) {
        if let panel = menuPanel, panel.isVisible {
            dismissAndRestoreFocus(panel)
            return
        }
        didTransferFocusOnClose = false
        launcherPanel?.orderOut(nil)
        menuVM.reset(rootItems: rootItems)

        let panel = ensureMenuPanel()
        panel.contentView = NSHostingView(rootView: OmarchyMenuView(
            vm: menuVM,
            themeManager: themeManager,
            onSelectRow: { [weak self, weak panel] idx in
                guard let self else { return }
                self.menuVM.selectedIndex = idx
                if self.menuVM.activateSelected() {
                    panel?.orderOut(nil)
                    self.restoreFocusIfStillActiveApp()
                }
            },
            onBack: { [weak self, weak panel] in
                guard let self else { return }
                if !self.menuVM.popOrClose(), let panel {
                    self.dismissAndRestoreFocus(panel)
                }
            }
        ))
        centerPanelOnActiveScreen(panel)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    public func dismissAll() {
        didTransferFocusOnClose = true
        launcherPanel?.orderOut(nil)
        menuPanel?.orderOut(nil)
    }

    private func dismissAndRestoreFocus(_ panel: NSPanel) {
        didTransferFocusOnClose = false
        panel.orderOut(nil)
        onDismissWithoutFocusChange?()
    }

    private func restoreFocusIfStillActiveApp() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.didTransferFocusOnClose else { return }
            let anyPaletteOpen = (self.launcherPanel?.isVisible == true) || (self.menuPanel?.isVisible == true)
            if !anyPaletteOpen && NSApp.isActive {
                self.onDismissWithoutFocusChange?()
            }
        }
    }

    private func ensureLauncherPanel() -> KeyableFloatingPanel {
        if let existing = launcherPanel { return existing }
        let panel = KeyableFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 360),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false

        panel.onEscape = { [weak self, weak panel] in
            if let self, let panel {
                self.dismissAndRestoreFocus(panel)
            }
        }
        panel.onArrowUp = { [weak self] in self?.launcherVM.moveSelection(-1) }
        panel.onArrowDown = { [weak self] in self?.launcherVM.moveSelection(1) }
        panel.onEnterKey = { [weak self] in
            guard let self else { return }
            let list = self.launcherVM.filtered
            if list.indices.contains(self.launcherVM.selectedIndex) {
                self.commitLauncherEntry(list[self.launcherVM.selectedIndex])
            }
        }

        let host = NSHostingView(rootView: OmarchyLauncherView(
            vm: launcherVM,
            themeManager: themeManager,
            onCommit: { [weak self] entry in self?.commitLauncherEntry(entry) }
        ))
        panel.contentView = host
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self, weak panel] _ in
            panel?.orderOut(nil)
            self?.restoreFocusIfStillActiveApp()
        }
        self.launcherPanel = panel
        return panel
    }

    private func commitLauncherEntry(_ entry: LauncherEntry) {
        didTransferFocusOnClose = true
        launcherPanel?.orderOut(nil)
        switch entry.kind {
        case .openWindow(let wid, _):
            onFocusWindow?(wid)
        case .application(let url, _):
            if let handler = onLaunchOrSpawnApp {
                handler(url)
                return
            }
            if url.lastPathComponent.lowercased() == "finder.app" {
                TerminalResolver.openFinderWindow()
                return
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
        }
    }

    private func ensureMenuPanel() -> KeyableFloatingPanel {
        if let existing = menuPanel { return existing }
        let panel = KeyableFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false

        panel.onEscape = { [weak self, weak panel] in
            guard let self else { return }
            if !self.menuVM.popOrClose(), let panel {
                self.dismissAndRestoreFocus(panel)
            }
        }
        panel.onArrowUp = { [weak self] in self?.menuVM.moveSelection(-1) }
        panel.onArrowDown = { [weak self] in self?.menuVM.moveSelection(1) }
        panel.onEnterKey = { [weak self, weak panel] in
            guard let self else { return }
            if self.menuVM.activateSelected() {
                panel?.orderOut(nil)
                self.restoreFocusIfStillActiveApp()
            }
        }

        let host = NSHostingView(rootView: OmarchyMenuView(
            vm: menuVM,
            themeManager: themeManager,
            onSelectRow: { [weak self, weak panel] idx in
                guard let self else { return }
                self.menuVM.selectedIndex = idx
                if self.menuVM.activateSelected() {
                    panel?.orderOut(nil)
                    self.restoreFocusIfStillActiveApp()
                }
            },
            onBack: { [weak self, weak panel] in
                guard let self else { return }
                if !self.menuVM.popOrClose(), let panel {
                    self.dismissAndRestoreFocus(panel)
                }
            }
        ))
        panel.contentView = host
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self, weak panel] _ in
            panel?.orderOut(nil)
            self?.restoreFocusIfStillActiveApp()
        }
        self.menuPanel = panel
        return panel
    }

    private func centerPanelOnActiveScreen(_ panel: NSPanel) {
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let x = round(screen.frame.midX - panel.frame.width * 0.5)
        let y = round(screen.frame.midY - panel.frame.height * 0.5 + screen.frame.height * 0.08)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}
