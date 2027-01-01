import Foundation
import CoreGraphics
import HyperMacLang

public struct MonitorDescriptor: Equatable, Sendable {
    public var id: UInt32
    public var name: String
    /// Full display frame in Quartz top-left coordinates.
    public var frame: CGRect
    public var hasNotch: Bool
    public var notchSafeTopInset: CGFloat

    public init(id: UInt32, name: String, frame: CGRect, hasNotch: Bool = false, notchSafeTopInset: CGFloat = 0) {
        self.id = id
        self.name = name
        self.frame = frame
        self.hasNotch = hasNotch
        self.notchSafeTopInset = notchSafeTopInset
    }
}

public enum MonocleMode: Equatable, Sendable {
    case off
    case barVisible
    case fullBleed
}

public struct ManagedWindow: Equatable, Sendable {
    public var metadata: WindowMetadata
    public var workspaceId: Int // 1...9 or 0 for special:scratchpad
    public var placement: WindowPlacementMode
    public var targetFrame: CGRect
    public var floatingFrame: CGRect
    public var naturalAspectRatio: CGFloat
    public var isParked: Bool
    public var isAppHidden: Bool
    public var isMinimized: Bool
    /// The window lives on a macOS Space that is not currently shown. Its slot is kept until that Space returns.
    public var isOnOtherSpace: Bool = false
    /// Policy the window got when it was first seen. `nil` once the placement is final (restored or chosen by the user).
    var provisionalPolicy: ResolvedWindowPolicy?
    var provisionalUntil: TimeInterval = 0

    public var isHiddenOrMinimized: Bool {
        isAppHidden || isMinimized || isOnOtherSpace
    }

    public init(
        metadata: WindowMetadata,
        workspaceId: Int,
        placement: WindowPlacementMode,
        targetFrame: CGRect,
        floatingFrame: CGRect,
        naturalAspectRatio: CGFloat,
        isParked: Bool = false,
        isAppHidden: Bool = false,
        isMinimized: Bool = false
    ) {
        self.metadata = metadata
        self.workspaceId = workspaceId
        self.placement = placement
        self.targetFrame = targetFrame
        self.floatingFrame = floatingFrame
        self.naturalAspectRatio = naturalAspectRatio
        self.isParked = isParked
        self.isAppHidden = isAppHidden
        self.isMinimized = isMinimized
    }
}

public struct WorkspaceState: Equatable, Sendable {
    public var id: Int
    public var layoutKind: LayoutKind
    public var dwindleTree: DwindleNode?
    public var orderedWindowIds: [UInt32] = []
    /// Hyprland-style MRU focus history stack (`m_vWindowFocusHistory`), oldest first, most-recent last.
    public var focusHistory: [UInt32] = []
    public var monocleWindowId: UInt32?
    public var monocleMode: MonocleMode = .off
    public var lastFocusedWindowId: UInt32?

    public init(id: Int, layoutKind: LayoutKind) {
        self.id = id
        self.layoutKind = layoutKind
    }
}

