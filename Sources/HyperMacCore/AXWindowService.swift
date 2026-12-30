import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowId: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Converts between Quartz/Accessibility top-left screen coordinates and AppKit bottom-left screen coordinates.
public enum ScreenCoordinateConverter {
    public static func primaryDisplayHeight() -> CGFloat {
        let primaryScreen = NSScreen.screens.first {
            $0.frame.origin.x == 0 && $0.frame.origin.y == 0
        } ?? NSScreen.screens.first
        return primaryScreen?.frame.height ?? CGFloat(CGDisplayPixelsHigh(CGMainDisplayID()))
    }

    public static func appKitToQuartz(_ rect: CGRect, primaryHeight: CGFloat = primaryDisplayHeight()) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func quartzToAppKit(_ rect: CGRect, primaryHeight: CGFloat = primaryDisplayHeight()) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func appKitPointToQuartz(_ point: CGPoint, primaryHeight: CGFloat = primaryDisplayHeight()) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }
}

public struct WindowScanResult: Equatable, Sendable {
    public var windows: [WindowMetadata]
    /// Running apps currently hidden by the user (`Cmd+H`). Their windows & workspace assignments must be preserved!
    public var hiddenPids: Set<Int32>
    /// Running apps that timed out or failed to answer AX IPC on this scan. Their windows must not be dropped!
    public var unresponsivePids: Set<Int32>
    /// Individual window IDs whose AX attribute reads timed out halfway through a scan.
    public var unresponsiveWindowIds: Set<UInt32>
    /// Window IDs currently minimized to the Dock (`AXMinimized == true`).
    public var minimizedWindowIds: Set<UInt32>

    public init(
        windows: [WindowMetadata],
        hiddenPids: Set<Int32> = [],
        unresponsivePids: Set<Int32> = [],
        unresponsiveWindowIds: Set<UInt32> = [],
        minimizedWindowIds: Set<UInt32> = []
    ) {
        self.windows = windows
        self.hiddenPids = hiddenPids
        self.unresponsivePids = unresponsivePids
        self.unresponsiveWindowIds = unresponsiveWindowIds
        self.minimizedWindowIds = minimizedWindowIds
    }
}

public protocol WindowDriverProtocol: AnyObject {
    func isAccessibilityTrusted(prompt: Bool) -> Bool
    func scanManageableWindows() -> [WindowMetadata]
    func scanWindowSnapshot() -> WindowScanResult
    func queryLiveWindowFrame(windowId: UInt32, pid: Int32) -> CGRect?
    func applyFrame(_ frame: CGRect, to windowId: UInt32, pid: Int32, isFinalSnap: Bool)
    func applyPositionOnly(_ origin: CGPoint, to windowId: UInt32, pid: Int32)
    func focusWindow(_ windowId: UInt32, pid: Int32, warpCursorTo center: CGPoint?)
    func closeWindow(_ windowId: UInt32, pid: Int32)
}

public extension WindowDriverProtocol {
    func scanWindowSnapshot() -> WindowScanResult {
        WindowScanResult(windows: scanManageableWindows())
    }

    func queryLiveWindowFrame(windowId: UInt32, pid: Int32) -> CGRect? {
        nil
    }
}

public enum ExternalFocusSource: Equatable, Sendable {
    case appActivation
    case axFocusedWindowChanged
    case windowDeminiaturized
}

public final class LiveAXWindowService: WindowDriverProtocol {
    public var onWindowsChanged: (() -> Void)?
    public var onExternalWindowFocused: ((UInt32, Int32, ExternalFocusSource) -> Void)?
    /// Fired after a final frame snap when macOS clamped the window to a minimum/maximum size different from `target`.
    public var onActualFrameCommitted: ((UInt32, CGRect) -> Void)?

    private var elementByWindowId: [UInt32: AXUIElement] = [:]
    private var observersByPid: [Int32: AXObserver] = [:]
    private var perPidQueues: [Int32: DispatchQueue] = [:]
    private var pendingFrames: [UInt32: CGRect] = [:]
    private var inFlightWindows: Set<UInt32> = []
    private var laggyPids: Set<Int32> = []

