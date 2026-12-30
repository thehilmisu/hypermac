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

    public init(
        metadata: WindowMetadata,
        workspaceId: Int,
        placement: WindowPlacementMode,
        targetFrame: CGRect,
        floatingFrame: CGRect,
        naturalAspectRatio: CGFloat,
        isParked: Bool = false
    ) {
        self.metadata = metadata
        self.workspaceId = workspaceId
        self.placement = placement
        self.targetFrame = targetFrame
        self.floatingFrame = floatingFrame
        self.naturalAspectRatio = naturalAspectRatio
        self.isParked = isParked
    }
}

public struct WorkspaceState: Equatable, Sendable {
    public var id: Int
    public var layoutKind: LayoutKind
    public var dwindleTree: DwindleNode?
    public var orderedWindowIds: [UInt32] = []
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

    public private(set) var config: HyperConfig
    public private(set) var monitors: [MonitorDescriptor] = []
    /// Maps `monitorId -> activeWorkspaceId (1...9)`.
    public private(set) var activeWorkspaceByMonitor: [UInt32: Int] = [:]
    public private(set) var focusedMonitorId: UInt32 = 0
    public private(set) var focusedWindowId: UInt32?
    public private(set) var isScratchpadVisible: Bool = false

    public private(set) var workspaces: [Int: WorkspaceState] = [:]
    public private(set) var windows: [UInt32: ManagedWindow] = [:]

    public let animator = WindowAnimator()
    public let parkedJournal: ParkedWindowJournal
    private let driver: WindowDriverProtocol
    private var suppressExternalFocusUntil: TimeInterval = 0

    // Mouse interactive drag state
    private struct ActiveDragSession {
        var windowId: UInt32
        var action: MouseDragAction
        var startMouseQuartz: CGPoint
        var lastMouseQuartz: CGPoint
        var initialWindowFrame: CGRect
    }
    private var dragSession: ActiveDragSession?

    public var onStateChanged: (() -> Void)?

    public init(
        config: HyperConfig,
        driver: WindowDriverProtocol,
        parkedJournal: ParkedWindowJournal = ParkedWindowJournal()
    ) {
        self.config = config
        self.driver = driver
        self.parkedJournal = parkedJournal

        for wsId in 0...9 {
            workspaces[wsId] = WorkspaceState(id: wsId, layoutKind: config.general.layout)
        }
    }

    // MARK: - Monitor & Config Lifecycle

    public func updateMonitors(_ newMonitors: [MonitorDescriptor]) {
        guard !newMonitors.isEmpty else { return }
        self.monitors = newMonitors

        var usedWorkspaces = Set<Int>()
        var updatedBindings: [UInt32: Int] = [:]

        for monitor in newMonitors {
            if let existing = activeWorkspaceByMonitor[monitor.id], !usedWorkspaces.contains(existing) {
                updatedBindings[monitor.id] = existing
                usedWorkspaces.insert(existing)
            } else {
                let nextFree = (1...9).first { !usedWorkspaces.contains($0) } ?? 1
                updatedBindings[monitor.id] = nextFree
                usedWorkspaces.insert(nextFree)
            }
        }
        activeWorkspaceByMonitor = updatedBindings

        if !newMonitors.contains(where: { $0.id == focusedMonitorId }) {
            focusedMonitorId = newMonitors[0].id
        }
        relayoutAllVisibleWorkspaces(animated: false)
    }

    public func applyConfig(_ newConfig: HyperConfig) {
        let layoutChanged = (newConfig.general.layout != self.config.general.layout)
        self.config = newConfig
        if layoutChanged {
            for wsId in 0...9 {
                workspaces[wsId]?.layoutKind = newConfig.general.layout
            }
        }
        relayoutAllVisibleWorkspaces(animated: true)
    }

    /// Restores any leftover parked windows found in `~/.local/state/hypermac/parked.json` from a prior crash.
    public func recoverStaleParkedWindowsIfNeeded(liveService: LiveAXWindowService? = nil) {
        let stale = parkedJournal.loadStaleRecords()
        guard !stale.isEmpty else { return }
        for record in stale {
            if let liveService {
                liveService.restoreFrameSynchronously(record.originalFrame, windowId: record.windowId, pid: record.pid)
            } else {
                driver.applyFrame(record.originalFrame, to: record.windowId, pid: record.pid, isFinalSnap: true)
            }
        }
        parkedJournal.clear()
    }