/// Core single-process tiling, workspace, parking, scratchpad, and mouse-drag state machine.
public final class WorkspaceManager {
    public static let scratchpadWorkspaceId = 0
    private static let fallbackMonitor = MonitorDescriptor(
        id: 0,
        name: "Primary Display",
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900)
    )

    public private(set) var config: HyperConfig
    public private(set) var monitors: [MonitorDescriptor] = []
    /// Maps `monitorId -> activeWorkspaceId (1...9)`.
    public private(set) var activeWorkspaceByMonitor: [UInt32: Int] = [:]
    public private(set) var focusedMonitorId: UInt32 = 0
    public private(set) var focusedWindowId: UInt32?
    public private(set) var isScratchpadVisible: Bool = false
    public private(set) var isTrackingNativeMouseDrag: Bool = false
    /// `true` while Desktop (0-window Finder) or an unmanaged/native-fullscreen app owns macOS keyboard focus.
    public private(set) var isUnmanagedAppFrontmost: Bool = false

    public private(set) var workspaces: [Int: WorkspaceState] = [:]
    public private(set) var windows: [UInt32: ManagedWindow] = [:]

    public let animator = WindowAnimator()
    public let parkedJournal: ParkedWindowJournal
    public let sessionStore: WorkspaceSessionStore
    private let driver: WindowDriverProtocol
    private var suppressExternalFocusUntil: TimeInterval = 0
    private var didApplyInitialSessionMonitorBindings = false
    private var didCompleteInitialWindowScan = false
    private var lastKnownWorkspaceByMonitorId: [UInt32: Int] = [:]
    private var lastKnownWorkspaceByMonitorName: [String: Int] = [:]
    private var explicitWorkspaceLayouts: Set<Int> = []
    private var pendingSpawnWorkspaceByPid: [Int32: (workspaceId: Int, expiresAt: TimeInterval)] = [:]
    private var lastFocusedWindowPid: Int32?
    private var recentlyClosedVisibleWindowByPid: [Int32: TimeInterval] = [:]
    /// `capturedAt` of the newest snapshot reconciled so far.
    private var lastReconciledCapture: TimeInterval = 0
    /// When HyperMac last requested a frame for a window, and how many times it re-applied that frame since the last layout.
    private var lastFrameCommitAt: [UInt32: TimeInterval] = [:]
    private var frameCorrections: [UInt32: Int] = [:]
    private static let maxFrameCorrections = 3
    /// Snapshots taken sooner than this after a frame request may still show the previous frame.
    private static let frameSettleTime: TimeInterval = 0.25
    /// Apps often set the title, subrole or resizability shortly after showing a window; window rules are re-checked until then.
    private static let provisionalPolicyTime: TimeInterval = 3.0

    private struct ActiveDragSession {
        var windowId: UInt32
        var action: MouseDragAction
        var startMouseQuartz: CGPoint
        var lastMouseQuartz: CGPoint
        var initialWindowFrame: CGRect
    }
    private var dragSession: ActiveDragSession?

    /// Fired whenever workspaces, windows, focus, or animations mutate (used by Top Bar and demand-driven Metal renderer).
    public var onStateChanged: (() -> Void)?
    /// Fired when a window closes and leaves the current active workspace with zero visible windows (so HyperMac can drop key focus from parked apps).
    public var onActiveWorkspaceBecameEmpty: (() -> Void)?
    /// Fired when an intra-app focus shift to a parked window implies an active-workspace window of that PID may have just closed.
    public var onRequestImmediateRescan: (() -> Void)?
    /// Fired after new windows were added, so the caller can re-scan once their apps finished setting them up.
    public var onNewWindowsAdopted: (() -> Void)?
    /// Fired when an external focus change was ignored; passes the seconds until focus may be compared with macOS again.
    public var onExternalFocusSuppressed: ((TimeInterval) -> Void)?

    public init(
        config: HyperConfig,
        driver: WindowDriverProtocol,
        parkedJournal: ParkedWindowJournal = ParkedWindowJournal(),
        sessionStore: WorkspaceSessionStore = WorkspaceSessionStore()
    ) {
        self.config = config
        self.driver = driver
        self.parkedJournal = parkedJournal
        self.sessionStore = sessionStore

        let savedLayouts = sessionStore.initialSnapshot?.workspaceLayouts ?? [:]
        for wsId in 0...9 {
            if let savedKind = savedLayouts[wsId] {
                workspaces[wsId] = WorkspaceState(id: wsId, layoutKind: savedKind)
                if savedKind != config.general.layout {
                    explicitWorkspaceLayouts.insert(wsId)
                }
            } else {
                workspaces[wsId] = WorkspaceState(id: wsId, layoutKind: config.general.layout)
            }
        }
    }

    // MARK: - Monitor & Config Lifecycle

    public func updateMonitors(_ newMonitors: [MonitorDescriptor]) {
        guard !newMonitors.isEmpty else {
            // Preserve `lastKnownWorkspaceByMonitor*` across transient zero-display states (sleep / clamshell)
            self.monitors = []
            self.activeWorkspaceByMonitor = [:]
            onStateChanged?()
            return
        }

        self.monitors = newMonitors

        var usedWorkspaces = Set<Int>()
        var updatedBindings: [UInt32: Int] = [:]

        let savedMonitorMap = !didApplyInitialSessionMonitorBindings
            ? (sessionStore.initialSnapshot?.activeWorkspaceByMonitorName ?? [:])
            : [:]
        didApplyInitialSessionMonitorBindings = true

        for monitor in newMonitors {
            let candidate = activeWorkspaceByMonitor[monitor.id]
                ?? lastKnownWorkspaceByMonitorId[monitor.id]
                ?? lastKnownWorkspaceByMonitorName[monitor.name]
                ?? savedMonitorMap[monitor.name]

            if let candidate, (1...9).contains(candidate), !usedWorkspaces.contains(candidate) {
                updatedBindings[monitor.id] = candidate
                usedWorkspaces.insert(candidate)
            } else {
                let nextFree = (1...9).first { !usedWorkspaces.contains($0) } ?? 1
                updatedBindings[monitor.id] = nextFree
                usedWorkspaces.insert(nextFree)
            }
        }
        activeWorkspaceByMonitor = updatedBindings
        recordLastKnownMonitorWorkspaces()

        if !newMonitors.contains(where: { $0.id == focusedMonitorId }) {
            focusedMonitorId = newMonitors[0].id
        }

        let anchorMonitor = activeMonitor()

        // Clamp every managed window's saved floatingFrame & targetFrame onto connected displays
        // so unplugged-monitor windows never restore or float off-screen!
        for wid in Array(windows.keys) {
            guard var win = windows[wid] else { continue }
            win.floatingFrame = ensureRectOnConnectedMonitors(win.floatingFrame, preferredMonitor: anchorMonitor)
            win.targetFrame = ensureRectOnConnectedMonitors(win.targetFrame, preferredMonitor: anchorMonitor)
            windows[wid] = win
        }

        // Park any windows belonging to workspaces that are not currently visible on a connected display,
        // updating their ParkedWindowJournal rescue frames onto `anchorMonitor` as well.
        for wsId in 0...9 where !isWorkspaceVisible(wsId) {
            if let ws = workspaces[wsId] {
                for wid in ws.orderedWindowIds {
                    parkSingleWindow(wid, on: anchorMonitor, forceReapplyOrigin: true)
                }
            }
        }

        relayoutAllVisibleWorkspaces(animated: false)

        if let fid = focusedWindowId, let fwin = windows[fid], !isWindowCurrentlyVisible(fwin) {
            focusedWindowId = preferredFocusWindow(in: currentActiveWorkspaceId())
        }
        onStateChanged?()
    }

    /// Suppresses workspace-yanking to existing windows of `pid` on other workspaces while spawning a brand-new window of `pid`
    /// onto the currently active workspace.
    public func prepareForNewWindowSpawn(pid: Int32) {
        let now = ProcessInfo.processInfo.systemUptime
        suppressExternalFocusUntil = now + 0.85
        pendingSpawnWorkspaceByPid[pid] = (workspaceId: currentActiveWorkspaceId(), expiresAt: now + 3.0)
    }

    public func applyConfig(_ newConfig: HyperConfig) {
        let layoutChanged = (newConfig.general.layout != self.config.general.layout)
        self.config = newConfig
        if layoutChanged {
            for wsId in 0...9 where !explicitWorkspaceLayouts.contains(wsId) {
                workspaces[wsId]?.layoutKind = newConfig.general.layout
            }
        }
        relayoutAllVisibleWorkspaces(animated: true)
        onStateChanged?()
    }

    public func recoverStaleParkedWindowsIfNeeded(liveService: LiveAXWindowService? = nil) {
        let stale = parkedJournal.loadStaleRecords()
        guard !stale.isEmpty else { return }
        for record in stale {
            let safeFrame = monitors.isEmpty
                ? record.originalFrame
                : ensureRectOnConnectedMonitors(record.originalFrame, preferredMonitor: activeMonitor())
            if let liveService {
                liveService.restoreFrameSynchronously(safeFrame, windowId: record.windowId, pid: record.pid)
            } else {
                driver.applyFrame(safeFrame, to: record.windowId, pid: record.pid, isFinalSnap: true)
            }
        }
        parkedJournal.clear()
    }

    /// Synchronously unparks every currently parked window on quit or SIGINT/SIGTERM while preserving `session.json`.
    public func restoreAllParkedWindowsOnExit(liveService: LiveAXWindowService? = nil) {
        persistSessionSnapshot()
        sessionStore.freezeForShutdown()
        let records = parkedJournal.currentParkedRecords()
        for record in records {
            let safeFrame = monitors.isEmpty
                ? record.originalFrame
                : ensureRectOnConnectedMonitors(record.originalFrame, preferredMonitor: activeMonitor())
            if let liveService {
                liveService.restoreFrameSynchronously(safeFrame, windowId: record.windowId, pid: record.pid)
            } else {
                driver.applyFrame(safeFrame, to: record.windowId, pid: record.pid, isFinalSnap: true)
            }
        }
        for id in windows.keys {
            windows[id]?.isParked = false
        }
        parkedJournal.clear()
    }

    /// Bug 6 fix: Runtime rescue action ("Unpark & Restore All Windows") pulls all parked/hidden-workspace
    /// windows onto the current active workspace and tiles them cleanly WITHOUT freezing `sessionStore`.
    public func rescueAllParkedWindows() {
        let targetWs = currentActiveWorkspaceId()
        let stale = parkedJournal.loadStaleRecords()
        for record in stale where windows[record.windowId] == nil {
            driver.applyFrame(record.originalFrame, to: record.windowId, pid: record.pid, isFinalSnap: true)
        }

        let allIds = Array(windows.keys)
        for wid in allIds {
            guard var win = windows[wid] else { continue }
            if win.workspaceId != targetWs {
                removeWindowFromWorkspaceTree(windowId: wid, workspaceId: win.workspaceId)
                win.workspaceId = targetWs
                win.isParked = false
                windows[wid] = win
                insertWindowIntoWorkspaceTree(windowId: wid, workspaceId: targetWs)
            } else if win.isParked {
                win.isParked = false
                windows[wid] = win
            }
            parkedJournal.markUnparked(windowId: wid)
        }

        if var ws = workspaces[targetWs], ws.monocleMode != .off {
            ws.monocleMode = .off
            ws.monocleWindowId = nil
            workspaces[targetWs] = ws
        }
        isScratchpadVisible = false
        parkedJournal.clear()

        relayoutAllVisibleWorkspaces(animated: true)
        persistSessionSnapshot()
        onStateChanged?()
    }

    // MARK: - Window Discovery & Reconciliation

    public func reconcileWindows(_ discovered: [WindowMetadata]) {
        reconcileWindows(WindowScanResult(windows: discovered))
    }

    public func reconcileWindows(_ scanResult: WindowScanResult) {
        guard !monitors.isEmpty, scanResult.isValid else { return }
        if let capturedAt = scanResult.capturedAt {
            // An async snapshot can arrive after a newer synchronous one; applying it would drop newer windows
            guard capturedAt >= lastReconciledCapture else { return }
            lastReconciledCapture = capturedAt
        }

        // Bug 8 fix: Deduplicate incoming windows safely so duplicate CGWindowIDs never trap
        var uniqueDiscovered: [WindowMetadata] = []
        var discoveredMap: [UInt32: WindowMetadata] = [:]
        for meta in scanResult.windows {
            if discoveredMap[meta.windowId] == nil {
                discoveredMap[meta.windowId] = meta
                uniqueDiscovered.append(meta)
            }
        }

        var structuralChange = false
        var metadataChanged = false
        var reopenedWindowToActivate: UInt32?
        var closedVisibleWindow = false
        let focusedIdBeforeScan = focusedWindowId
        let isPostBootScan = didCompleteInitialWindowScan

        // Native tabs are separate windows of which AX only lists the selected one. Opening or switching a tab therefore
        // looks like "window A vanished, window B appeared at the same place": hand A's slot over to B.
        structuralChange = adoptReplacedTabWindows(in: scanResult, discovered: uniqueDiscovered, discoveredMap: discoveredMap)

        // 1. Reconcile existing tracked windows
        let existingIds = Array(windows.keys)
        for wid in existingIds {
            guard var existingWin = windows[wid] else { continue }
            let pid = existingWin.metadata.pid

            guard let freshMeta = discoveredMap[wid] else {
                // Keep window & rescue record intact if the app or specific window timed out mid-scan
                if scanResult.unresponsivePids.contains(pid) || scanResult.unresponsiveWindowIds.contains(wid) {
                    continue
                }
                // Keep window & workspace assignment if currently minimized to the Dock
                if scanResult.minimizedWindowIds.contains(wid) {
                    if !existingWin.isMinimized {
                        let wasVisible = isWorkspaceVisible(existingWin.workspaceId)
                        existingWin.isMinimized = true
                        windows[wid] = existingWin
                        animator.cancel(windowId: wid)
                        if wasVisible {
                            recentlyClosedVisibleWindowByPid[pid] = ProcessInfo.processInfo.systemUptime + 1.2
                            closedVisibleWindow = true
                        }
                        if focusedWindowId == wid {
                            focusedWindowId = preferredFocusWindow(in: currentActiveWorkspaceId())
                        }
                        structuralChange = true
                    }
                    continue
                }
                // Keep window & parked rescue journal if app is hidden via Cmd+H
                if scanResult.hiddenPids.contains(pid) {
                    if !existingWin.isAppHidden {
                        let wasVisible = isWorkspaceVisible(existingWin.workspaceId)
                        existingWin.isAppHidden = true
                        windows[wid] = existingWin
                        animator.cancel(windowId: wid)
                        if wasVisible {
                            recentlyClosedVisibleWindowByPid[pid] = ProcessInfo.processInfo.systemUptime + 1.2
                            closedVisibleWindow = true
                        }
                        if focusedWindowId == wid {
                            focusedWindowId = preferredFocusWindow(in: currentActiveWorkspaceId())
                        }
                        structuralChange = true
                    }
                    continue
                }

                // Keep window & slot if the user merely switched to another macOS Space or a native-fullscreen window.
                // Never steal focus here: whatever is frontmost on the new Space belongs to the user.
                if scanResult.otherSpaceWindowIds.contains(wid) {
                    if !existingWin.isOnOtherSpace {
                        existingWin.isOnOtherSpace = true
                        windows[wid] = existingWin
                        animator.cancel(windowId: wid)
                        if focusedWindowId == wid {
                            focusedWindowId = preferredFocusWindow(in: currentActiveWorkspaceId())
                        }
                        structuralChange = true
                    }
                    continue
                }

                // Window was closed (e.g. Cmd+W or red close button)
                if isWorkspaceVisible(existingWin.workspaceId) {
                    recentlyClosedVisibleWindowByPid[pid] = ProcessInfo.processInfo.systemUptime + 1.0
                    closedVisibleWindow = true
                }
                removeWindowInternal(wid)
                structuralChange = true
                continue
            }

            let policy = WindowRuleMatcher.resolve(for: freshMeta, rules: config.windowRules)
            if policy.placement == .unmanaged {
                removeWindowInternal(wid)
                structuralChange = true
                continue
            }

            let wasHidden = existingWin.isAppHidden || existingWin.isOnOtherSpace
            let wasMinimized = existingWin.isMinimized
            if existingWin.metadata.title != freshMeta.title || existingWin.metadata.appName != freshMeta.appName {
                metadataChanged = true
            }
            // Keep floating window border & saved coordinates synced when the user drags it by its native macOS titlebar
            // or when a game/app (like Godot/Rotorworks) moves or resizes its own window!
            // Ignore snapshots that may still show the frame from before our own last move.
            let isFrameSettled = !animator.isAnimating(windowId: wid) && (scanResult.capturedAt.map {
                $0 >= (lastFrameCommitAt[wid] ?? 0) + Self.frameSettleTime
            } ?? true)
            if existingWin.placement == .floating && !existingWin.isParked && dragSession == nil && isFrameSettled {
                if abs(existingWin.floatingFrame.origin.x - freshMeta.currentFrame.origin.x) > 0.5 ||
                   abs(existingWin.floatingFrame.origin.y - freshMeta.currentFrame.origin.y) > 0.5 ||
                   abs(existingWin.floatingFrame.size.width - freshMeta.currentFrame.size.width) > 0.5 ||
                   abs(existingWin.floatingFrame.size.height - freshMeta.currentFrame.size.height) > 0.5 {
                    existingWin.floatingFrame = freshMeta.currentFrame
                    existingWin.targetFrame = freshMeta.currentFrame
                    animator.cancel(windowId: wid)
                    metadataChanged = true
                }
            }
            existingWin.metadata = freshMeta
            existingWin.isAppHidden = false
            existingWin.isMinimized = false
            existingWin.isOnOtherSpace = false
            windows[wid] = existingWin
            if applyLateWindowRules(windowId: wid, policy: policy) {
                structuralChange = true
            }
            if scanResult.capturedAt != nil, isFrameSettled, !wasHidden, !wasMinimized {
                correctFrameDrift(windowId: wid)
            }

            if wasMinimized {
                // User un-minimized this window -> follow them to its workspace if currently on another workspace!
                reopenedWindowToActivate = wid
                structuralChange = true
            } else if wasHidden {
                if !isWorkspaceVisible(existingWin.workspaceId) {
                    parkSingleWindow(wid, on: activeMonitor(), forceReapplyOrigin: true)
                }
                structuralChange = true
            }
        }

        // 2. Insert newly discovered windows (honoring saved workspace session memory first, then window rules)
        var pendingNewWindows: [(meta: WindowMetadata, claimed: WorkspaceSessionStore.ClaimedAssignment?, policy: ResolvedWindowPolicy)] = []
        for meta in uniqueDiscovered where windows[meta.windowId] == nil {
            let policy = WindowRuleMatcher.resolve(for: meta, rules: config.windowRules)
            guard policy.placement != .unmanaged else { continue }
            let claimed = sessionStore.claimSavedAssignmentWithSource(for: meta)
            pendingNewWindows.append((meta, claimed, policy))
        }

        pendingNewWindows.sort { lhs, rhs in
            (lhs.claimed?.assignment.orderIndex ?? Int.max) < (rhs.claimed?.assignment.orderIndex ?? Int.max)
        }

        var newWindowToFocus: UInt32?
        let rememberedFocusedId = sessionStore.initialSnapshot?.focusedWindowId

        for entry in pendingNewWindows {
            let meta = entry.meta
            let policy = entry.policy
            let saved = entry.claimed?.assignment
            let isRuntimeReopen = (entry.claimed?.isRuntimeReopen == true) && isPostBootScan

            // New tiled windows open on the focused monitor, no matter where the app last left its windows.
            // Floating ones (dialogs, tool windows) stay next to the window they belong to.
            let containingMon = monitorContaining(rect: meta.currentFrame) ?? activeMonitor()
            let mon = (isPostBootScan && saved == nil && policy.placement != .floating) ? activeMonitor() : containingMon
            let defaultWs = activeWorkspaceByMonitor[mon.id] ?? 1
            let nowUptime = ProcessInfo.processInfo.systemUptime
            var spawnedHere = false
            let assignedWs: Int
            if let pending = pendingSpawnWorkspaceByPid[meta.pid], pending.expiresAt >= nowUptime {
                pendingSpawnWorkspaceByPid.removeValue(forKey: meta.pid)
                assignedWs = pending.workspaceId
                spawnedHere = true
            } else if let savedWs = saved?.workspaceId, (0...9).contains(savedWs) {
                assignedWs = savedWs
            } else {
                assignedWs = policy.targetWorkspace ?? defaultWs
            }

            let resolvedPlacement: WindowPlacementMode
            if let savedPlacement = saved?.placement, savedPlacement != .unmanaged {
                resolvedPlacement = savedPlacement
            } else {
                resolvedPlacement = policy.placement
            }

            var floatRect = saved?.floatingFrame ?? meta.currentFrame
            if saved == nil {
                if let explicitSize = policy.explicitSize {
                    floatRect.size = explicitSize
                }
                if policy.shouldCenter && resolvedPlacement == .floating {
                    let usable = usableMonitorBounds(for: mon, fullBleed: false)
                    floatRect.origin = CGPoint(
                        x: round(usable.midX - floatRect.width * 0.5),
                        y: round(usable.midY - floatRect.height * 0.5)
                    )
                }
            }
            floatRect = ensureRectOnConnectedMonitors(floatRect, preferredMonitor: mon)

            let aspect = meta.currentFrame.height > 10
                ? (meta.currentFrame.width / meta.currentFrame.height)
                : 0.48

            var managed = ManagedWindow(
                metadata: meta,
                workspaceId: assignedWs,
                placement: resolvedPlacement,
                targetFrame: floatRect,
                floatingFrame: floatRect,
                naturalAspectRatio: aspect,
                isParked: false,
                isAppHidden: false,
                isMinimized: false
            )
            if saved == nil {
                managed.provisionalPolicy = policy
                managed.provisionalUntil = nowUptime + Self.provisionalPolicyTime
            }
            windows[meta.windowId] = managed
            insertWindowIntoWorkspaceTree(windowId: meta.windowId, workspaceId: assignedWs)

            if isRuntimeReopen && !isWorkspaceVisible(assignedWs) {
                // Reopened minimized/closed window from another workspace -> bring user to its workspace!
                reopenedWindowToActivate = meta.windowId
            } else if isWorkspaceVisible(assignedWs) {
                if resolvedPlacement != .floating,
                   var wsState = workspaces[assignedWs],
                   wsState.monocleMode != .off,
                   saved == nil {
                    wsState.monocleWindowId = meta.windowId
                    workspaces[assignedWs] = wsState
                }

                let takesFocus = !isPostBootScan || spawnedHere || Self.shouldFocusNewWindow(meta)
                if takesFocus && (spawnedHere || rememberedFocusedId == meta.windowId || focusedWindowId == nil || saved == nil) {
                    if isPostBootScan { newWindowToFocus = meta.windowId }
                    isUnmanagedAppFrontmost = false
                    focusedWindowId = meta.windowId
                    recordFocusInHistory(windowId: meta.windowId, workspaceId: assignedWs)
                }
            } else {
                recordFocusInHistory(windowId: meta.windowId, workspaceId: assignedWs)
                parkSingleWindow(meta.windowId, on: mon)
            }
            structuralChange = true
        }

        didCompleteInitialWindowScan = true

        if !pendingNewWindows.isEmpty {
            onNewWindowsAdopted?()
        }

        if let reopenWid = reopenedWindowToActivate {
            relayoutAllVisibleWorkspaces(animated: true)
            focusSpecificWindow(reopenWid)
            persistSessionSnapshot()
            return
        }

        if structuralChange {
            relayoutAllVisibleWorkspaces(animated: true)
            // When a window closes on the current workspace (e.g. Cmd+W), keep the user on the current workspace
            // and focus the next remaining window here (or clear focus cleanly if the workspace is now empty)!
            // A window closing in the background must not pull focus away from wherever the user is typing.
            let focusedWindowWentAway = focusedIdBeforeScan == nil || focusedWindowId != focusedIdBeforeScan
            if let newWid = newWindowToFocus {
                // Give the new window real keyboard focus, not just the border. Apps started from a command line
                // usually open behind the terminal and never become active on their own.
                focusWindowInternal(newWid, shouldWarp: false)
            } else if closedVisibleWindow && focusedWindowWentAway && pendingNewWindows.isEmpty {
                if let nextLocalFocus = preferredFocusWindow(in: currentActiveWorkspaceId()) {
                    focusWindowInternal(nextLocalFocus, shouldWarp: false)
                } else {
                    focusedWindowId = nil
                    lastFocusedWindowPid = nil
                    onActiveWorkspaceBecameEmpty?()
                }
            } else if let fid = focusedWindowId, let fwin = windows[fid] {
                lastFocusedWindowPid = fwin.metadata.pid
            }
            persistSessionSnapshot()
            onStateChanged?()
        } else if metadataChanged {
            persistSessionSnapshot()
            onStateChanged?()
        }
    }

    /// Palettes, picture-in-picture and similar helper windows must not take the keyboard when they appear.
    private static func shouldFocusNewWindow(_ meta: WindowMetadata) -> Bool {
        ["", "AXStandardWindow", "AXDialog", "AXSheet"].contains(meta.subrole)
    }

    private func adoptReplacedTabWindows(
        in scan: WindowScanResult,
        discovered: [WindowMetadata],
        discoveredMap: [UInt32: WindowMetadata]
    ) -> Bool {
        let keptIds = scan.unresponsiveWindowIds.union(scan.minimizedWindowIds).union(scan.otherSpaceWindowIds)
        var vanished = windows.values.filter { win in
            let wid = win.metadata.windowId
            return discoveredMap[wid] == nil && !keptIds.contains(wid) && !win.isHiddenOrMinimized
                && !scan.unresponsivePids.contains(win.metadata.pid) && !scan.hiddenPids.contains(win.metadata.pid)
        }
        guard !vanished.isEmpty else { return false }

        var didReplace = false
        for meta in discovered where windows[meta.windowId] == nil {
            guard WindowRuleMatcher.resolve(for: meta, rules: config.windowRules).placement != .unmanaged,
                  let index = vanished.firstIndex(where: {
                      $0.metadata.pid == meta.pid && Self.framesMatch($0.metadata.currentFrame, meta.currentFrame)
                          || $0.metadata.pid == meta.pid && !$0.isParked && Self.framesMatch($0.targetFrame, meta.currentFrame)
                  }) else { continue }
            let oldId = vanished.remove(at: index).metadata.windowId
            replaceWindow(oldId, with: meta)
            didReplace = true
        }
        return didReplace
    }

    private static func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 4 && abs(a.minY - b.minY) <= 4
            && abs(a.width - b.width) <= 4 && abs(a.height - b.height) <= 4
    }

    private func replaceWindow(_ oldId: UInt32, with meta: WindowMetadata) {
        guard var win = windows.removeValue(forKey: oldId) else { return }
        let newId = meta.windowId
        let wasParked = win.isParked
        // Discard any older assignment remembered for this tab; it now follows the slot it appeared in
        _ = sessionStore.claimSavedAssignmentWithSource(for: meta)
        animator.cancel(windowId: oldId)
        lastFrameCommitAt.removeValue(forKey: oldId)
        frameCorrections.removeValue(forKey: oldId)

        win.metadata = meta
        win.isParked = false
        windows[newId] = win
        if var ws = workspaces[win.workspaceId] {
            ws.orderedWindowIds = ws.orderedWindowIds.map { $0 == oldId ? newId : $0 }
            ws.focusHistory = ws.focusHistory.map { $0 == oldId ? newId : $0 }
            ws.dwindleTree = ws.dwindleTree?.replacing(oldId, with: newId)
            if ws.monocleWindowId == oldId { ws.monocleWindowId = newId }
            if ws.lastFocusedWindowId == oldId { ws.lastFocusedWindowId = newId }
            workspaces[win.workspaceId] = ws
        }
        if focusedWindowId == oldId { focusedWindowId = newId }
        if dragSession?.windowId == oldId { dragSession = nil }

        let parkedFrame = parkedJournal.parkedRecord(for: oldId)?.originalFrame
        parkedJournal.markUnparked(windowId: oldId)
        if wasParked {
            if let parkedFrame { windows[newId]?.targetFrame = parkedFrame }
            parkSingleWindow(newId, on: activeMonitor())
        }
    }

    /// Re-applies window rules when a recently opened window only now reports the title or role a rule matches on.
    private func applyLateWindowRules(windowId: UInt32, policy: ResolvedWindowPolicy) -> Bool {
        guard var win = windows[windowId], let original = win.provisionalPolicy else { return false }
        guard ProcessInfo.processInfo.systemUptime <= win.provisionalUntil else {
            windows[windowId]?.provisionalPolicy = nil
            return false
        }
        guard policy != original else { return false }
        win.provisionalPolicy = policy

        let placementChanged = policy.placement != win.placement
        let oldWorkspaceId = win.workspaceId
        let newWorkspaceId = (policy.targetWorkspace != original.targetWorkspace ? policy.targetWorkspace : nil) ?? oldWorkspaceId
        removeWindowFromWorkspaceTree(windowId: windowId, workspaceId: oldWorkspaceId, keepInOrderList: newWorkspaceId == oldWorkspaceId)
        win.workspaceId = newWorkspaceId
        win.placement = policy.placement

        if policy.placement == .floating {
            let usable = usableMonitorBounds(for: monitorShowingOrActive(for: newWorkspaceId), fullBleed: false)
            // `floatingFrame` still holds the size the app itself asked for, unless the window was already floating
            var rect = win.floatingFrame
            if let size = policy.explicitSize { rect.size = size }
            if policy.shouldCenter && (placementChanged || !original.shouldCenter) {
                rect.origin = CGPoint(x: round(usable.midX - rect.width * 0.5), y: round(usable.midY - rect.height * 0.5))
            }
            win.floatingFrame = rect
        }
        windows[windowId] = win
        insertWindowIntoWorkspaceTree(windowId: windowId, workspaceId: newWorkspaceId)
        if !isWorkspaceVisible(newWorkspaceId) {
            parkSingleWindow(windowId, on: activeMonitor())
            if focusedWindowId == windowId {
                focusedWindowId = preferredFocusWindow(in: currentActiveWorkspaceId())
            }
        }
        return true
    }

    /// Puts a window back when its app moved or resized it after HyperMac placed it (typical for apps that restore
    /// their own frame just after opening). Limited per layout pass so two size-constrained windows cannot fight forever.
    private func correctFrameDrift(windowId: UInt32) {
        guard let win = windows[windowId], !win.isHiddenOrMinimized,
              dragSession == nil, !isTrackingNativeMouseDrag,
              frameCorrections[windowId, default: 0] < Self.maxFrameCorrections else { return }
        let actual = win.metadata.currentFrame

        if win.isParked {
            // macOS keeps title bars reachable and shifts parked windows upwards, so only X tells whether it escaped
            guard let record = parkedJournal.parkedRecord(for: windowId), actual.minX < record.parkedX - 40 else { return }
            frameCorrections[windowId, default: 0] += 1
            lastFrameCommitAt[windowId] = ProcessInfo.processInfo.systemUptime
            driver.applyPositionOnly(CGPoint(x: record.parkedX, y: record.parkedY), to: windowId, pid: win.metadata.pid)
        } else if win.placement != .floating, isWindowCurrentlyVisible(win), !Self.framesMatch(actual, win.targetFrame) {
            frameCorrections[windowId, default: 0] += 1
            lastFrameCommitAt[windowId] = ProcessInfo.processInfo.systemUptime
            driver.applyFrame(win.targetFrame, to: windowId, pid: win.metadata.pid, isFinalSnap: true)
        }
    }

    /// `true` when reacting to this activation would take the user to another workspace.
    public func activationWouldSwitchWorkspace(windowId: UInt32) -> Bool {
        guard let win = windows[windowId], !win.isHiddenOrMinimized else { return false }
        return !isWorkspaceVisible(win.workspaceId)
    }

    /// Adopts the focus macOS reports if it names another window in plain sight. Never switches workspaces.
    public func syncFocus(toFrontmostWindow windowId: UInt32) {
        guard (windowId != focusedWindowId || isUnmanagedAppFrontmost), dragSession == nil,
              ProcessInfo.processInfo.systemUptime >= suppressExternalFocusUntil,
              let win = windows[windowId], !win.isParked, isWindowCurrentlyVisible(win) else { return }
        if driver.isWindowMinimized(windowId: windowId, pid: win.metadata.pid) == true {
            handleWindowMiniaturized(windowId: windowId, pid: win.metadata.pid)
            return
        }
        isUnmanagedAppFrontmost = false
        focusedWindowId = windowId
        lastFocusedWindowPid = win.metadata.pid
        recordFocusInHistory(windowId: windowId, workspaceId: win.workspaceId)
        if let monId = monitorIdShowing(workspaceId: win.workspaceId) { focusedMonitorId = monId }
        onStateChanged?()
    }

    /// Immediately hides the focus border and re-tiles siblings on frame 0 when a window begins minimizing,
    /// without waiting for Genie animation completion or debounced full AX scans.
    public func handleWindowMiniaturized(windowId: UInt32, pid: Int32) {
        guard var win = windows[windowId] else { return }
        let wasAlreadyMinimized = win.isMinimized
        let wasFocused = (focusedWindowId == windowId)
        let wasVisible = isWorkspaceVisible(win.workspaceId)
        guard !wasAlreadyMinimized || wasFocused else { return }

        win.isMinimized = true
        windows[windowId] = win
        animator.cancel(windowId: windowId)
        if dragSession?.windowId == windowId {
            dragSession = nil
        }
        if wasVisible {
            recentlyClosedVisibleWindowByPid[pid] = ProcessInfo.processInfo.systemUptime + 1.2
            relayoutAllVisibleWorkspaces(animated: true)
            if wasFocused {
                applyLocalFocusFallback(in: currentActiveWorkspaceId(), shouldWarp: false)
            }
        } else if wasFocused {
            applyLocalFocusFallback(in: currentActiveWorkspaceId(), shouldWarp: false)
        }
        persistSessionSnapshot()
        onStateChanged?()
    }

    /// Immediately unmaps a destroyed window on frame 0 when `kAXUIElementDestroyedNotification` names its `CGWindowID`.
    public func handleWindowDestroyed(windowId: UInt32, pid: Int32) {
        guard let existing = windows[windowId] else { return }
        let wasVisible = isWorkspaceVisible(existing.workspaceId)
        let wasFocused = (focusedWindowId == windowId)
        if wasVisible {
            recentlyClosedVisibleWindowByPid[pid] = ProcessInfo.processInfo.systemUptime + 1.2
        }
        if dragSession?.windowId == windowId {
            dragSession = nil
        }
        removeWindowInternal(windowId)
        if wasVisible {
            relayoutAllVisibleWorkspaces(animated: true)
            if wasFocused {
                applyLocalFocusFallback(in: currentActiveWorkspaceId(), shouldWarp: false)
            }
        } else if wasFocused {
            applyLocalFocusFallback(in: currentActiveWorkspaceId(), shouldWarp: false)
        }
        persistSessionSnapshot()
        onStateChanged?()
    }

    /// Called when macOS activates an app with zero focused/unminimized windows (e.g. clicking the Desktop -> Finder,
    /// or right after minimizing an app's only window). Hides stale active yellow borders while keeping layout intact.
    public func handleApplicationActivatedWithNoWindow(pid: Int32) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= suppressExternalFocusUntil else { return }
        if let pending = pendingSpawnWorkspaceByPid[pid], pending.expiresAt >= now {
            return
        }
        // If `focusedWindowId` belongs to this PID and is actually minimized, handle it right away
        if let fid = focusedWindowId, let fwin = windows[fid], fwin.metadata.pid == pid {
            if driver.isWindowMinimized(windowId: fid, pid: pid) == true {
                handleWindowMiniaturized(windowId: fid, pid: pid)
                return
            }
        }
        // If another PID with 0 open windows (e.g. Finder on Desktop click) took focus, dim active border
        let pidHasVisibleManagedWindowHere = windows.values.contains {
            $0.metadata.pid == pid && !$0.isParked && isWindowCurrentlyVisible($0)
        }
        if !pidHasVisibleManagedWindowHere && focusedWindowId != nil && !isUnmanagedAppFrontmost {
            isUnmanagedAppFrontmost = true
            onStateChanged?()
        }
    }

    /// Restores macOS keyboard focus back to HyperMac's currently focused window on the active workspace
    /// (e.g. after dismissing the `Opt+Space` Launcher or `Opt+Shift+Space` Omarchy Menu with `Escape`).
    public func restoreKeyboardFocusToCurrentWindow() {
        isUnmanagedAppFrontmost = false
        if let fid = focusedWindowId, let win = windows[fid], !win.isParked, isWindowCurrentlyVisible(win) {
            focusWindowInternal(fid, shouldWarp: false)
            onStateChanged?()
        } else {
            applyLocalFocusFallback(in: currentActiveWorkspaceId(), shouldWarp: false)
            onStateChanged?()
        }
    }

    public func handleExternalWindowActivated(
        windowId: UInt32,
        pid: Int32,
        source: ExternalFocusSource = .appActivation
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let existingBeforeScan = windows[windowId]

        // Never allow `.axFocusedWindowChanged` or companion `.appActivation` echoes on a still-minimized window
        // to resurrect its border while it sits minimized in the Dock!
        if source != .windowDeminiaturized {
            if driver.isWindowMinimized(windowId: windowId, pid: pid) == true {
                handleWindowMiniaturized(windowId: windowId, pid: pid)
                return
            }
            if source == .axFocusedWindowChanged,
               existingBeforeScan?.isMinimized == true,
               driver.isWindowMinimized(windowId: windowId, pid: pid) != false {
                return
            }
        }

        let isReopeningOrUnknown = (existingBeforeScan == nil)
            || (source == .windowDeminiaturized)
            || ((existingBeforeScan?.isMinimized == true || existingBeforeScan?.isAppHidden == true) && source == .appActivation)

        if !isReopeningOrUnknown && now < suppressExternalFocusUntil {
            // Usually an echo of our own focus change, but it may be a real one: compare with macOS once things settle
            if windowId != focusedWindowId {
                onExternalFocusSuppressed?(suppressExternalFocusUntil - now)
            }
            return
        }

        // Guard against window-close / window-minimize focus bounce:
        // When a user closes or minimizes Chrome on WS 1 while Chrome ALSO has a parked window on WS 3,
        // Chrome immediately shifts AXFocusedWindow to its parked WS 3 window.
        // Never yank the user to another workspace on an intra-app `.axFocusedWindowChanged` to a parked window
        // or right after a window of that same PID closed/minimized on the visible workspace!
        if source != .windowDeminiaturized,
           let existing = existingBeforeScan,
           !existing.isMinimized,
           !isWorkspaceVisible(existing.workspaceId) {
            let pidJustClosedVisibleWin = (recentlyClosedVisibleWindowByPid[pid] ?? 0) >= now
            let pidWasAlreadyActiveHere = (pid == lastFocusedWindowPid)
            let pidStillHasVisibleWindowHere = windows.values.contains {
                $0.metadata.pid == pid && !$0.isHiddenOrMinimized && isWorkspaceVisible($0.workspaceId)
            }

            if source == .axFocusedWindowChanged || pidJustClosedVisibleWin || pidWasAlreadyActiveHere || pidStillHasVisibleWindowHere {
                // Keep the other workspace's window parked, rescan to clean up any closed/minimized window on the current workspace,
                // and stay firmly on the current workspace!
                parkSingleWindow(windowId, on: activeMonitor())
                if let localSamePid = windows.values.first(where: {
                    $0.metadata.pid == pid && !$0.isHiddenOrMinimized && isWorkspaceVisible($0.workspaceId)
                }) {
                    focusWindowInternal(localSamePid.metadata.windowId, shouldWarp: false)
                } else if let nextLocal = preferredFocusWindow(in: currentActiveWorkspaceId()) {
                    focusWindowInternal(nextLocal, shouldWarp: false)
                }
                onRequestImmediateRescan?()
                return
            }
        }

        if windows[windowId] == nil {
            reconcileWindows(driver.scanWindowSnapshot())
        }
        guard var win = windows[windowId] else {
            // An unmanaged window (e.g. native Fullscreen Space, Problem Reporter, Calculator, Quick Look) took focus:
            // suppress the active border on background tiled windows until a managed window regains focus.
            if focusedWindowId != nil && !isUnmanagedAppFrontmost {
                isUnmanagedAppFrontmost = true
                onStateChanged?()
            }
            return
        }

        isUnmanagedAppFrontmost = false
        var needsRelayoutAfterRestore = false
        if win.isAppHidden || win.isMinimized {
            let wasAppHidden = win.isAppHidden
            win.isAppHidden = false
            win.isMinimized = false
            windows[windowId] = win
            needsRelayoutAfterRestore = true

            if wasAppHidden {
                for siblingId in Array(windows.keys) where siblingId != windowId {
                    guard var sib = windows[siblingId], sib.metadata.pid == pid, sib.isAppHidden else { continue }
                    sib.isAppHidden = false
                    windows[siblingId] = sib
                    if !isWorkspaceVisible(sib.workspaceId) {
                        parkSingleWindow(siblingId, on: activeMonitor(), forceReapplyOrigin: true)
                    }
                }
            }
        }

        focusedWindowId = windowId
        lastFocusedWindowPid = win.metadata.pid
        recordFocusInHistory(windowId: windowId, workspaceId: win.workspaceId)

        if win.workspaceId == Self.scratchpadWorkspaceId {
            if !isScratchpadVisible {
                isScratchpadVisible = true
                relayoutAllVisibleWorkspaces(animated: true)
            } else if needsRelayoutAfterRestore {
                relayoutAllVisibleWorkspaces(animated: true)
            }
            if needsRelayoutAfterRestore { persistSessionSnapshot() }
            onStateChanged?()
            return
        }

        // Bug 3 fix: If external focus activates another tiled window on a monocle workspace, switch monocle stage to it
        if win.placement != .floating,
           var ws = workspaces[win.workspaceId],
           ws.monocleMode != .off,
           ws.monocleWindowId != windowId {
            ws.monocleWindowId = windowId
            workspaces[win.workspaceId] = ws
            relayoutAllVisibleWorkspaces(animated: false)
            needsRelayoutAfterRestore = false
        }

        if !isWorkspaceVisible(win.workspaceId) {
            switchWorkspace(to: win.workspaceId)
        } else {
            if needsRelayoutAfterRestore {
                relayoutAllVisibleWorkspaces(animated: true)
                persistSessionSnapshot()
            }
            if let monId = monitorIdShowing(workspaceId: win.workspaceId) {
                focusedMonitorId = monId
            }
            onStateChanged?()
        }
    }

    // MARK: - Dispatch Actions

    public func dispatch(_ action: DispatchAction) {
        switch action {
        case .workspace(let wsId):
            switchWorkspace(to: wsId)
        case .moveToWorkspace(let wsId, let silent):
            moveFocusedWindow(toWorkspace: wsId, followFocus: !silent)
        case .toggleScratchpad:
            toggleScratchpad()
        case .moveToScratchpad:
            moveFocusedWindow(toWorkspace: Self.scratchpadWorkspaceId, followFocus: false)
        case .toggleFloating:
            toggleFocusedFloating()
        case .monocle(let fullBleed):
            toggleMonocle(fullBleed: fullBleed)
        case .moveFocus(let direction):
            moveFocus(in: direction)
        case .swapWindow(let direction):
            swapFocusedWindow(in: direction)
        case .toggleSplit:
            toggleFocusedSplit()
        case .splitRatioDelta(let delta):
            adjustFocusedSplitRatio(delta: delta)
        case .setLayout(let kind):
            setActiveWorkspaceLayout(kind)
        case .cycleLayout:
            let wsId = currentActiveWorkspaceId()
            let current = workspaces[wsId]?.layoutKind ?? config.general.layout
            setActiveWorkspaceLayout(current == .dwindle ? .master : .dwindle)
        case .killActive:
            if let fid = focusedWindowId, let win = windows[fid] {
                recentlyClosedVisibleWindowByPid[win.metadata.pid] = ProcessInfo.processInfo.systemUptime + 1.0
                driver.closeWindow(fid, pid: win.metadata.pid)
            }
        case .restoreParked:
            rescueAllParkedWindows()
        default:
            break
        }
    }

    public func switchWorkspace(to targetWs: Int) {
        guard (1...9).contains(targetWs), !monitors.isEmpty else { return }
        let currentMon = activeMonitor()
        let currentMonId = currentMon.id
        let currentWs = activeWorkspaceByMonitor[currentMonId] ?? 1
        if currentWs == targetWs { return }

        suppressExternalFocusUntil = ProcessInfo.processInfo.systemUptime + 0.25

        if let otherMonId = monitorIdShowing(workspaceId: targetWs), otherMonId != currentMonId {
            activeWorkspaceByMonitor[otherMonId] = currentWs
            activeWorkspaceByMonitor[currentMonId] = targetWs
        } else {
            activeWorkspaceByMonitor[currentMonId] = targetWs
            parkWorkspaceWindows(currentWs, on: currentMon)
        }
        recordLastKnownMonitorWorkspaces()

        relayoutAllVisibleWorkspaces(animated: false)

        isUnmanagedAppFrontmost = false
        applyLocalFocusFallback(in: targetWs, shouldWarp: config.input.cursorWarp)
        persistSessionSnapshot()
        onStateChanged?()
    }

    public func moveFocusedWindow(toWorkspace targetWs: Int, followFocus: Bool) {
        guard (0...9).contains(targetWs),
              !monitors.isEmpty,
              let fid = focusedWindowId,
              var win = windows[fid] else { return }
        let sourceWs = win.workspaceId
        if sourceWs == targetWs { return }
        win.provisionalPolicy = nil

        removeWindowFromWorkspaceTree(windowId: fid, workspaceId: sourceWs)
        win.workspaceId = targetWs
        if targetWs == Self.scratchpadWorkspaceId {
            win.placement = .floating
            let usable = usableMonitorBounds(for: activeMonitor(), fullBleed: false)
            let w = round(usable.width * 0.72)
            let h = round(usable.height * 0.74)
            win.floatingFrame = CGRect(
                x: round(usable.midX - w * 0.5),
                y: round(usable.midY - h * 0.5),
                width: w,
                height: h
            )
        }
        windows[fid] = win
        insertWindowIntoWorkspaceTree(windowId: fid, workspaceId: targetWs)

        // Promote monocle target if moved onto a workspace currently in monocle mode
        if win.placement != .floating,
           var dstWs = workspaces[targetWs],
           dstWs.monocleMode != .off {
            dstWs.monocleWindowId = fid
            workspaces[targetWs] = dstWs
        }

        if targetWs == Self.scratchpadWorkspaceId {
            if !isScratchpadVisible {
                parkSingleWindow(fid, on: activeMonitor())
            }
            applyLocalFocusFallback(in: sourceWs, shouldWarp: false)
            relayoutAllVisibleWorkspaces(animated: true)
        } else if let visibleTargetMonId = monitorIdShowing(workspaceId: targetWs) {
            // Bug 5 fix: Target workspace is ALREADY visible on another monitor!
            // Tile it directly onto that monitor without swapping workspaces between displays.
            relayoutAllVisibleWorkspaces(animated: true)
            if followFocus {
                focusedMonitorId = visibleTargetMonId
                focusWindowInternal(fid, shouldWarp: config.input.cursorWarp)
            } else {
                applyLocalFocusFallback(in: sourceWs, shouldWarp: false)
            }
        } else if followFocus {
            switchWorkspace(to: targetWs)
            focusWindowInternal(fid, shouldWarp: config.input.cursorWarp)
        } else {
            parkSingleWindow(fid, on: activeMonitor())
            applyLocalFocusFallback(in: sourceWs, shouldWarp: false)
            relayoutAllVisibleWorkspaces(animated: true)
        }
        persistSessionSnapshot()
        onStateChanged?()
    }

    public func toggleScratchpad() {
        guard !monitors.isEmpty else { return }
        isScratchpadVisible.toggle()
        let scratchIds = workspaces[Self.scratchpadWorkspaceId]?.orderedWindowIds ?? []
        if isScratchpadVisible {
            relayoutAllVisibleWorkspaces(animated: true)
            if let topScratch = scratchIds.last(where: { windows[$0]?.isHiddenOrMinimized == false }) {
                focusWindowInternal(topScratch, shouldWarp: config.input.cursorWarp)
            }
        } else {
            let mon = activeMonitor()
            for id in scratchIds {
                parkSingleWindow(id, on: mon)
            }
            let activeWs = currentActiveWorkspaceId()
            applyLocalFocusFallback(in: activeWs, shouldWarp: false)
        }
        onStateChanged?()
    }

    public func toggleFocusedFloating() {
        guard let fid = focusedWindowId, var win = windows[fid] else { return }
        win.provisionalPolicy = nil // The user's choice wins over late window rules
        let wsId = win.workspaceId
        if win.placement == .floating {
            win.placement = .tiled
            windows[fid] = win
            insertWindowIntoWorkspaceTree(windowId: fid, workspaceId: wsId)
            if var ws = workspaces[wsId], ws.monocleMode != .off {
                ws.monocleWindowId = fid
                workspaces[wsId] = ws
            }
        } else {
            removeWindowFromWorkspaceTree(windowId: fid, workspaceId: wsId, keepInOrderList: true)
            win.placement = .floating
            let mon = monitorShowingOrActive(for: wsId)
            let usable = usableMonitorBounds(for: mon, fullBleed: false)
            let w = min(max(win.targetFrame.width, 520), usable.width * 0.78)
            let h = min(max(win.targetFrame.height, 380), usable.height * 0.78)
            win.floatingFrame = CGRect(
                x: round(usable.midX - w * 0.5),
                y: round(usable.midY - h * 0.5),
                width: round(w),
                height: round(h)
            )
            windows[fid] = win
        }
        relayoutAllVisibleWorkspaces(animated: true)
        persistSessionSnapshot()
        onStateChanged?()
    }

    public func toggleMonocle(fullBleed: Bool) {
        let wsId = currentActiveWorkspaceId()
        guard var ws = workspaces[wsId], let fid = focusedWindowId, let fwin = windows[fid] else { return }
        // Only non-floating windows act as the monocle backdrop
        let targetMonoId: UInt32
        if fwin.placement == .floating {
            guard let fallbackTiled = ws.orderedWindowIds.last(where: { windows[$0]?.placement != .floating && windows[$0]?.isHiddenOrMinimized == false }) else {
                return
            }
            targetMonoId = fallbackTiled
        } else {
            targetMonoId = fid
        }

        let desiredMode: MonocleMode = fullBleed ? .fullBleed : .barVisible
        if ws.monocleWindowId == targetMonoId && ws.monocleMode == desiredMode {
            ws.monocleWindowId = nil
            ws.monocleMode = .off
        } else {
            ws.monocleWindowId = targetMonoId
            ws.monocleMode = desiredMode
        }
        workspaces[wsId] = ws
        relayoutAllVisibleWorkspaces(animated: false)
        onStateChanged?()
    }

    public func moveFocus(in direction: Direction) {
        let visibleRects = allVisibleWindowFrames()
        guard !visibleRects.isEmpty else { return }
        guard let currentFocus = focusedWindowId, visibleRects[currentFocus] != nil else {
            if let first = visibleRects.keys.sorted().first {
                focusWindowInternal(first, shouldWarp: config.input.cursorWarp)
                onStateChanged?()
            }
            return
        }

        if let targetId = DirectionalNavigator.neighbor(from: currentFocus, in: direction, candidates: visibleRects) {
            focusWindowInternal(targetId, shouldWarp: config.input.cursorWarp)
            onStateChanged?()
            return
        }

        // In monocle mode on a single workspace, allow Left/Up and Right/Down to cycle through tiled windows on that workspace
        if let fwin = windows[currentFocus],
           let ws = workspaces[fwin.workspaceId],
           ws.monocleMode != .off {
            let cyclePool = ws.orderedWindowIds.filter {
                guard let w = windows[$0] else { return false }
                return !w.isHiddenOrMinimized && w.placement != .floating
            }
            if cyclePool.count > 1, let idx = cyclePool.firstIndex(of: currentFocus) {
                // Only cycle internally if there isn't an adjacent monitor in that direction
                if neighborMonitor(from: focusedMonitorId, in: direction) == nil {
                    let step = (direction == .right || direction == .down) ? 1 : -1
                    let nextId = cyclePool[(idx + step + cyclePool.count) % cyclePool.count]
                    focusWindowInternal(nextId, shouldWarp: config.input.cursorWarp)
                    onStateChanged?()
                    return
                }
            }
        }

        if let adjacentMon = neighborMonitor(from: focusedMonitorId, in: direction) {
            focusedMonitorId = adjacentMon.id
            if let wsId = activeWorkspaceByMonitor[adjacentMon.id],
               let winId = preferredFocusWindow(in: wsId) {
                focusWindowInternal(winId, shouldWarp: config.input.cursorWarp)
            }
            onStateChanged?()
        }
    }

    public func swapFocusedWindow(in direction: Direction) {
        guard let fid = focusedWindowId, let focusedWin = windows[fid] else { return }
        let visibleRects = allVisibleWindowFrames()

        if let neighborId = DirectionalNavigator.neighbor(from: fid, in: direction, candidates: visibleRects),
           let neighborWin = windows[neighborId] {
            if focusedWin.workspaceId == neighborWin.workspaceId {
                let wsId = focusedWin.workspaceId
                if var wsState = workspaces[wsId] {
                    wsState.dwindleTree = wsState.dwindleTree?.swapping(fid, neighborId)
                    if let i1 = wsState.orderedWindowIds.firstIndex(of: fid),
                       let i2 = wsState.orderedWindowIds.firstIndex(of: neighborId) {
                        wsState.orderedWindowIds.swapAt(i1, i2)
                    }
                    workspaces[wsId] = wsState
                }
                relayoutAllVisibleWorkspaces(animated: true)
                persistSessionSnapshot()
                onStateChanged?()
                return
            } else {
                // Cross-monitor directional move (no workspace swap!)
                moveFocusedWindow(toWorkspace: neighborWin.workspaceId, followFocus: true)
                return
            }
        }

        // Bug 5 fix: Cross-monitor move onto an empty adjacent display (do NOT pre-set focusedMonitorId before moving!)
        if let adjacentMon = neighborMonitor(from: focusedMonitorId, in: direction),
           let targetWs = activeWorkspaceByMonitor[adjacentMon.id] {
            moveFocusedWindow(toWorkspace: targetWs, followFocus: true)
        }
    }

    public func toggleFocusedSplit() {
        let wsId = currentActiveWorkspaceId()
        guard let fid = focusedWindowId, var wsState = workspaces[wsId] else { return }
        wsState.dwindleTree = wsState.dwindleTree?.togglingSplit(around: fid)
        workspaces[wsId] = wsState
        relayoutAllVisibleWorkspaces(animated: true)
        onStateChanged?()
    }

    public func adjustFocusedSplitRatio(delta: Double) {
        let wsId = currentActiveWorkspaceId()
        guard let fid = focusedWindowId, var ws = workspaces[wsId] else { return }
        switch ws.layoutKind {
        case .dwindle:
            ws.dwindleTree = ws.dwindleTree?.adjustingRatio(around: fid, delta: delta)
            workspaces[wsId] = ws
        case .master:
            config.master.mfact = min(max(config.master.mfact + delta, 0.2), 0.8)
        }
        relayoutAllVisibleWorkspaces(animated: true)
        onStateChanged?()
    }

    public func setActiveWorkspaceLayout(_ kind: LayoutKind) {
        let wsId = currentActiveWorkspaceId()
        explicitWorkspaceLayouts.insert(wsId)
        workspaces[wsId]?.layoutKind = kind
        relayoutAllVisibleWorkspaces(animated: true)
        persistSessionSnapshot()
        onStateChanged?()
    }

    public func persistSessionSnapshot() {
        guard !windows.isEmpty else { return }
        var monitorNameBindings: [String: Int] = [:]
        for mon in monitors {
            if let ws = activeWorkspaceByMonitor[mon.id] {
                monitorNameBindings[mon.name] = ws
            }
        }
        var layouts: [Int: LayoutKind] = [:]
        for (wsId, wsState) in workspaces {
            layouts[wsId] = wsState.layoutKind
        }

        var savedList: [SavedWindowAssignment] = []
        for wsId in 0...9 {
            let ordered = workspaces[wsId]?.orderedWindowIds ?? []
            for (idx, wid) in ordered.enumerated() {
                guard let win = windows[wid] else { continue }
                savedList.append(SavedWindowAssignment(
                    windowId: wid,
                    bundleId: win.metadata.bundleId,
                    appName: win.metadata.appName,
                    rawTitle: win.metadata.title,
                    workspaceId: win.workspaceId,
                    placement: win.placement,
                    floatingFrame: win.floatingFrame,
                    orderIndex: idx
                ))
            }
        }

        sessionStore.save(WorkspaceSessionSnapshot(
            activeWorkspaceByMonitorName: monitorNameBindings,
            workspaceLayouts: layouts,
            focusedWindowId: focusedWindowId,
            windows: savedList
        ))
    }

    // MARK: - Mouse Focus & Interactive Drag (`Left-Opt + LMB / RMB`)

    public func handleMouseHover(at quartzPoint: CGPoint) {
        guard config.input.followMouse, dragSession == nil else { return }
        if let hitId = hitTestVisibleWindow(at: quartzPoint), hitId != focusedWindowId {
            focusWindowInternal(hitId, shouldWarp: false)
            onStateChanged?()
        }
    }

    public func beginMouseDrag(action: MouseDragAction, at quartzPoint: CGPoint) {
        guard let targetId = hitTestVisibleWindow(at: quartzPoint) ?? focusedWindowId,
              let win = windows[targetId] else { return }
        if targetId != focusedWindowId {
            focusWindowInternal(targetId, shouldWarp: false)
        }
        dragSession = ActiveDragSession(
            windowId: targetId,
            action: action,
            startMouseQuartz: quartzPoint,
            lastMouseQuartz: quartzPoint,
            initialWindowFrame: win.targetFrame
        )
        onStateChanged?()
    }

    public func updateMouseDrag(at quartzPoint: CGPoint) {
        guard var session = dragSession, var win = windows[session.windowId] else { return }
        let totalDX = quartzPoint.x - session.startMouseQuartz.x
        let totalDY = quartzPoint.y - session.startMouseQuartz.y
        let stepDX = quartzPoint.x - session.lastMouseQuartz.x
        let stepDY = quartzPoint.y - session.lastMouseQuartz.y
        session.lastMouseQuartz = quartzPoint
        dragSession = session

        switch (session.action, win.placement) {
        case (.moveWindow, .floating):
            var moved = session.initialWindowFrame
            moved.origin.x += totalDX
            moved.origin.y += totalDY
            win.floatingFrame = moved
            win.targetFrame = moved
            windows[session.windowId] = win
            animator.cancel(windowId: session.windowId)
            driver.applyFrame(moved, to: session.windowId, pid: win.metadata.pid, isFinalSnap: false)
            onStateChanged?()

        case (.resizeWindow, .floating):
            var resized = session.initialWindowFrame
            resized.size.width = max(180, resized.width + totalDX)
            resized.size.height = max(140, resized.height + totalDY)
            win.floatingFrame = resized
            win.targetFrame = resized
            windows[session.windowId] = win
            animator.cancel(windowId: session.windowId)
            driver.applyFrame(resized, to: session.windowId, pid: win.metadata.pid, isFinalSnap: false)
            onStateChanged?()

        case (.moveWindow, .tiled):
            if let overId = hitTestVisibleWindow(at: quartzPoint),
               overId != session.windowId,
               let overWin = windows[overId],
               overWin.placement == .tiled,
               overWin.workspaceId == win.workspaceId {
                let wsId = win.workspaceId
                if var wsState = workspaces[wsId] {
                    wsState.dwindleTree = wsState.dwindleTree?.swapping(session.windowId, overId)
                    if let i1 = wsState.orderedWindowIds.firstIndex(of: session.windowId),
                       let i2 = wsState.orderedWindowIds.firstIndex(of: overId) {
                        wsState.orderedWindowIds.swapAt(i1, i2)
                    }
                    workspaces[wsId] = wsState
                }
                relayoutAllVisibleWorkspaces(animated: true)
                onStateChanged?()
            }

        case (.resizeWindow, .tiled):
            let wsId = win.workspaceId
            let mon = monitorShowingOrActive(for: wsId)
            let dxRatio = Double(stepDX / max(300, mon.frame.width))
            let dyRatio = Double(stepDY / max(300, mon.frame.height))
            if abs(dxRatio) > 0.001 {
                if workspaces[wsId]?.layoutKind == .master {
                    config.master.mfact = min(max(config.master.mfact + dxRatio, 0.2), 0.8)
                } else if var wsState = workspaces[wsId] {
                    wsState.dwindleTree = wsState.dwindleTree?.adjustingRatio(
                        around: session.windowId,
                        delta: dxRatio,
                        preferredAxis: .horizontal
                    )
                    workspaces[wsId] = wsState
                }
            }
            if abs(dyRatio) > 0.001, var wsState = workspaces[wsId] {
                wsState.dwindleTree = wsState.dwindleTree?.adjustingRatio(
                    around: session.windowId,
                    delta: dyRatio,
                    preferredAxis: .vertical
                )
                workspaces[wsId] = wsState
            }
            relayoutAllVisibleWorkspaces(animated: false)
            onStateChanged?()

        default:
            break
        }
    }

    public func endMouseDrag() {
        if let session = dragSession, let win = windows[session.windowId] {
            driver.applyFrame(win.targetFrame, to: session.windowId, pid: win.metadata.pid, isFinalSnap: true)
        }
        dragSession = nil
        persistSessionSnapshot()
        onStateChanged?()
    }

    /// Toggles 120 Hz live window-bounds tracking during a native macOS titlebar drag or window-edge resize.
    public func setNativeMouseDragActive(_ active: Bool) {
        guard isTrackingNativeMouseDrag != active else { return }
        isTrackingNativeMouseDrag = active
        if !active, let fid = focusedWindowId, var win = windows[fid], !win.isParked, !win.isHiddenOrMinimized {
            if let finalLiveRect = driver.queryLiveWindowFrame(windowId: fid, pid: win.metadata.pid) {
                if win.placement == .floating {
                    if !Self.framesMatch(finalLiveRect, win.floatingFrame) {
                        win.floatingFrame = finalLiveRect
                        win.targetFrame = finalLiveRect
                        windows[fid] = win
                        persistSessionSnapshot()
                    }
                } else if !Self.framesMatch(finalLiveRect, win.targetFrame) {
                    // Only re-tile when the window actually moved/resized (never on plain mouse text selection or scrollbars!)
                    relayoutAllVisibleWorkspaces(animated: true)
                }
            }
        }
        onStateChanged?()
    }

    /// Called when macOS enforces a minimum/maximum window size constraint different from the target tile size
    /// (e.g. Preview.app's ~725pt toolbar inside a 660pt right column): widens that column's split ratio and repositions
    /// ALL panes in the tree—including `windowId` itself—so every tile in the column aligns flush left & right.
    public func handleObservedActualFrame(windowId: UInt32, requestedFrame: CGRect? = nil, actualFrame: CGRect) {
        guard var win = windows[windowId], !win.isParked, !win.isHiddenOrMinimized else { return }
        // The layout moved on since this frame was requested (several windows opening in a row): comparing the old size
        // with the new target would look like a size limit and skew the split ratios.
        if let requestedFrame, !Self.framesMatch(requestedFrame, win.targetFrame) { return }

        if win.placement == .floating {
            win.floatingFrame = actualFrame
            win.targetFrame = actualFrame
            windows[windowId] = win
            onStateChanged?()
            return
        }

        if case .sideDock = win.placement {
            win.targetFrame = actualFrame
            if actualFrame.height > 40 {
                win.naturalAspectRatio = min(max(actualFrame.width / actualFrame.height, 0.30), 1.60)
            }
            windows[windowId] = win
            onStateChanged?()
            return
        }

        guard win.placement == .tiled else { return }
        let widthExcess = actualFrame.width - win.targetFrame.width
        let heightExcess = actualFrame.height - win.targetFrame.height
        let wsId = win.workspaceId

        if (widthExcess > 4.0 || heightExcess > 4.0), var ws = workspaces[wsId] {
            let mon = monitorShowingOrActive(for: wsId)
            let usable = usableMonitorBounds(for: mon, fullBleed: false)
            let gapsOut = CGFloat(config.general.gapsOut)
            let gapsIn = CGFloat(config.general.gapsIn)
            let canvas = usable.insetBy(dx: gapsOut, dy: gapsOut)
            let availableW = max(300.0, canvas.width - gapsIn * 2.0)
            let availableH = max(240.0, canvas.height - gapsIn * 2.0)

            var didAdjustTree = false

            if ws.layoutKind == .dwindle, var tree = ws.dwindleTree {
                if widthExcess > 4.0 {
                    let ratioBump = Double((widthExcess + 2.0) / availableW)
                    if ratioBump > 0.004 && ratioBump < 0.40 {
                        let nextTree = tree.adjustingRatio(around: windowId, delta: ratioBump, preferredAxis: .horizontal)
                        if nextTree != tree {
                            tree = nextTree
                            didAdjustTree = true
                        }
                    }
                }
                if heightExcess > 4.0 {
                    let ratioBump = Double((heightExcess + 2.0) / availableH)
                    if ratioBump > 0.004 && ratioBump < 0.40 {
                        let nextTree = tree.adjustingRatio(around: windowId, delta: ratioBump, preferredAxis: .vertical)
                        if nextTree != tree {
                            tree = nextTree
                            didAdjustTree = true
                        }
                    }
                }
                if didAdjustTree {
                    ws.dwindleTree = tree
                    workspaces[wsId] = ws
                }
            } else if ws.layoutKind == .master, widthExcess > 4.0 {
                let isMaster = (ws.orderedWindowIds.first == windowId)
                let delta = Double((widthExcess + 2.0) / availableW) * (isMaster ? 1.0 : -1.0)
                let nextMfact = min(max(config.master.mfact + delta, 0.20), 0.80)
                if abs(nextMfact - config.master.mfact) > 0.004 {
                    config.master.mfact = nextMfact
                    didAdjustTree = true
                }
            }

            if didAdjustTree {
                var tiledIds: [UInt32] = []
                var sideDocks: [SideDockItem] = []
                for wid in ws.orderedWindowIds {
                    guard let w = windows[wid], !w.isHiddenOrMinimized else { continue }
                    switch w.placement {
                    case .tiled:
                        tiledIds.append(wid)
                    case .sideDock(let dir):
                        sideDocks.append(SideDockItem(windowId: wid, side: dir, aspectRatio: w.naturalAspectRatio))
                    default:
                        break
                    }
                }
                var activeTree = ws.dwindleTree
                if let root = activeTree {
                    for id in root.allWindowIds where !tiledIds.contains(id) {
                        activeTree = activeTree?.removing(id)
                    }
                }
                let newFrames = LayoutSolver.solveWorkspace(
                    usableBounds: usable,
                    layoutKind: ws.layoutKind,
                    dwindleRoot: activeTree,
                    orderedTiledIds: tiledIds,
                    sideDockItems: sideDocks,
                    config: config
                )
                // Reposition ALL tiled panes—INCLUDING `windowId` itself (`isFinalSnap: false` avoids recursive readback loops)
                // so `windowId` shifts cleanly to the widened column's `minX` and aligns flush with its column siblings!
                for (id, rect) in newFrames {
                    if var w = windows[id], !w.isParked {
                        animator.cancel(windowId: id)
                        w.targetFrame = rect
                        windows[id] = w
                        lastFrameCommitAt[id] = ProcessInfo.processInfo.systemUptime
                        driver.applyFrame(rect, to: id, pid: w.metadata.pid, isFinalSnap: false)
                    }
                }
                onStateChanged?()
                return
            }
        }

        // Fallback when split ratio is already at limit: clamp X/Y inward so window stays inside canvas
        let mon = monitorShowingOrActive(for: wsId)
        let clamped = ensureRectOnConnectedMonitors(actualFrame, preferredMonitor: mon)
        if clamped.origin != actualFrame.origin {
            driver.applyPositionOnly(clamped.origin, to: windowId, pid: win.metadata.pid)
        }
        win.targetFrame = clamped
        windows[windowId] = win
        onStateChanged?()
    }

    // MARK: - 120 Hz Display Frame Step

    public func tickAnimations(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (
        activeWindowFrame: CGRect?,
        activeIsFloating: Bool,
        inactiveTiledFrames: [CGRect],
        floatingOccluderFrames: [CGRect],
        activeOccluderFrames: [CGRect]
    ) {
        let (interpolated, completed) = animator.step(at: now)
        for (wid, rect) in interpolated {
            if let win = windows[wid], !win.isParked && !win.isHiddenOrMinimized {
                driver.applyFrame(rect, to: wid, pid: win.metadata.pid, isFinalSnap: false)
            }
        }
        for (wid, rect) in completed {
            if let win = windows[wid], !win.isParked && !win.isHiddenOrMinimized {
                lastFrameCommitAt[wid] = ProcessInfo.processInfo.systemUptime
                driver.applyFrame(rect, to: wid, pid: win.metadata.pid, isFinalSnap: true)
            }
        }

        // 120 Hz live tracking while the user natively drags/resizes a window (e.g. moving a floating game window by its titlebar)
        if isTrackingNativeMouseDrag,
           let fid = focusedWindowId,
           var fwin = windows[fid],
           !fwin.isParked,
           !fwin.isHiddenOrMinimized,
           let liveRect = driver.queryLiveWindowFrame(windowId: fid, pid: fwin.metadata.pid),
           isSubstantiallyVisibleOnMonitors(liveRect),
           !Self.framesMatch(liveRect, fwin.targetFrame) {
            fwin.targetFrame = liveRect
            if fwin.placement == .floating {
                fwin.floatingFrame = liveRect
            }
            windows[fid] = fwin
        }

        let liveScene = driver.queryLiveVisibleScene()
        var activeFrame: CGRect?
        var activeFloats = false
        var inactiveFrames: [CGRect] = []
        var floatingOccluders: [CGRect] = []
        var activeOccluders: [CGRect] = []

        for (wid, win) in windows where !win.isParked && !win.isHiddenOrMinimized && isWindowCurrentlyVisible(win) {
            let animRect = interpolated[wid]
            let renderRect: CGRect

            if let liveScene {
                // WindowServer truth: if the window is no longer drawn on screen (minimized, closed, hidden, ordered-out),
                // drop its border immediately on frame 0 without waiting for any async AX scan!
                guard let liveBounds = liveScene.boundsByWindowId[wid] else {
                    continue
                }
                let isInSettleWindow = (now - (lastFrameCommitAt[wid] ?? -10.0)) < Self.frameSettleTime
                if let animRect {
                    renderRect = animRect
                } else if dragSession?.windowId == wid {
                    renderRect = win.targetFrame
                } else if isInSettleWindow && !isTrackingNativeMouseDrag && !isSubstantiallyVisibleOnMonitors(liveBounds) {
                    // Freshly unparked window whose async AX move is still in flight (~5ms): render at targetFrame without flashing corner
                    renderRect = win.targetFrame
                } else if isSubstantiallyVisibleOnMonitors(liveBounds) {
                    // Hug the exact real WindowServer pixels (handles terminal cell-grid rounding, Simulator bezels & size limits)
                    renderRect = liveBounds
                } else {
                    continue
                }
            } else {
                renderRect = animRect ?? win.targetFrame
            }

            if win.placement == .floating {
                floatingOccluders.append(renderRect)
            }
            if wid == focusedWindowId && !isUnmanagedAppFrontmost {
                activeFrame = renderRect
                activeFloats = (win.placement == .floating)
            } else if win.placement != .floating {
                inactiveFrames.append(renderRect)
            }
        }

        if let liveScene {
            let visibleSceneEntries = liveScene.orderedEntries.filter { entry in
                if windows[entry.windowId]?.isParked == true { return false }
                return isSubstantiallyVisibleOnMonitors(entry.bounds)
            }

            if !isUnmanagedAppFrontmost,
               let fid = focusedWindowId,
               activeFrame != nil,
               let activeEntryIdx = visibleSceneEntries.firstIndex(where: { $0.windowId == fid }) {
                // Only windows genuinely ABOVE the active window in WindowServer compositing order clip the active border!
                // A floating window buried BEHIND a raised tiled window will never punch a hole in the tiled window's border.
                for idx in 0..<activeEntryIdx {
                    activeOccluders.append(visibleSceneEntries[idx].bounds)
                    if activeOccluders.count == 8 { break }
                }
            }

            // Also include any foreground unmanaged windows (e.g. Problem Reporter, Quick Look, Save sheets) in inactive occluders
            for entry in visibleSceneEntries {
                if windows[entry.windowId] == nil || entry.windowId == focusedWindowId || windows[entry.windowId]?.placement == .floating {
                    if !floatingOccluders.contains(where: { Self.framesMatch($0, entry.bounds) }) {
                        floatingOccluders.append(entry.bounds)
                    }
                    if floatingOccluders.count >= 8 { break }
                }
            }
        }

        return (activeFrame, activeFloats, inactiveFrames, floatingOccluders, activeOccluders)
    }

    private func isSubstantiallyVisibleOnMonitors(_ rect: CGRect) -> Bool {
        guard !monitors.isEmpty else { return rect.width >= 40 && rect.height >= 40 }
        for mon in monitors {
            let inter = rect.intersection(mon.frame)
            if !inter.isNull && inter.width >= 16 && inter.height >= 16 {
                return true
            }
        }
        return false
    }

    // MARK: - Layout & Parking Implementation

    public func relayoutAllVisibleWorkspaces(animated: Bool) {
        guard !monitors.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        frameCorrections.removeAll()

        for monitor in monitors {
            guard let wsId = activeWorkspaceByMonitor[monitor.id],
                  var ws = workspaces[wsId] else { continue }

            // Monocle mode handling (Bug 3 fix: floating dialogs stay visible on top; invalid monocle target auto-recovers)
            // (kept untouched while its window is merely on another macOS Space)
            if ws.monocleMode != .off, ws.monocleWindowId.flatMap({ windows[$0]?.isOnOtherSpace }) != true {
                var validMonoId = ws.monocleWindowId
                if let mid = validMonoId,
                   (windows[mid] == nil || windows[mid]?.workspaceId != wsId || windows[mid]?.isHiddenOrMinimized == true || windows[mid]?.placement == .floating) {
                    validMonoId = ws.orderedWindowIds.last(where: {
                        guard let w = windows[$0] else { return false }
                        return !w.isHiddenOrMinimized && w.placement != .floating
                    })
                    ws.monocleWindowId = validMonoId
                    if validMonoId == nil {
                        ws.monocleMode = .off
                    }
                    workspaces[wsId] = ws
                }

                if let monoId = validMonoId, ws.monocleMode != .off {
                    let fullBleed = (ws.monocleMode == .fullBleed)
                    let monoBounds = usableMonitorBounds(for: monitor, fullBleed: fullBleed)
                    let inset = fullBleed ? 0.0 : CGFloat(config.general.gapsOut)
                    let target = monoBounds.insetBy(dx: inset, dy: inset).integral
                    commitWindowTarget(windowId: monoId, target: target, animated: animated, now: now)

                    for otherId in ws.orderedWindowIds where otherId != monoId {
                        guard var otherWin = windows[otherId], !otherWin.isHiddenOrMinimized else { continue }
                        if otherWin.placement == .floating {
                            let safeFloat = ensureRectOnConnectedMonitors(otherWin.floatingFrame, preferredMonitor: monitor)
                            otherWin.floatingFrame = safeFloat
                            windows[otherId] = otherWin
                            commitWindowTarget(windowId: otherId, target: safeFloat, animated: animated, now: now)
                        } else {
                            parkSingleWindow(otherId, on: monitor)
                        }
                    }
                    continue
                }
            }

            let usable = usableMonitorBounds(for: monitor, fullBleed: false)
            var tiledIds: [UInt32] = []
            var sideDocks: [SideDockItem] = []

            for wid in ws.orderedWindowIds {
                guard var win = windows[wid], !win.isHiddenOrMinimized else { continue }
                switch win.placement {
                case .tiled:
                    tiledIds.append(wid)
                case .sideDock(let dir):
                    sideDocks.append(SideDockItem(windowId: wid, side: dir, aspectRatio: win.naturalAspectRatio))
                case .floating:
                    let safeFloat = ensureRectOnConnectedMonitors(win.floatingFrame, preferredMonitor: monitor)
                    win.floatingFrame = safeFloat
                    windows[wid] = win
                    commitWindowTarget(windowId: wid, target: safeFloat, animated: animated, now: now)
                case .unmanaged:
                    break
                }
            }

            // Build active dwindle subtree omitting temporarily Cmd+H hidden apps
            var activeTree = ws.dwindleTree
            if let root = activeTree {
                for id in root.allWindowIds where !tiledIds.contains(id) {
                    activeTree = activeTree?.removing(id)
                }
            }

            let solved = LayoutSolver.solveWorkspace(
                usableBounds: usable,
                layoutKind: ws.layoutKind,
                dwindleRoot: activeTree,
                orderedTiledIds: tiledIds,
                sideDockItems: sideDocks,
                config: config
            )

            for (wid, rect) in solved {
                commitWindowTarget(windowId: wid, target: rect, animated: animated, now: now)
            }
        }

        if isScratchpadVisible, let scratchWs = workspaces[Self.scratchpadWorkspaceId] {
            let mon = activeMonitor()
            for wid in scratchWs.orderedWindowIds {
                if var win = windows[wid], !win.isHiddenOrMinimized {
                    let safeFloat = ensureRectOnConnectedMonitors(win.floatingFrame, preferredMonitor: mon)
                    win.floatingFrame = safeFloat
                    windows[wid] = win
                    commitWindowTarget(windowId: wid, target: safeFloat, animated: animated, now: now)
                }
            }
        }
    }

    private func commitWindowTarget(windowId: UInt32, target: CGRect, animated: Bool, now: TimeInterval) {
        guard var win = windows[windowId] else { return }
        let wasParked = win.isParked
        let previousFrame = win.targetFrame
        win.isParked = false
        win.targetFrame = target
        windows[windowId] = win
        parkedJournal.markUnparked(windowId: windowId)

        // Bug 2 fix: Only defer to `animator` when `animator.animate(...)` actually starts a non-zero track!
        let startedTrack = animated
            && !wasParked
            && !previousFrame.equalTo(target)
            && animator.animate(windowId: windowId, from: previousFrame, to: target, now: now, config: config)

        if !startedTrack {
            animator.cancel(windowId: windowId)
            lastFrameCommitAt[windowId] = ProcessInfo.processInfo.systemUptime
            driver.applyFrame(target, to: windowId, pid: win.metadata.pid, isFinalSnap: true)
        }
    }

    private func parkWorkspaceWindows(_ wsId: Int, on monitor: MonitorDescriptor) {
        guard let ws = workspaces[wsId] else { return }
        for wid in ws.orderedWindowIds {
            parkSingleWindow(wid, on: monitor)
        }
    }

    private func parkSingleWindow(_ windowId: UInt32, on monitor: MonitorDescriptor, forceReapplyOrigin: Bool = false) {
        guard var win = windows[windowId] else { return }
        animator.cancel(windowId: windowId)
        let parkOrigin = CGPoint(x: monitor.frame.maxX - 1.0, y: monitor.frame.maxY - 1.0)
        if !win.isParked || forceReapplyOrigin {
            let rawOriginal = parkedJournal.parkedRecord(for: windowId)?.originalFrame ?? win.targetFrame
            let safeOriginal = monitors.isEmpty
                ? rawOriginal
                : ensureRectOnConnectedMonitors(rawOriginal, preferredMonitor: monitor)
            win.targetFrame = safeOriginal
            win.isParked = true
            windows[windowId] = win
            parkedJournal.recordParked(ParkedWindowRecord(
                windowId: windowId,
                pid: win.metadata.pid,
                workspaceId: win.workspaceId,
                originalFrame: safeOriginal,
                parkedOrigin: parkOrigin
            ))
        }
        lastFrameCommitAt[windowId] = ProcessInfo.processInfo.systemUptime
        driver.applyPositionOnly(parkOrigin, to: windowId, pid: win.metadata.pid)
    }

    // MARK: - Tree & Query Helpers

    private func insertWindowIntoWorkspaceTree(windowId: UInt32, workspaceId: Int) {
        guard var ws = workspaces[workspaceId], let win = windows[windowId] else { return }
        if !ws.orderedWindowIds.contains(windowId) {
            ws.orderedWindowIds.append(windowId)
        }
        if win.placement == .tiled {
            let mon = monitorShowingOrActive(for: workspaceId)
            let bounds = usableMonitorBounds(for: mon, fullBleed: false)
            if let root = ws.dwindleTree {
                // Prefer splitting the focused visible tile, or the most recent visible tile on that workspace (never a minimized leaf)
                let visibleAnchor: UInt32? = {
                    if let fid = focusedWindowId, let fw = windows[fid], !fw.isHiddenOrMinimized, fw.workspaceId == workspaceId, root.contains(fid) {
                        return fid
                    }
                    if let mru = ws.focusHistory.last(where: { id in
                        id != windowId && root.contains(id) && (windows[id]?.isHiddenOrMinimized == false)
                    }) {
                        return mru
                    }
                    return ws.orderedWindowIds.last(where: { id in
                        id != windowId && root.contains(id) && (windows[id]?.isHiddenOrMinimized == false)
                    })
                }()
                ws.dwindleTree = root.inserting(
                    windowId,
                    near: visibleAnchor,
                    in: bounds,
                    defaultRatio: config.dwindle.defaultSplitRatio,
                    forceSplit: config.dwindle.forceSplit
                )
            } else {
                ws.dwindleTree = .leaf(windowId)
            }
        }
        workspaces[workspaceId] = ws
    }

    private func removeWindowFromWorkspaceTree(windowId: UInt32, workspaceId: Int, keepInOrderList: Bool = false) {
        guard var ws = workspaces[workspaceId] else { return }
        if !keepInOrderList {
            ws.orderedWindowIds.removeAll { $0 == windowId }
            ws.focusHistory.removeAll { $0 == windowId }
        }
        ws.dwindleTree = ws.dwindleTree?.removing(windowId)
        if ws.monocleWindowId == windowId {
            ws.monocleWindowId = ws.focusHistory.last(where: {
                guard let w = windows[$0] else { return false }
                return !w.isHiddenOrMinimized && w.placement != .floating
            }) ?? ws.orderedWindowIds.last(where: {
                guard let w = windows[$0] else { return false }
                return !w.isHiddenOrMinimized && w.placement != .floating
            })
            if ws.monocleWindowId == nil {
                ws.monocleMode = .off
            }
        }
        if ws.lastFocusedWindowId == windowId {
            ws.lastFocusedWindowId = ws.focusHistory.last ?? ws.orderedWindowIds.last
        }
        workspaces[workspaceId] = ws
    }

    private func recordFocusInHistory(windowId: UInt32, workspaceId: Int) {
        guard var ws = workspaces[workspaceId] else { return }
        ws.focusHistory.removeAll { $0 == windowId }
        ws.focusHistory.append(windowId)
        ws.lastFocusedWindowId = windowId
        workspaces[workspaceId] = ws
    }

    private func applyLocalFocusFallback(in workspaceId: Int, shouldWarp: Bool) {
        if let next = preferredFocusWindow(in: workspaceId) {
            focusWindowInternal(next, shouldWarp: shouldWarp)
        } else {
            focusedWindowId = nil
            lastFocusedWindowPid = nil
            if isWorkspaceVisible(workspaceId) {
                onActiveWorkspaceBecameEmpty?()
            }
        }
    }

    private func removeWindowInternal(_ windowId: UInt32) {
        animator.cancel(windowId: windowId)
        lastFrameCommitAt.removeValue(forKey: windowId)
        frameCorrections.removeValue(forKey: windowId)
        if let win = windows[windowId] {
            // Remember assignment in runtime session cache in case the window was only transiently hidden
            let idx = workspaces[win.workspaceId]?.orderedWindowIds.firstIndex(of: windowId) ?? 0
            sessionStore.rememberRuntimeWindow(SavedWindowAssignment(
                windowId: windowId,
                bundleId: win.metadata.bundleId,
                appName: win.metadata.appName,
                rawTitle: win.metadata.title,
                workspaceId: win.workspaceId,
                placement: win.placement,
                floatingFrame: win.floatingFrame,
                orderIndex: idx
            ))
        }
        parkedJournal.markUnparked(windowId: windowId)
        guard let win = windows.removeValue(forKey: windowId) else { return }
        removeWindowFromWorkspaceTree(windowId: windowId, workspaceId: win.workspaceId)
        if focusedWindowId == windowId {
            focusedWindowId = preferredFocusWindow(in: currentActiveWorkspaceId())
        }
    }

    private func focusWindowInternal(_ windowId: UInt32, shouldWarp: Bool) {
        guard let win = windows[windowId], !win.isHiddenOrMinimized else { return }
        isUnmanagedAppFrontmost = false
        focusedWindowId = windowId
        lastFocusedWindowPid = win.metadata.pid
        recordFocusInHistory(windowId: windowId, workspaceId: win.workspaceId)

        // Bug 3 fix: Focusing a non-floating window on a monocle workspace promotes it onto the monocle stage
        if win.placement != .floating,
           var ws = workspaces[win.workspaceId],
           ws.monocleMode != .off,
           ws.monocleWindowId != windowId {
            ws.monocleWindowId = windowId
            workspaces[win.workspaceId] = ws
            relayoutAllVisibleWorkspaces(animated: false)
        }

        if let monId = monitorIdShowing(workspaceId: win.workspaceId) {
            focusedMonitorId = monId
        }
        suppressExternalFocusUntil = ProcessInfo.processInfo.systemUptime + 0.20
        let targetFrame = windows[windowId]?.targetFrame ?? win.targetFrame
        let center = shouldWarp ? CGPoint(x: targetFrame.midX, y: targetFrame.midY) : nil
        driver.focusWindow(windowId, pid: win.metadata.pid, warpCursorTo: center)
    }

    public func focusSpecificWindow(_ windowId: UInt32) {
        guard let win = windows[windowId] else { return }
        suppressExternalFocusUntil = ProcessInfo.processInfo.systemUptime + 0.45
        if win.workspaceId == Self.scratchpadWorkspaceId {
            if !isScratchpadVisible { isScratchpadVisible = true }
            relayoutAllVisibleWorkspaces(animated: true)
        } else if !isWorkspaceVisible(win.workspaceId) {
            switchWorkspace(to: win.workspaceId)
        }
        focusWindowInternal(windowId, shouldWarp: config.input.cursorWarp)
        suppressExternalFocusUntil = ProcessInfo.processInfo.systemUptime + 0.45
        onStateChanged?()
    }

    public func usableMonitorBounds(for monitor: MonitorDescriptor, fullBleed: Bool) -> CGRect {
        if fullBleed || !config.bar.enabled {
            return monitor.frame
        }
        let topBarReservation = max(CGFloat(config.bar.height), monitor.notchSafeTopInset)
        return CGRect(
            x: monitor.frame.minX,
            y: monitor.frame.minY + topBarReservation,
            width: monitor.frame.width,
            height: max(200, monitor.frame.height - topBarReservation)
        )
    }

    public func currentActiveWorkspaceId() -> Int {
        guard !monitors.isEmpty else { return 1 }
        return activeWorkspaceByMonitor[activeMonitor().id] ?? 1
    }

    /// Bug 7 fix: Safe monitor lookup that never force-indexes `monitors[0]` when `monitors` is empty.
    public func activeMonitor() -> MonitorDescriptor {
        monitors.first(where: { $0.id == focusedMonitorId }) ?? monitors.first ?? Self.fallbackMonitor
    }

    public func monitorIdShowing(workspaceId: Int) -> UInt32? {
        activeWorkspaceByMonitor.first(where: { $0.value == workspaceId })?.key
    }

    public func isWorkspaceVisible(_ workspaceId: Int) -> Bool {
        if workspaceId == Self.scratchpadWorkspaceId { return isScratchpadVisible }
        return monitorIdShowing(workspaceId: workspaceId) != nil
    }

    private func isWindowCurrentlyVisible(_ win: ManagedWindow) -> Bool {
        guard !win.isHiddenOrMinimized, isWorkspaceVisible(win.workspaceId) else { return false }
        if let ws = workspaces[win.workspaceId], ws.monocleMode != .off, let monoId = ws.monocleWindowId {
            return win.placement == .floating || win.metadata.windowId == monoId
        }
        return true
    }

    private func recordLastKnownMonitorWorkspaces() {
        for mon in monitors {
            if let ws = activeWorkspaceByMonitor[mon.id] {
                lastKnownWorkspaceByMonitorId[mon.id] = ws
                lastKnownWorkspaceByMonitorName[mon.name] = ws
            }
        }
    }

    /// Ensures `rect` lies visibly on a connected monitor; if its center/body was on an unplugged display,
    /// clamps and remaps `rect` onto `preferredMonitor`'s usable bounds so windows never restore or float off-screen.
    public func ensureRectOnConnectedMonitors(_ rect: CGRect, preferredMonitor: MonitorDescriptor) -> CGRect {
        guard !monitors.isEmpty else { return rect }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        for mon in monitors {
            if mon.frame.contains(center) {
                let overlap = rect.intersection(mon.frame)
                if !overlap.isNull && overlap.width >= min(80, rect.width) && overlap.height >= min(60, rect.height) {
                    return rect
                }
            }
        }
        let usable = usableMonitorBounds(for: preferredMonitor, fullBleed: false)
        let insetUsable = usable.insetBy(dx: CGFloat(config.general.gapsOut), dy: CGFloat(config.general.gapsOut))
        let bounds = (insetUsable.width >= 120 && insetUsable.height >= 100) ? insetUsable : usable
        let w = min(max(rect.width, 120), bounds.width)
        let h = min(max(rect.height, 90), bounds.height)
        let x = min(max(rect.minX, bounds.minX), max(bounds.minX, bounds.maxX - w))
        let y = min(max(rect.minY, bounds.minY), max(bounds.minY, bounds.maxY - h))
        return CGRect(x: round(x), y: round(y), width: round(w), height: round(h))
    }

    private func monitorShowingOrActive(for workspaceId: Int) -> MonitorDescriptor {
        if let monId = monitorIdShowing(workspaceId: workspaceId),
           let mon = monitors.first(where: { $0.id == monId }) {
            return mon
        }
        return activeMonitor()
    }

    private func monitorContaining(rect: CGRect) -> MonitorDescriptor? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return monitors.first(where: { $0.frame.contains(center) })
    }

    private func neighborMonitor(from monId: UInt32, in direction: Direction) -> MonitorDescriptor? {
        guard monitors.count > 1 else { return nil }
        let candidates = Dictionary(uniqueKeysWithValues: monitors.map { ($0.id, $0.frame) })
        guard let targetId = DirectionalNavigator.neighbor(from: monId, in: direction, candidates: candidates) else {
            return nil
        }
        return monitors.first(where: { $0.id == targetId })
    }

    private func preferredFocusWindow(in workspaceId: Int) -> UInt32? {
        guard let ws = workspaces[workspaceId] else { return nil }
        if ws.monocleMode != .off, let monoId = ws.monocleWindowId,
           let w = windows[monoId], !w.isHiddenOrMinimized {
            return monoId
        }
        // Hyprland-style MRU focus fallback (`refocusLastWindow`): walk focus history from most recent to oldest
        for candidateId in ws.focusHistory.reversed() {
            if let w = windows[candidateId], !w.isHiddenOrMinimized, isWindowCurrentlyVisible(w) {
                return candidateId
            }
        }
        if let last = ws.lastFocusedWindowId,
           let w = windows[last], !w.isHiddenOrMinimized, isWindowCurrentlyVisible(w) {
            return last
        }
        return ws.orderedWindowIds.last(where: {
            guard let w = windows[$0] else { return false }
            return !w.isHiddenOrMinimized && (ws.monocleMode == .off || w.placement == .floating || $0 == ws.monocleWindowId)
        })
    }

    private func allVisibleWindowFrames() -> [UInt32: CGRect] {
        var out: [UInt32: CGRect] = [:]
        for (wid, win) in windows where !win.isParked && !win.isHiddenOrMinimized && isWindowCurrentlyVisible(win) {
            out[wid] = win.targetFrame
        }
        return out
    }

    private func hitTestVisibleWindow(at quartzPoint: CGPoint) -> UInt32? {
        for (_, win) in windows where win.placement == .floating && !win.isParked && !win.isHiddenOrMinimized && isWindowCurrentlyVisible(win) {
            if win.targetFrame.contains(quartzPoint) { return win.metadata.windowId }
        }
        for (_, win) in windows where win.placement != .floating && !win.isParked && !win.isHiddenOrMinimized && isWindowCurrentlyVisible(win) {
            if win.targetFrame.contains(quartzPoint) { return win.metadata.windowId }
        }
        return nil
    }

    // MARK: - DTO Snapshots for Top Bar & `hypermacctl`

    public func monitorDTOs() -> [MonitorInfoDTO] {
        monitors.map { mon in
            MonitorInfoDTO(
                id: mon.id,
                name: mon.name,
                width: mon.frame.width,
                height: mon.frame.height,
                x: mon.frame.origin.x,
                y: mon.frame.origin.y,
                activeWorkspaceId: activeWorkspaceByMonitor[mon.id] ?? 1,
                focused: mon.id == focusedMonitorId,
                hasNotch: mon.hasNotch
            )
        }
    }

    public func workspaceDTOs() -> [WorkspaceInfoDTO] {
        let fallbackMonId = monitors.first(where: { $0.id == focusedMonitorId })?.id ?? monitors.first?.id ?? 0
        return (1...9).compactMap { wsId in
            guard let ws = workspaces[wsId] else { return nil }
            let monId = monitorIdShowing(workspaceId: wsId) ?? fallbackMonId
            let activeCount = ws.orderedWindowIds.filter { windows[$0]?.isMinimized == false }.count
            return WorkspaceInfoDTO(
                id: wsId,
                monitorId: monId,
                windowCount: activeCount,
                layout: ws.layoutKind.rawValue,
                hasMonocle: ws.monocleMode != .off
            )
        }
    }

    public func clientDTOs() -> [ClientInfoDTO] {
        windows.values
            .sorted(by: { $0.metadata.windowId < $1.metadata.windowId })
            .map { win in
                let isDock: Bool
                if case .sideDock = win.placement { isDock = true } else { isDock = false }
                return ClientInfoDTO(
                    windowId: win.metadata.windowId,
                    pid: win.metadata.pid,
                    appName: win.metadata.appName,
                    bundleId: win.metadata.bundleId,
                    title: win.metadata.title,
                    workspaceId: win.workspaceId,
                    floating: win.placement == .floating,
                    sideDocked: isDock,
                    focused: win.metadata.windowId == focusedWindowId,
                    x: win.targetFrame.origin.x,
                    y: win.targetFrame.origin.y,
                    width: win.targetFrame.width,
                    height: win.targetFrame.height
                )
            }
    }

    public func focusedClientDTO() -> ClientInfoDTO? {
        guard let fid = focusedWindowId else { return nil }
        return clientDTOs().first(where: { $0.windowId == fid })
    }
}