    /// Dedicated off-main-thread scanner queue so slow/frozen apps never stall UI or keyboard input.
    private let scanQueue = DispatchQueue(label: "com.hypermac.ax-scanner", qos: .userInitiated)
    private var pendingScanWorkItem: DispatchWorkItem?
    private var lastObservedLayer0Ids: Set<UInt32> = []
    private let lock = NSLock()
    private let ownPid = ProcessInfo.processInfo.processIdentifier

    public init() {}

    /// Ultra-cheap (~50µs, zero AX IPC) WindowServer check detecting windows opened or closed in the background
    /// by CLI tools (e.g. `open image.png` in Preview) without waiting for user clicks.
    public func hasLayer0WindowSetChanged() -> Bool {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        var currentIds = Set<UInt32>()
        for entry in infoList {
            let layer = entry[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  pid != ownPid,
                  let wid = entry[kCGWindowNumber as String] as? UInt32 else { continue }
            if let bDict = entry[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: bDict),
               rect.width >= 120, rect.height >= 90 {
                currentIds.insert(wid)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if currentIds != lastObservedLayer0Ids {
            lastObservedLayer0Ids = currentIds
            return true
        }
        return false
    }

    public func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [key: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public func startObservingWorkspaceNotifications() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.registerAXObserver(for: app.processIdentifier)
            }
            self?.onWindowsChanged?()
        }
        wsCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.unregisterAXObserver(for: app.processIdentifier)
            }
            self?.onWindowsChanged?()
        }
        wsCenter.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onWindowsChanged?()
        }
        wsCenter.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onWindowsChanged?()
        }
        wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != self.ownPid else { return }
            let pid = app.processIdentifier
            self.scanQueue.async { [weak self] in
                guard let self, let focusedWinId = self.focusedWindowId(for: pid) else { return }
                DispatchQueue.main.async {
                    self.onExternalWindowFocused?(focusedWinId, pid, .appActivation)
                }
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onWindowsChanged?()
        }

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != ownPid {
            registerAXObserver(for: app.processIdentifier)
        }
    }

    /// Coalesces rapid bursts of AX notifications into a single off-main-thread window scan.
    public func requestAsyncScan(debounceMs: Int = 25, completion: @escaping (WindowScanResult) -> Void) {
        scanQueue.async { [weak self] in
            guard let self else { return }
            self.pendingScanWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let snapshot = self.scanWindowSnapshot()
                DispatchQueue.main.async {
                    completion(snapshot)
                }
            }
            self.pendingScanWorkItem = work
            if debounceMs <= 0 {
                work.perform()
            } else {
                self.scanQueue.asyncAfter(deadline: .now() + .milliseconds(debounceMs), execute: work)
            }
        }
    }

    public func focusedWindowId(for pid: Int32) -> UInt32? {
        guard isAccessibilityTrusted() else { return nil }
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.15)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef else {
            return nil
        }
        let winElem = focused as! AXUIElement
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(winElem, &wid) == .success, wid != 0 {
            lock.lock()
            elementByWindowId[wid] = winElem
            lock.unlock()
            return wid
        }
        return nil
    }

    public func scanManageableWindows() -> [WindowMetadata] {
        scanWindowSnapshot().windows
    }

    public func scanWindowSnapshot() -> WindowScanResult {
        guard isAccessibilityTrusted() else {
            return WindowScanResult(windows: [])
        }

        // Snapshot running regular apps cleanly
        let runningApps: [(pid: Int32, isHidden: Bool, isTerminated: Bool, bundleId: String, appName: String, execPath: String)]
        let fetchApps = {
            NSWorkspace.shared.runningApplications.compactMap { app -> (Int32, Bool, Bool, String, String, String)? in
                let pid = app.processIdentifier
                guard pid != self.ownPid, app.activationPolicy == .regular, !app.isTerminated else {
                    return nil
                }
                let bid = app.bundleIdentifier ?? ""
                let name = app.localizedName ?? bid
                let exec = app.executableURL?.path ?? ""
                return (pid, app.isHidden, app.isTerminated, bid, name, exec)
            }
        }
        if Thread.isMainThread {
            runningApps = fetchApps()
        } else {
            runningApps = DispatchQueue.main.sync(execute: fetchApps)
        }

        var onScreenLayer0Ids = Set<UInt32>()
        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in infoList {
                let layer = entry[kCGWindowLayer as String] as? Int ?? -1
                if layer == 0, let num = entry[kCGWindowNumber as String] as? UInt32 {
                    onScreenLayer0Ids.insert(num)
                }
            }
        }

        var discovered: [WindowMetadata] = []
        var seenWindowIds = Set<UInt32>()
        var freshElements: [UInt32: AXUIElement] = [:]
        var hiddenPids = Set<Int32>()
        var unresponsivePids = Set<Int32>()
        var unresponsiveWindowIds = Set<UInt32>()
        var minimizedWindowIds = Set<UInt32>()
        var newlyObservedPids: [Int32] = []

        for appInfo in runningApps {
            let pid = appInfo.pid
            lock.lock()
            let needsObserver = (observersByPid[pid] == nil)
            lock.unlock()
            if needsObserver {
                newlyObservedPids.append(pid)
            }

            if appInfo.isHidden {
                hiddenPids.insert(pid)
                continue
            }

            let appElement = AXUIElementCreateApplication(pid)
            // Cap per-process AX IPC timeout to 150ms so one beachballing app never stalls scanning
            AXUIElementSetMessagingTimeout(appElement, 0.15)

            var windowsRef: CFTypeRef?
            let copyErr = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
            if copyErr != .success {
                if copyErr == .cannotComplete {
                    unresponsivePids.insert(pid)
                }
                continue
            }
            guard let axWindows = windowsRef as? [AXUIElement] else { continue }

            for winElem in axWindows {
                AXUIElementSetMessagingTimeout(winElem, 0.12)
                var wid: CGWindowID = 0
                let widErr = _AXUIElementGetWindow(winElem, &wid)
                if widErr == .cannotComplete {
                    unresponsivePids.insert(pid)
                    continue
                }
                guard widErr == .success, wid != 0 else { continue }
                guard seenWindowIds.insert(wid).inserted else { continue }

                let minCheck = Self.readBoolResult(winElem, kAXMinimizedAttribute)
                if minCheck.timedOut {
                    unresponsiveWindowIds.insert(wid)
                    unresponsivePids.insert(pid)
                    continue
                }
                if minCheck.value == true {
                    freshElements[wid] = winElem
                    minimizedWindowIds.insert(wid)
                    continue
                }

                let roleCheck = Self.readStringResult(winElem, kAXRoleAttribute)
                let subroleCheck = Self.readStringResult(winElem, kAXSubroleAttribute)
                if roleCheck.timedOut || subroleCheck.timedOut {
                    unresponsiveWindowIds.insert(wid)
                    unresponsivePids.insert(pid)
                    continue
                }
                let role = roleCheck.value ?? "AXWindow"
                let subrole = subroleCheck.value ?? "AXStandardWindow"
                if role != "AXWindow" { continue }
                if subrole == "AXUnknown" || subrole == "AXDesktop" { continue }

                let frameCheck = Self.readFrameResult(winElem)
                if frameCheck.timedOut {
                    unresponsiveWindowIds.insert(wid)
                    unresponsivePids.insert(pid)
                    continue
                }
                guard let frame = frameCheck.frame, frame.width >= 120, frame.height >= 90 else {
                    continue
                }

                let titleCheck = Self.readStringResult(winElem, kAXTitleAttribute)
                if titleCheck.timedOut {
                    unresponsiveWindowIds.insert(wid)
                    unresponsivePids.insert(pid)
                    continue
                }
                let title = titleCheck.value ?? ""
                let isNativeFS = Self.readBoolResult(winElem, "AXFullScreen").value == true
                var sizeSettable: DarwinBoolean = false
                let settableErr = AXUIElementIsAttributeSettable(winElem, kAXSizeAttribute as CFString, &sizeSettable)
                if settableErr == .cannotComplete {
                    unresponsiveWindowIds.insert(wid)
                    unresponsivePids.insert(pid)
                    continue
                }
                let resizable = (settableErr == .success) && sizeSettable.boolValue

                if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !resizable && (frame.width < 220 || frame.height < 160) {
                    continue
                }

                lock.lock()
                let wasTracked = elementByWindowId[wid] != nil
                lock.unlock()
                if !onScreenLayer0Ids.contains(wid) && !wasTracked {
                    continue
                }

                freshElements[wid] = winElem
                discovered.append(WindowMetadata(
                    windowId: wid,
                    pid: pid,
                    bundleId: appInfo.bundleId,
                    appName: appInfo.appName,
                    executablePath: appInfo.execPath,
                    title: title,
                    role: role,
                    subrole: subrole,
                    isResizable: resizable,
                    isNativeFullscreen: isNativeFS,
                    currentFrame: frame
                ))
            }
        }

        lock.lock()
        for (k, v) in freshElements {
            elementByWindowId[k] = v
        }
        lock.unlock()

        if !newlyObservedPids.isEmpty {
            DispatchQueue.main.async { [weak self] in
                for pid in newlyObservedPids {
                    self?.registerAXObserver(for: pid)
                }
            }
        }

        return WindowScanResult(
            windows: discovered,
            hiddenPids: hiddenPids,
            unresponsivePids: unresponsivePids,
            unresponsiveWindowIds: unresponsiveWindowIds,
            minimizedWindowIds: minimizedWindowIds
        )
    }

    /// Ultra-fast (~30µs) WindowServer query for live 120 Hz tracking during native macOS titlebar drags & corner resizes.
    public func queryLiveWindowFrame(windowId: UInt32, pid: Int32) -> CGRect? {
        if let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]],
           let entry = list.first,
           let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
           let rect = CGRect(dictionaryRepresentation: boundsDict),
           rect.width >= 48, rect.height >= 48 {
            return rect
        }
        return nil
    }

    public func applyFrame(_ frame: CGRect, to windowId: UInt32, pid: Int32, isFinalSnap: Bool) {
        lock.lock()
        guard let elem = elementByWindowId[windowId] else {
            lock.unlock()
            return
        }
        let isLaggy = laggyPids.contains(pid)
        if isLaggy && !isFinalSnap {
            lock.unlock()
            return
        }

        pendingFrames[windowId] = frame
        if inFlightWindows.contains(windowId) && !isFinalSnap {
            lock.unlock()
            return
        }
        inFlightWindows.insert(windowId)
        let queue = queueForPidLocked(pid)
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let target = self.pendingFrames.removeValue(forKey: windowId) ?? frame
            self.lock.unlock()

            let t0 = CFAbsoluteTimeGetCurrent()
            Self.writeFrame(target, to: elem)
            let elapsed = CFAbsoluteTimeGetCurrent() - t0

            self.lock.lock()
            self.inFlightWindows.remove(windowId)
            if elapsed > 0.045 {
                self.laggyPids.insert(pid)
            } else if elapsed < 0.014 {
                self.laggyPids.remove(pid)
            }
            let followUp = self.pendingFrames.removeValue(forKey: windowId)
            self.lock.unlock()

            if let followUp {
                Self.writeFrame(followUp, to: elem)
            }

            if isFinalSnap, let actual = Self.readFrameResult(elem).frame {
                let targetExecuted = followUp ?? target
                if abs(actual.width - targetExecuted.width) > 3.0 || abs(actual.height - targetExecuted.height) > 3.0 {
                    DispatchQueue.main.async { [weak self] in
                        self?.onActualFrameCommitted?(windowId, actual)
                    }
                }
            }
        }
    }

    public func applyPositionOnly(_ origin: CGPoint, to windowId: UInt32, pid: Int32) {
        lock.lock()
        guard let elem = elementByWindowId[windowId] else {
            lock.unlock()
            return
        }
        let queue = queueForPidLocked(pid)
        lock.unlock()

        queue.async {
            var pt = origin
            if let posVal = AXValueCreate(.cgPoint, &pt) {
                AXUIElementSetAttributeValue(elem, kAXPositionAttribute as CFString, posVal)
            }
        }
    }

    public func restoreFrameSynchronously(_ frame: CGRect, windowId: UInt32, pid: Int32) {
        lock.lock()
        let cached = elementByWindowId[windowId]
        lock.unlock()

        if let cached {
            Self.writeFrame(frame, to: cached)
            return
        }

        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.25)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else { return }
        for elem in axWindows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(elem, &wid) == .success && wid == windowId {
                Self.writeFrame(frame, to: elem)
                return
            }
        }
    }

    public func focusWindow(_ windowId: UInt32, pid: Int32, warpCursorTo center: CGPoint?) {
        lock.lock()
        let elem = elementByWindowId[windowId]
        let queue = queueForPidLocked(pid)
        lock.unlock()

        queue.async {
            let appElem = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElem, 0.15)
            AXUIElementSetAttributeValue(appElem, kAXFrontmostAttribute as CFString, kCFBooleanTrue)

            if let elem {
                AXUIElementSetAttributeValue(elem, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(elem, kAXRaiseAction as CFString)
            }
        }

        if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
            app.activate()
        }

        if let elem {
            queue.asyncAfter(deadline: .now() + .milliseconds(18)) {
                AXUIElementSetAttributeValue(elem, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(elem, kAXRaiseAction as CFString)
            }
        }

        if let center {
            CGWarpMouseCursorPosition(center)
        }
    }

    public func closeWindow(_ windowId: UInt32, pid: Int32) {
        lock.lock()
        let elem = elementByWindowId[windowId]
        let queue = queueForPidLocked(pid)
        lock.unlock()

        queue.async {
            if let elem {
                var closeButtonRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXCloseButtonAttribute as CFString, &closeButtonRef) == .success,
                   let closeButton = closeButtonRef {
                    let buttonElem = closeButton as! AXUIElement
                    if AXUIElementPerformAction(buttonElem, kAXPressAction as CFString) == .success {
                        return
                    }
                }
            }

            let src = CGEventSource(stateID: .hidSystemState)
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: false) {
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.postToPid(pid)
                up.postToPid(pid)
            }
        }
    }

    /// Triggers a native "New Window" action inside an already-running macOS app via its Accessibility menu bar
    /// (works across Ghostty, Kitty, Terminal, Safari, Chrome, Firefox, Cursor/VS Code, Finder, etc. without duplicate Dock processes).
    @discardableResult
    public func triggerNewWindowMenuAction(for pid: Int32) -> Bool {
        guard isAccessibilityTrusted() else { return false }
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.20)

        var menuBarRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElem, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
           let menuBar = menuBarRef {
            let menuBarElem = menuBar as! AXUIElement
            if let menuChildren = Self.readChildren(of: menuBarElem) {
                let targetTitles: Set<String> = [
                    "new window",
                    "new os window",
                    "new finder window"
                ]
                for topItem in menuChildren.dropFirst().prefix(4) {
                    guard let subMenus = Self.readChildren(of: topItem),
                          let menuPane = subMenus.first,
                          let items = Self.readChildren(of: menuPane) else { continue }

                    for item in items {
                        let rawTitle = (Self.readStringResult(item, kAXTitleAttribute).value ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: "…", with: "")
                            .replacingOccurrences(of: "...", with: "")
                            .lowercased()

                        if targetTitles.contains(rawTitle) {
                            if let nestedMenus = Self.readChildren(of: item),
                               let nestedPane = nestedMenus.first,
                               let nestedItems = Self.readChildren(of: nestedPane),
                               !nestedItems.isEmpty {
                                if let cmdNItem = nestedItems.first(where: { Self.isPlainCmdN($0) }) ?? nestedItems.first {
                                    if AXUIElementPerformAction(cmdNItem, kAXPressAction as CFString) == .success {
                                        return true
                                    }
                                }
                            }
                            if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                                return true
                            }
                        }
                    }
                }
            }
        }

        // Fallback: synthesize Cmd+N directly to the running PID
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 45, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: 45, keyDown: false) {
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(pid)
            up.postToPid(pid)
            return true
        }
        return false
    }

    private static func readChildren(of elem: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? [AXUIElement]
    }

    private static func isPlainCmdN(_ item: AXUIElement) -> Bool {
        guard let ch = readStringResult(item, kAXMenuItemCmdCharAttribute).value,
              ch.uppercased() == "N" else { return false }
        var modRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &modRef) == .success,
           let num = modRef as? NSNumber {
            return num.intValue == 0
        }
        return true
    }

    private func queueForPidLocked(_ pid: Int32) -> DispatchQueue {
        if let existing = perPidQueues[pid] {
            return existing
        }
        let q = DispatchQueue(label: "com.hypermac.ax-pid.\(pid)", qos: .userInteractive)
        perPidQueues[pid] = q
        return q
    }

    private func registerAXObserver(for pid: Int32) {
        guard isAccessibilityTrusted() else { return }
        lock.lock()
        if observersByPid[pid] != nil {
            lock.unlock()
            return
        }
        lock.unlock()

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let service = Unmanaged<LiveAXWindowService>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            if notifName == (kAXFocusedWindowChangedNotification as String) {
                var wid: CGWindowID = 0
                var pidVal: pid_t = 0
                AXUIElementGetPid(element, &pidVal)
                if _AXUIElementGetWindow(element, &wid) == .success, wid != 0 {
                    DispatchQueue.main.async {
                        service.onExternalWindowFocused?(wid, pidVal, .axFocusedWindowChanged)
                    }
                }
            } else if notifName == (kAXWindowDeminiaturizedNotification as String) {
                var wid: CGWindowID = 0
                var pidVal: pid_t = 0
                AXUIElementGetPid(element, &pidVal)
                let reopenedWid = (_AXUIElementGetWindow(element, &wid) == .success) ? wid : 0
                DispatchQueue.main.async {
                    if reopenedWid != 0 {
                        service.onExternalWindowFocused?(reopenedWid, pidVal, .windowDeminiaturized)
                    } else {
                        service.onWindowsChanged?()
                    }
                }
            } else {
                DispatchQueue.main.async {
                    service.onWindowsChanged?()
                }
            }
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.15)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let notifications: [String] = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXFocusedWindowChangedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXTitleChangedNotification
        ]
        for notif in notifications {
            AXObserverAddNotification(observer, appElem, notif as CFString, selfPtr)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)

        lock.lock()
        observersByPid[pid] = observer
        lock.unlock()
    }

    private func unregisterAXObserver(for pid: Int32) {
        lock.lock()
        let obs = observersByPid.removeValue(forKey: pid)
        perPidQueues.removeValue(forKey: pid)
        laggyPids.remove(pid)
        lock.unlock()

        if let obs {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }
    }

    private static func readStringResult(_ elem: AXUIElement, _ attr: String) -> (value: String?, timedOut: Bool) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &ref)
        if err == .cannotComplete { return (nil, true) }
        guard err == .success else { return (nil, false) }
        return (ref as? String, false)
    }

    private static func readBoolResult(_ elem: AXUIElement, _ attr: String) -> (value: Bool?, timedOut: Bool) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &ref)
        if err == .cannotComplete { return (nil, true) }
        guard err == .success else { return (nil, false) }
        return ((ref as? NSNumber)?.boolValue, false)
    }

    private static func readFrameResult(_ elem: AXUIElement) -> (frame: CGRect?, timedOut: Bool) {
        var posRef: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef)
        if posErr == .cannotComplete { return (nil, true) }

        var sizeRef: CFTypeRef?
        let sizeErr = AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef)
        if sizeErr == .cannotComplete { return (nil, true) }

        guard posErr == .success, sizeErr == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return (nil, false)
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return (nil, false)
        }
        return (CGRect(origin: pt, size: sz), false)
    }

    private static func writeFrame(_ rect: CGRect, to elem: AXUIElement) {
        AXUIElementSetMessagingTimeout(elem, 0.15)
        var sz = rect.size
        var pt = rect.origin
        if let sizeVal = AXValueCreate(.cgSize, &sz) {
            AXUIElementSetAttributeValue(elem, kAXSizeAttribute as CFString, sizeVal)
        }
        if let posVal = AXValueCreate(.cgPoint, &pt) {
            AXUIElementSetAttributeValue(elem, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &sz) {
            AXUIElementSetAttributeValue(elem, kAXSizeAttribute as CFString, sizeVal)
        }
    }
}