    /// Synchronously unparks every currently parked window (invoked on normal quit or SIGINT/SIGTERM).
    public func restoreAllParkedWindowsOnExit(liveService: LiveAXWindowService? = nil) {
        let records = parkedJournal.currentParkedRecords()
        for record in records {
            if let liveService {
                liveService.restoreFrameSynchronously(record.originalFrame, windowId: record.windowId, pid: record.pid)
            } else {
                driver.applyFrame(record.originalFrame, to: record.windowId, pid: record.pid, isFinalSnap: true)
            }
        }
        for id in windows.keys {
            windows[id]?.isParked = false
        }
        parkedJournal.clear()
    }

    // MARK: - Window Discovery & Reconciliation

    public func reconcileWindows(_ discovered: [WindowMetadata]) {
        guard !monitors.isEmpty else { return }
        let discoveredMap = Dictionary(uniqueKeysWithValues: discovered.map { ($0.windowId, $0) })

        // 1. Remove destroyed or newly-fullscreened unmanaged windows
        let existingIds = Array(windows.keys)
        var structuralChange = false

        for wid in existingIds {
            guard let freshMeta = discoveredMap[wid] else {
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
            windows[wid]?.metadata = freshMeta
        }

        // 2. Insert newly discovered windows
        for meta in discovered where windows[meta.windowId] == nil {
            let policy = WindowRuleMatcher.resolve(for: meta, rules: config.windowRules)
            guard policy.placement != .unmanaged else { continue }

            let mon = monitorContaining(rect: meta.currentFrame) ?? activeMonitor()
            let defaultWs = activeWorkspaceByMonitor[mon.id] ?? 1
            let assignedWs = policy.targetWorkspace ?? defaultWs

            var floatRect = meta.currentFrame
            if let explicitSize = policy.explicitSize {
                floatRect.size = explicitSize
            }
            if policy.shouldCenter || policy.placement == .floating {
                if policy.shouldCenter {
                    let usable = usableMonitorBounds(for: mon, fullBleed: false)
                    floatRect.origin = CGPoint(
                        x: round(usable.midX - floatRect.width * 0.5),
                        y: round(usable.midY - floatRect.height * 0.5)
                    )
                }
            }

            let aspect = meta.currentFrame.height > 10
                ? (meta.currentFrame.width / meta.currentFrame.height)
                : 0.48

            let managed = ManagedWindow(
                metadata: meta,
                workspaceId: assignedWs,
                placement: policy.placement,
                targetFrame: floatRect,
                floatingFrame: floatRect,
                naturalAspectRatio: aspect,
                isParked: false
            )
            windows[meta.windowId] = managed
            insertWindowIntoWorkspaceTree(windowId: meta.windowId, workspaceId: assignedWs)
            if focusedWindowId == nil || isWorkspaceVisible(assignedWs) {
                focusedWindowId = meta.windowId
                workspaces[assignedWs]?.lastFocusedWindowId = meta.windowId
            }
            structuralChange = true
        }

        if structuralChange {
            relayoutAllVisibleWorkspaces(animated: true)
            onStateChanged?()
        }
    }

    public func handleExternalWindowActivated(windowId: UInt32, pid: Int32) {
        if ProcessInfo.processInfo.systemUptime < suppressExternalFocusUntil {
            return
        }
        guard let win = windows[windowId] else {
            // Might be a brand-new window; scan immediately
            reconcileWindows(driver.scanManageableWindows())
            return
        }

        focusedWindowId = windowId
        if win.workspaceId == Self.scratchpadWorkspaceId {
            if !isScratchpadVisible {
                isScratchpadVisible = true
                relayoutAllVisibleWorkspaces(animated: true)
            }
            onStateChanged?()
            return
        }

        // Per Round 2 A1: External focus (Cmd+Tab / notification click) switches display to that window's workspace!
        if !isWorkspaceVisible(win.workspaceId) {
            switchWorkspace(to: win.workspaceId)
        } else if let monId = monitorIdShowing(workspaceId: win.workspaceId) {
            focusedMonitorId = monId
            workspaces[win.workspaceId]?.lastFocusedWindowId = windowId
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
                driver.closeWindow(fid, pid: win.metadata.pid)
            }
        case .restoreParked:
            restoreAllParkedWindowsOnExit()
            relayoutAllVisibleWorkspaces(animated: false)
        default:
            break
        }
    }

    public func switchWorkspace(to targetWs: Int) {
        guard (1...9).contains(targetWs), !monitors.isEmpty else { return }
        let currentMonId = activeMonitor().id
        let currentWs = activeWorkspaceByMonitor[currentMonId] ?? 1
        if currentWs == targetWs { return }

        suppressExternalFocusUntil = ProcessInfo.processInfo.systemUptime + 0.25

        // Hyprland multi-monitor rule: if another monitor currently displays `targetWs`, swap workspaces between them!
        if let otherMonId = monitorIdShowing(workspaceId: targetWs), otherMonId != currentMonId {
            activeWorkspaceByMonitor[otherMonId] = currentWs
            activeWorkspaceByMonitor[currentMonId] = targetWs
        } else {
            activeWorkspaceByMonitor[currentMonId] = targetWs
            parkWorkspaceWindows(currentWs, on: activeMonitor())
        }

        relayoutAllVisibleWorkspaces(animated: false) // 0ms instant workspace switch

        // Restore focus on target workspace
        if let nextFocus = preferredFocusWindow(in: targetWs) {
            focusWindowInternal(nextFocus, shouldWarp: config.input.cursorWarp)
        } else {
            focusedWindowId = nil
        }
        onStateChanged?()
    }

    public func moveFocusedWindow(toWorkspace targetWs: Int, followFocus: Bool) {
        guard (0...9).contains(targetWs),
              let fid = focusedWindowId,
              var win = windows[fid] else { return }
        let sourceWs = win.workspaceId
        if sourceWs == targetWs { return }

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

        if targetWs == Self.scratchpadWorkspaceId {
            if !isScratchpadVisible {
                parkSingleWindow(fid, on: activeMonitor())
            }
            focusedWindowId = preferredFocusWindow(in: sourceWs)
            if let next = focusedWindowId {
                focusWindowInternal(next, shouldWarp: false)
            }
            relayoutAllVisibleWorkspaces(animated: true)
        } else if followFocus {
            switchWorkspace(to: targetWs)
            focusWindowInternal(fid, shouldWarp: config.input.cursorWarp)
        } else {
            if !isWorkspaceVisible(targetWs) {
                parkSingleWindow(fid, on: activeMonitor())
            }
            focusedWindowId = preferredFocusWindow(in: sourceWs)
            if let next = focusedWindowId {
                focusWindowInternal(next, shouldWarp: false)
            }
            relayoutAllVisibleWorkspaces(animated: true)
        }
        onStateChanged?()
    }

    public func toggleScratchpad() {
        isScratchpadVisible.toggle()
        let scratchIds = workspaces[Self.scratchpadWorkspaceId]?.orderedWindowIds ?? []
        if isScratchpadVisible {
            relayoutAllVisibleWorkspaces(animated: true)
            if let topScratch = scratchIds.last {
                focusWindowInternal(topScratch, shouldWarp: config.input.cursorWarp)
            }
        } else {
            let mon = activeMonitor()
            for id in scratchIds {
                parkSingleWindow(id, on: mon)
            }
            let activeWs = currentActiveWorkspaceId()
            if let next = preferredFocusWindow(in: activeWs) {
                focusWindowInternal(next, shouldWarp: false)
            }
        }
        onStateChanged?()
    }

    public func toggleFocusedFloating() {
        guard let fid = focusedWindowId, var win = windows[fid] else { return }
        let wsId = win.workspaceId
        if win.placement == .floating {
            win.placement = .tiled
            windows[fid] = win
            insertWindowIntoWorkspaceTree(windowId: fid, workspaceId: wsId)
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
        onStateChanged?()
    }

    public func toggleMonocle(fullBleed: Bool) {
        let wsId = currentActiveWorkspaceId()
        guard var ws = workspaces[wsId], let fid = focusedWindowId else { return }
        let desiredMode: MonocleMode = fullBleed ? .fullBleed : .barVisible
        if ws.monocleWindowId == fid && ws.monocleMode == desiredMode {
            ws.monocleWindowId = nil
            ws.monocleMode = .off
        } else {
            ws.monocleWindowId = fid
            ws.monocleMode = desiredMode
        }
        workspaces[wsId] = ws
        // 0ms instant monocle per Round 4 A2
        relayoutAllVisibleWorkspaces(animated: false)
        onStateChanged?()
    }

    public func moveFocus(in direction: Direction) {
        let visibleRects = allVisibleWindowFrames()
        guard !visibleRects.isEmpty else { return }
        guard let currentFocus = focusedWindowId, visibleRects[currentFocus] != nil else {
            if let first = visibleRects.keys.first {
                focusWindowInternal(first, shouldWarp: config.input.cursorWarp)
            }
            return
        }

        if let targetId = DirectionalNavigator.neighbor(from: currentFocus, in: direction, candidates: visibleRects) {
            focusWindowInternal(targetId, shouldWarp: config.input.cursorWarp)
            onStateChanged?()
        } else if let adjacentMon = neighborMonitor(from: focusedMonitorId, in: direction) {
            // Focus empty adjacent monitor if no windows are on it yet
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
                onStateChanged?()
                return
            } else {
                // Cross-monitor directional move!
                moveFocusedWindow(toWorkspace: neighborWin.workspaceId, followFocus: true)
                return
            }
        }

        // Cross-monitor move onto an empty adjacent display
        if let adjacentMon = neighborMonitor(from: focusedMonitorId, in: direction),
           let targetWs = activeWorkspaceByMonitor[adjacentMon.id] {
            focusedMonitorId = adjacentMon.id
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
        guard let fid = focusedWindowId, let ws = workspaces[wsId] else { return }
        switch ws.layoutKind {
        case .dwindle:
            workspaces[wsId]?.dwindleTree = ws.dwindleTree?.adjustingRatio(around: fid, delta: delta)
        case .master:
            config.master.mfact = min(max(config.master.mfact + delta, 0.2), 0.8)
        }
        relayoutAllVisibleWorkspaces(animated: true)
        onStateChanged?()
    }

    public func setActiveWorkspaceLayout(_ kind: LayoutKind) {
        let wsId = currentActiveWorkspaceId()
        workspaces[wsId]?.layoutKind = kind
        relayoutAllVisibleWorkspaces(animated: true)
        onStateChanged?()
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

        case (.resizeWindow, .floating):
            var resized = session.initialWindowFrame
            resized.size.width = max(180, resized.width + totalDX)
            resized.size.height = max(140, resized.height + totalDY)
            win.floatingFrame = resized
            win.targetFrame = resized
            windows[session.windowId] = win
            animator.cancel(windowId: session.windowId)
            driver.applyFrame(resized, to: session.windowId, pid: win.metadata.pid, isFinalSnap: false)

        case (.moveWindow, .tiled):
            // Swap tiled node live when cursor enters another tiled window's rect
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

        default:
            break
        }
    }

    public func endMouseDrag() {
        if let session = dragSession, let win = windows[session.windowId] {
            driver.applyFrame(win.targetFrame, to: session.windowId, pid: win.metadata.pid, isFinalSnap: true)
        }
        dragSession = nil
        onStateChanged?()
    }

    // MARK: - 120 Hz Display Frame Step

    /// Called by the 120 Hz display link tick to advance bezier window animations and return live frames for Metal border rendering.
    public func tickAnimations(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (
        activeWindowFrame: CGRect?,
        inactiveTiledFrames: [CGRect]
    ) {
        let (interpolated, completed) = animator.step(at: now)
        for (wid, rect) in interpolated {
            if let win = windows[wid], !win.isParked {
                driver.applyFrame(rect, to: wid, pid: win.metadata.pid, isFinalSnap: false)
            }
        }
        for (wid, rect) in completed {
            if let win = windows[wid], !win.isParked {
                driver.applyFrame(rect, to: wid, pid: win.metadata.pid, isFinalSnap: true)
            }
        }

        var activeFrame: CGRect?
        var inactiveFrames: [CGRect] = []

        for (wid, win) in windows where !win.isParked && isWindowCurrentlyVisible(win) {
            let liveRect = interpolated[wid] ?? win.targetFrame
            if wid == focusedWindowId {
                activeFrame = liveRect
            } else if win.placement != .floating {
                inactiveFrames.append(liveRect)
            }
        }
        return (activeFrame, inactiveFrames)
    }

    // MARK: - Layout & Parking Implementation

    public func relayoutAllVisibleWorkspaces(animated: Bool) {
        let now = ProcessInfo.processInfo.systemUptime

        for monitor in monitors {
            guard let wsId = activeWorkspaceByMonitor[monitor.id],
                  let ws = workspaces[wsId] else { continue }

            // Monocle short-circuit
            if ws.monocleMode != .off,
               let monoId = ws.monocleWindowId,
               let monoWin = windows[monoId],
               monoWin.workspaceId == wsId {
                let fullBleed = (ws.monocleMode == .fullBleed)
                let monoBounds = usableMonitorBounds(for: monitor, fullBleed: fullBleed)
                let inset = fullBleed ? 0.0 : CGFloat(config.general.gapsOut)
                let target = monoBounds.insetBy(dx: inset, dy: inset).integral
                commitWindowTarget(windowId: monoId, target: target, animated: animated, now: now)
                // Park other windows on this monocle workspace cleanly so nothing peeks behind transparent terminals
                for otherId in ws.orderedWindowIds where otherId != monoId {
                    parkSingleWindow(otherId, on: monitor)
                }
                continue
            }

            let usable = usableMonitorBounds(for: monitor, fullBleed: false)
            var tiledIds: [UInt32] = []
            var sideDocks: [SideDockItem] = []

            for wid in ws.orderedWindowIds {
                guard let win = windows[wid] else { continue }
                switch win.placement {
                case .tiled:
                    tiledIds.append(wid)
                case .sideDock(let dir):
                    sideDocks.append(SideDockItem(windowId: wid, side: dir, aspectRatio: win.naturalAspectRatio))
                case .floating:
                    commitWindowTarget(windowId: wid, target: win.floatingFrame, animated: animated, now: now)
                case .unmanaged:
                    break
                }
            }

            let solved = LayoutSolver.solveWorkspace(
                usableBounds: usable,
                layoutKind: ws.layoutKind,
                dwindleRoot: ws.dwindleTree,
                orderedTiledIds: tiledIds,
                sideDockItems: sideDocks,
                config: config
            )

            for (wid, rect) in solved {
                commitWindowTarget(windowId: wid, target: rect, animated: animated, now: now)
            }
        }

        // Scratchpad floating windows if visible
        if isScratchpadVisible, let scratchWs = workspaces[Self.scratchpadWorkspaceId] {
            for wid in scratchWs.orderedWindowIds {
                if let win = windows[wid] {
                    commitWindowTarget(windowId: wid, target: win.floatingFrame, animated: animated, now: now)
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

        if animated && !wasParked && !previousFrame.equalTo(target) {
            animator.animate(windowId: windowId, from: previousFrame, to: target, now: now, config: config)
        } else {
            animator.cancel(windowId: windowId)
            driver.applyFrame(target, to: windowId, pid: win.metadata.pid, isFinalSnap: true)
        }
    }

    private func parkWorkspaceWindows(_ wsId: Int, on monitor: MonitorDescriptor) {
        guard let ws = workspaces[wsId] else { return }
        for wid in ws.orderedWindowIds {
            parkSingleWindow(wid, on: monitor)
        }
    }

    private func parkSingleWindow(_ windowId: UInt32, on monitor: MonitorDescriptor) {
        guard var win = windows[windowId] else { return }
        animator.cancel(windowId: windowId)
        let parkOrigin = CGPoint(x: monitor.frame.maxX - 1.0, y: monitor.frame.maxY - 1.0)
        if !win.isParked {
            win.isParked = true
            windows[windowId] = win
            parkedJournal.recordParked(ParkedWindowRecord(
                windowId: windowId,
                pid: win.metadata.pid,
                workspaceId: win.workspaceId,
                originalFrame: win.targetFrame,
                parkedOrigin: parkOrigin
            ))
        }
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
                ws.dwindleTree = root.inserting(
                    windowId,
                    near: focusedWindowId,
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
        }
        ws.dwindleTree = ws.dwindleTree?.removing(windowId)
        if ws.monocleWindowId == windowId {
            ws.monocleWindowId = nil
            ws.monocleMode = .off
        }
        if ws.lastFocusedWindowId == windowId {
            ws.lastFocusedWindowId = ws.orderedWindowIds.last
        }
        workspaces[workspaceId] = ws
    }

    private func removeWindowInternal(_ windowId: UInt32) {
        animator.cancel(windowId: windowId)
        parkedJournal.markUnparked(windowId: windowId)
        guard let win = windows.removeValue(forKey: windowId) else { return }
        removeWindowFromWorkspaceTree(windowId: windowId, workspaceId: win.workspaceId)
        if focusedWindowId == windowId {
            focusedWindowId = preferredFocusWindow(in: currentActiveWorkspaceId())
        }
    }

    private func focusWindowInternal(_ windowId: UInt32, shouldWarp: Bool) {
        guard let win = windows[windowId] else { return }
        focusedWindowId = windowId
        workspaces[win.workspaceId]?.lastFocusedWindowId = windowId
        if let monId = monitorIdShowing(workspaceId: win.workspaceId) {
            focusedMonitorId = monId
        }
        suppressExternalFocusUntil = ProcessInfo.processInfo.systemUptime + 0.20
        let center = shouldWarp ? CGPoint(x: win.targetFrame.midX, y: win.targetFrame.midY) : nil
        driver.focusWindow(windowId, pid: win.metadata.pid, warpCursorTo: center)
    }

    public func focusSpecificWindow(_ windowId: UInt32) {
        guard let win = windows[windowId] else { return }
        if win.workspaceId == Self.scratchpadWorkspaceId {
            if !isScratchpadVisible { isScratchpadVisible = true }
            relayoutAllVisibleWorkspaces(animated: true)
        } else if !isWorkspaceVisible(win.workspaceId) {
            switchWorkspace(to: win.workspaceId)
        }
        focusWindowInternal(windowId, shouldWarp: config.input.cursorWarp)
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
        activeWorkspaceByMonitor[activeMonitor().id] ?? 1
    }

    public func activeMonitor() -> MonitorDescriptor {
        monitors.first(where: { $0.id == focusedMonitorId }) ?? monitors[0]
    }

    public func monitorIdShowing(workspaceId: Int) -> UInt32? {
        activeWorkspaceByMonitor.first(where: { $0.value == workspaceId })?.key
    }

    public func isWorkspaceVisible(_ workspaceId: Int) -> Bool {
        if workspaceId == Self.scratchpadWorkspaceId { return isScratchpadVisible }
        return monitorIdShowing(workspaceId: workspaceId) != nil
    }

    private func isWindowCurrentlyVisible(_ win: ManagedWindow) -> Bool {
        guard isWorkspaceVisible(win.workspaceId) else { return false }
        if let ws = workspaces[win.workspaceId], ws.monocleMode != .off, let monoId = ws.monocleWindowId {
            return win.metadata.windowId == monoId
        }
        return true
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
        if let last = ws.lastFocusedWindowId, windows[last] != nil {
            return last
        }
        return ws.orderedWindowIds.last(where: { windows[$0] != nil })
    }

    private func allVisibleWindowFrames() -> [UInt32: CGRect] {
        var out: [UInt32: CGRect] = [:]
        for (wid, win) in windows where !win.isParked && isWindowCurrentlyVisible(win) {
            out[wid] = win.targetFrame
        }
        return out
    }

    private func hitTestVisibleWindow(at quartzPoint: CGPoint) -> UInt32? {
        // Check floating/scratchpad windows first, then tiled
        for (_, win) in windows where win.placement == .floating && !win.isParked && isWindowCurrentlyVisible(win) {
            if win.targetFrame.contains(quartzPoint) { return win.metadata.windowId }
        }
        for (_, win) in windows where win.placement != .floating && !win.isParked && isWindowCurrentlyVisible(win) {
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
        (1...9).compactMap { wsId in
            guard let ws = workspaces[wsId] else { return nil }
            let monId = monitorIdShowing(workspaceId: wsId) ?? activeMonitor().id
            return WorkspaceInfoDTO(
                id: wsId,
                monitorId: monId,
                windowCount: ws.orderedWindowIds.count,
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
