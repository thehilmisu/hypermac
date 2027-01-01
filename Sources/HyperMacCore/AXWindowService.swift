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
    /// Windows that still exist but live on a different macOS Space (incl. while a native-fullscreen Space is active).
    /// AX only lists windows of the current Space, so these must not be mistaken for closed windows.
    public var otherSpaceWindowIds: Set<UInt32>
    /// `systemUptime` when the scan started. Lets the manager ignore snapshots older than its own latest state.
    public var capturedAt: TimeInterval?
    /// `false` when the scan could not run at all (e.g. Accessibility permission momentarily unavailable).
    public var isValid: Bool

    public init(
        windows: [WindowMetadata],
        hiddenPids: Set<Int32> = [],
        unresponsivePids: Set<Int32> = [],
        unresponsiveWindowIds: Set<UInt32> = [],
        minimizedWindowIds: Set<UInt32> = [],
        otherSpaceWindowIds: Set<UInt32> = [],
        capturedAt: TimeInterval? = nil,
        isValid: Bool = true
    ) {
        self.windows = windows
        self.hiddenPids = hiddenPids
        self.unresponsivePids = unresponsivePids
        self.unresponsiveWindowIds = unresponsiveWindowIds
        self.minimizedWindowIds = minimizedWindowIds
        self.otherSpaceWindowIds = otherSpaceWindowIds
        self.capturedAt = capturedAt
        self.isValid = isValid
    }
}

/// Read-only WindowServer queries for macOS Space membership. Symbols are resolved dynamically so a macOS release
/// that drops them merely disables the other-Space detection.
enum SpaceInspector {
    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias SpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias DisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let functions: (MainConnectionFn, SpacesForWindowsFn, DisplaySpacesFn)? = {
        let handle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let main = dlsym(handle, "CGSMainConnectionID"),
              let spaces = dlsym(handle, "CGSCopySpacesForWindows"),
              let displays = dlsym(handle, "CGSCopyManagedDisplaySpaces") else { return nil }
        return (
            unsafeBitCast(main, to: MainConnectionFn.self),
            unsafeBitCast(spaces, to: SpacesForWindowsFn.self),
            unsafeBitCast(displays, to: DisplaySpacesFn.self)
        )
    }()

    /// Returns the subset of `windowIds` that belongs exclusively to Spaces not currently shown on any display.
    static func windowsOnOtherSpaces(_ windowIds: Set<UInt32>) -> Set<UInt32> {
        guard !windowIds.isEmpty, let (mainConnection, spacesForWindows, displaySpaces) = functions else { return [] }
        let cid = mainConnection()
        guard let displays = displaySpaces(cid)?.takeRetainedValue() as? [[String: Any]] else { return [] }
        let current = Set(displays.compactMap {
            (($0["Current Space"] as? [String: Any])?["id64"] as? NSNumber)?.uint64Value
        })
        guard !current.isEmpty else { return [] }
        return windowIds.filter { wid in
            let spaces = spacesForWindows(cid, 7, [NSNumber(value: wid)] as CFArray)?.takeRetainedValue() as? [NSNumber] ?? []
            return !spaces.isEmpty && !spaces.contains { current.contains($0.uint64Value) }
        }
    }
}

/// Front-to-back WindowServer compositing snapshot of visible on-screen windows (excluding Desktop & HyperMac).
public struct LiveVisibleWindowScene: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var windowId: UInt32
        public var pid: Int32
        public var layer: Int
        public var bounds: CGRect

        public init(windowId: UInt32, pid: Int32, layer: Int = 0, bounds: CGRect) {
            self.windowId = windowId
            self.pid = pid
            self.layer = layer
            self.bounds = bounds
        }
    }

    public var orderedEntries: [Entry]
    public var boundsByWindowId: [UInt32: CGRect]
    public var indexByWindowId: [UInt32: Int]

    public init(entries: [Entry]) {
        self.orderedEntries = entries
        var boundsMap: [UInt32: CGRect] = [:]
        var idxMap: [UInt32: Int] = [:]
        for (i, e) in entries.enumerated() where idxMap[e.windowId] == nil {
            idxMap[e.windowId] = i
            boundsMap[e.windowId] = e.bounds
        }
        self.boundsByWindowId = boundsMap
        self.indexByWindowId = idxMap
    }
}

public protocol WindowDriverProtocol: AnyObject {
    func isAccessibilityTrusted(prompt: Bool) -> Bool
    func scanManageableWindows() -> [WindowMetadata]
    func scanWindowSnapshot() -> WindowScanResult
    func queryLiveWindowFrame(windowId: UInt32, pid: Int32) -> CGRect?
    func queryLiveVisibleScene() -> LiveVisibleWindowScene?
    func isWindowMinimized(windowId: UInt32, pid: Int32) -> Bool?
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

    func queryLiveVisibleScene() -> LiveVisibleWindowScene? {
        nil
    }

    func isWindowMinimized(windowId: UInt32, pid: Int32) -> Bool? {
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
    public var onWindowMiniaturized: ((UInt32, Int32) -> Void)?
    public var onWindowDestroyed: ((UInt32, Int32) -> Void)?
    public var onApplicationActivatedWithNoWindow: ((Int32) -> Void)?
    /// Fired after a final frame snap when macOS clamped the window to a minimum/maximum size different from the
    /// requested frame: `(windowId, requestedFrame, actualFrame)`.
    public var onActualFrameCommitted: ((UInt32, CGRect, CGRect) -> Void)?

    private var elementByWindowId: [UInt32: AXUIElement] = [:]
    private var parkedWindowIds: Set<UInt32> = []
    private var observersByPid: [Int32: AXObserver] = [:]
    private var perPidQueues: [Int32: DispatchQueue] = [:]
    /// Latest requested frame per window. The generation increases on every move/park request so that older queued
    /// writes and delayed verifications can never overwrite a newer request.
    private var desiredFrames: [UInt32: (generation: UInt64, frame: CGRect)] = [:]
    private var frameGeneration: UInt64 = 0
    private var inFlightWindows: Set<UInt32> = []
    private var laggyPids: Set<Int32> = []

    /// Dedicated off-main-thread scanner queue so slow/frozen apps never stall UI or keyboard input.
    private let scanQueue = DispatchQueue(label: "com.hypermac.ax-scanner", qos: .userInitiated)
    private var pendingScanWorkItem: DispatchWorkItem?
    private var pendingScanDeadline: TimeInterval = 0
    private var lastScanFinishedAt: TimeInterval = 0
    /// Number of follow-up scans already spent on on-screen windows that AX does not describe yet (scanQueue/scan only).
    private var followUpAttempts: [UInt32: Int] = [:]
    private static let followUpDelaysMs = [80, 120, 180, 250, 300, 400, 500, 700, 1000, 1500]
    private var observerRetryPids: Set<Int32> = []
    /// Windows with a per-window destroyed/miniaturized notification (main thread only).
    private var destructionObservedIds: Set<UInt32> = []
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
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.activationPolicy == .regular, app.processIdentifier != self?.ownPid {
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
                guard let self else { return }
                if let focusedWinId = self.focusedWindowId(for: pid) {
                    DispatchQueue.main.async {
                        self.onExternalWindowFocused?(focusedWinId, pid, .appActivation)
                    }
                } else {
                    DispatchQueue.main.async {
                        self.onApplicationActivatedWithNoWindow?(pid)
                    }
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

    /// Coalesces rapid bursts of AX notifications into a single off-main-thread window scan. A request never postpones
    /// an already scheduled earlier scan, so a continuous event stream (animations, title spinners) cannot starve scanning.
    public func requestAsyncScan(debounceMs: Int = 25, completion: @escaping (WindowScanResult) -> Void) {
        scanQueue.async { [weak self] in
            guard let self else { return }
            var deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, debounceMs)) / 1000.0
            if debounceMs > 0 {
                // Breathing room between scans while events stream in continuously (e.g. during a window drag)
                deadline = max(deadline, self.lastScanFinishedAt + 0.08)
            }
            if self.pendingScanWorkItem != nil && self.pendingScanDeadline <= deadline {
                return
            }
            self.pendingScanWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingScanWorkItem = nil
                let snapshot = self.scanWindowSnapshot()
                self.lastScanFinishedAt = ProcessInfo.processInfo.systemUptime
                DispatchQueue.main.async {
                    completion(snapshot)
                }
            }
            self.pendingScanWorkItem = work
            self.pendingScanDeadline = deadline
            if debounceMs <= 0 {
                work.perform()
            } else {
                let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                self.scanQueue.asyncAfter(deadline: .now() + delay, execute: work)
            }
        }
    }

    /// Windows opened by freshly launched or command-line processes are often visible before their app answers AX
    /// (or before it becomes a regular app). Re-scan with backoff until they resolve, giving up after a few attempts.
    private func scheduleFollowUpScan(unresolvedIds: Set<UInt32>, onScreenIds: Set<UInt32>) {
        lock.lock()
        followUpAttempts = followUpAttempts.filter { onScreenIds.contains($0.key) }
        var nextDelayMs: Int?
        for wid in unresolvedIds {
            let attempt = followUpAttempts[wid] ?? 0
            guard attempt < Self.followUpDelaysMs.count else { continue }
            followUpAttempts[wid] = attempt + 1
            nextDelayMs = min(nextDelayMs ?? Int.max, Self.followUpDelaysMs[attempt])
        }
        lock.unlock()
        guard let nextDelayMs else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(nextDelayMs)) { [weak self] in
            self?.onWindowsChanged?()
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
        if Self.isElementMinimized(winElem) == true {
            return nil
        }
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(winElem, &wid) == .success, wid != 0 {
            lock.lock()
            elementByWindowId[wid] = winElem
            lock.unlock()
            return wid
        }
        return nil
    }

    public func isWindowMinimized(windowId: UInt32, pid: Int32) -> Bool? {
        lock.lock()
        let cached = elementByWindowId[windowId]
        lock.unlock()
        if let cached, let minimized = Self.isElementMinimized(cached) {
            return minimized
        }
        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElem, 0.10)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else {
            return nil
        }
        for elem in axWindows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(elem, &wid) == .success, wid == windowId {
                lock.lock()
                elementByWindowId[windowId] = elem
                lock.unlock()
                return Self.isElementMinimized(elem)
            }
        }
        return nil
    }

    private static func isElementMinimized(_ elem: AXUIElement) -> Bool? {
        AXUIElementSetMessagingTimeout(elem, 0.08)
        var minRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(elem, kAXMinimizedAttribute as CFString, &minRef)
        guard err == .success, let num = minRef as? NSNumber else {
            return err == .noValue ? false : nil
        }
        return num.boolValue
    }

    public func scanManageableWindows() -> [WindowMetadata] {
        scanWindowSnapshot().windows
    }

    public func scanWindowSnapshot() -> WindowScanResult {
        guard isAccessibilityTrusted() else {
            return WindowScanResult(windows: [], isValid: false)
        }
        let capturedAt = ProcessInfo.processInfo.systemUptime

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
        var onScreenCandidateIds = Set<UInt32>()
        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in infoList {
                let layer = entry[kCGWindowLayer as String] as? Int ?? -1
                if layer == 0, let num = entry[kCGWindowNumber as String] as? UInt32 {
                    onScreenLayer0Ids.insert(num)
                    if entry[kCGWindowOwnerPID as String] as? Int32 != ownPid,
                       (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                       let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                       let rect = CGRect(dictionaryRepresentation: bounds),
                       rect.width >= 120, rect.height >= 90 {
                        onScreenCandidateIds.insert(num)
                    }
                }
            }
        }

        // Query all apps in parallel: each call to a busy app (e.g. a game still loading) blocks until its timeout,
        // which must not delay noticing the windows of every other app.
        var appScans = [AppScan](repeating: AppScan(), count: runningApps.count)
        appScans.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let slots = buffer
            DispatchQueue.concurrentPerform(iterations: runningApps.count) { index in
                let app = runningApps[index]
                guard !app.isHidden else { return }
                slots[index] = self.scanWindows(
                    pid: app.pid, bundleId: app.bundleId, appName: app.appName, execPath: app.execPath,
                    onScreenLayer0Ids: onScreenLayer0Ids
                )
            }
        }

        var discovered: [WindowMetadata] = []
        var seenWindowIds = Set<UInt32>()
        var freshElements: [UInt32: AXUIElement] = [:]
        var unresponsivePids = Set<Int32>()
        var unresponsiveWindowIds = Set<UInt32>()
        var minimizedWindowIds = Set<UInt32>()
        var offScreenTrackedIds = Set<UInt32>()
        for (app, scan) in zip(runningApps, appScans) {
            discovered += scan.windows
            seenWindowIds.formUnion(scan.seenWindowIds)
            freshElements.merge(scan.elements) { current, _ in current }
            if scan.isUnresponsive { unresponsivePids.insert(app.pid) }
            unresponsiveWindowIds.formUnion(scan.unresponsiveWindowIds)
            minimizedWindowIds.formUnion(scan.minimizedWindowIds)
            offScreenTrackedIds.formUnion(scan.offScreenTrackedIds)
        }
        let hiddenPids = Set(runningApps.filter(\.isHidden).map(\.pid))
        lock.lock()
        let newlyObservedPids = runningApps.map(\.pid).filter { observersByPid[$0] == nil }
        lock.unlock()

        var existingIds = onScreenLayer0Ids
        if let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for entry in all {
                if let num = entry[kCGWindowNumber as String] as? UInt32 { existingIds.insert(num) }
            }
        }

        lock.lock()
        let previouslyTracked = Set(elementByWindowId.keys)
        for wid in previouslyTracked where !existingIds.contains(wid) && !seenWindowIds.contains(wid) {
            elementByWindowId.removeValue(forKey: wid)
            desiredFrames.removeValue(forKey: wid)
            parkedWindowIds.remove(wid)
        }
        for (k, v) in freshElements {
            elementByWindowId[k] = v
        }
        lock.unlock()

        // Known windows AX did not list this time, although they still exist
        let missing = previouslyTracked.intersection(existingIds).subtracting(seenWindowIds)
        // Still drawn on screen: a transient AX omission or a closing animation. Keep it until the WindowServer agrees.
        unresponsiveWindowIds.formUnion(missing.intersection(onScreenLayer0Ids))
        let otherSpaceCandidates = missing.subtracting(onScreenLayer0Ids).union(offScreenTrackedIds)
        let otherSpaceIds = SpaceInspector.windowsOnOtherSpaces(otherSpaceCandidates)

        scheduleFollowUpScan(
            unresolvedIds: onScreenCandidateIds.subtracting(freshElements.keys),
            onScreenIds: onScreenLayer0Ids
        )
        let discoveredPids = discovered.map { ($0.windowId, $0.pid) }
        DispatchQueue.main.async { [weak self] in
            self?.observeWindowDestruction(discoveredPids, existingIds: existingIds)
        }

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
            minimizedWindowIds: minimizedWindowIds,
            otherSpaceWindowIds: otherSpaceIds,
            capturedAt: capturedAt
        )
    }

    private struct AppScan {
        var windows: [WindowMetadata] = []
        var elements: [UInt32: AXUIElement] = [:]
        var seenWindowIds = Set<UInt32>()
        var minimizedWindowIds = Set<UInt32>()
        var unresponsiveWindowIds = Set<UInt32>()
        var offScreenTrackedIds = Set<UInt32>()
        /// Set on the first timeout, which also ends the scan of this app: its known windows are all kept as they are.
        var isUnresponsive = false
    }

    private func scanWindows(
        pid: Int32, bundleId: String, appName: String, execPath: String, onScreenLayer0Ids: Set<UInt32>
    ) -> AppScan {
        var out = AppScan()
        let appElement = AXUIElementCreateApplication(pid)
        // Cap per-process AX IPC timeout to 150ms so one beachballing app never stalls scanning
        AXUIElementSetMessagingTimeout(appElement, 0.15)

        var windowsRef: CFTypeRef?
        let copyErr = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        if copyErr != .success {
            // Only "no value" means the app really has no windows; any other error (timeouts, or an app still
            // starting up) says nothing about them, so they must not be treated as closed.
            if copyErr != .noValue {
                out.isUnresponsive = true
            }
            return out
        }
        guard let axWindows = windowsRef as? [AXUIElement] else { return out }

        for winElem in axWindows {
            AXUIElementSetMessagingTimeout(winElem, 0.12)
            var wid: CGWindowID = 0
            let widErr = _AXUIElementGetWindow(winElem, &wid)
            if widErr == .cannotComplete {
                out.isUnresponsive = true
                return out
            }
            guard widErr == .success, wid != 0 else { continue }
            guard out.seenWindowIds.insert(wid).inserted else { continue }

            guard let attributes = Self.readWindowAttributes(winElem) else {
                out.unresponsiveWindowIds.insert(wid)
                out.isUnresponsive = true
                return out
            }
            if attributes.isMinimized {
                out.elements[wid] = winElem
                out.minimizedWindowIds.insert(wid)
                continue
            }

            let role = attributes.role ?? "AXWindow"
            let subrole = attributes.subrole ?? "AXStandardWindow"
            if role != "AXWindow" { continue }
            if subrole == "AXUnknown" || subrole == "AXDesktop" { continue }

            guard let frame = attributes.frame, frame.width >= 120, frame.height >= 90 else {
                continue
            }
            let title = attributes.title ?? ""
            let isNativeFS = attributes.isFullscreen
            var sizeSettable: DarwinBoolean = false
            let settableErr = AXUIElementIsAttributeSettable(winElem, kAXSizeAttribute as CFString, &sizeSettable)
            if settableErr == .cannotComplete {
                out.unresponsiveWindowIds.insert(wid)
                out.isUnresponsive = true
                return out
            }
            let resizable = (settableErr == .success) && sizeSettable.boolValue

            if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !resizable && (frame.width < 220 || frame.height < 160) {
                continue
            }

            lock.lock()
            let wasTracked = elementByWindowId[wid] != nil
            let isParked = parkedWindowIds.contains(wid)
            lock.unlock()
            if !onScreenLayer0Ids.contains(wid) && !isParked {
                // Window is not drawn on screen (e.g. closed-to-tray via `orderOut`, custom minimize, or on another Space).
                // Keep its AXUIElement reference so SpaceInspector can preserve it if it lives on another Space;
                // otherwise treat it as unmapped so its border and tile vanish immediately.
                if wasTracked {
                    out.elements[wid] = winElem
                    out.offScreenTrackedIds.insert(wid)
                }
                continue
            }

            out.elements[wid] = winElem
            out.windows.append(WindowMetadata(
                windowId: wid,
                pid: pid,
                bundleId: bundleId,
                appName: appName,
                executablePath: execPath,
                title: title,
                role: role,
                subrole: subrole,
                isResizable: resizable,
                isNativeFullscreen: isNativeFS,
                currentFrame: frame
            ))
        }
        return out
    }

    /// Ultra-fast (~30µs) WindowServer query for live 120 Hz tracking during native macOS titlebar drags & corner resizes.
    public func queryLiveWindowFrame(windowId: UInt32, pid: Int32) -> CGRect? {
        if let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]],
           let entry = list.first,
           (entry[kCGWindowIsOnscreen as String] as? Bool ?? true),
           let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
           let rect = CGRect(dictionaryRepresentation: boundsDict),
           rect.width >= 48, rect.height >= 48 {
            return rect
        }
        return nil
    }

    /// Ultra-fast (~40µs, zero AX IPC) front-to-back WindowServer compositing snapshot of all visible windows on screen.
    /// Ensures borders never draw on off-screen/minimizing windows, always hug real window edges, and clip cleanly
    /// underneath any foreground window (including unmanaged system dialogs, sheets, Quick Look, Spotlight, or raised apps).
    public func queryLiveVisibleScene() -> LiveVisibleWindowScene? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        lock.lock()
        let parkedSnap = parkedWindowIds
        lock.unlock()

        var entries: [LiveVisibleWindowScene.Entry] = []
        entries.reserveCapacity(infoList.count)
        for entry in infoList {
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  pid != ownPid,
                  let wid = entry[kCGWindowNumber as String] as? UInt32,
                  !parkedSnap.contains(wid) else { continue }
            let layer = entry[kCGWindowLayer as String] as? Int ?? -1
            // Layer 0..23 covers normal app windows (0), floating panels/sheets/dialogs (3..20), Quick Look & overlays,
            // while excluding menu bar / status bar icons (layer >= 24) and desktop elements (< 0).
            guard layer >= 0, layer < 24 else { continue }
            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 60, rect.height >= 40,
                  abs(rect.origin.x) < 100_000, abs(rect.origin.y) < 100_000 else { continue }
            entries.append(LiveVisibleWindowScene.Entry(windowId: wid, pid: pid, layer: layer, bounds: rect))
        }
        return LiveVisibleWindowScene(entries: entries)
    }

    public func applyFrame(_ frame: CGRect, to windowId: UInt32, pid: Int32, isFinalSnap: Bool) {
        lock.lock()
        parkedWindowIds.remove(windowId)
        guard let elem = elementByWindowId[windowId],
              isFinalSnap || !laggyPids.contains(pid) else {
            lock.unlock()
            return
        }

        frameGeneration += 1
        desiredFrames[windowId] = (frameGeneration, frame)
        if inFlightWindows.contains(windowId) && !isFinalSnap {
            // The write already in flight picks up `desiredFrames` when it finishes
            lock.unlock()
            return
        }
        inFlightWindows.insert(windowId)
        let queue = queueForPidLocked(pid)
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            var written: (generation: UInt64, frame: CGRect)?
            // Two passes at most: the requested frame, plus whatever arrived while writing it
            for _ in 0..<2 {
                self.lock.lock()
                let next = self.desiredFrames[windowId]
                self.lock.unlock()
                guard let next, next.generation != written?.generation else { break }

                let t0 = CFAbsoluteTimeGetCurrent()
                Self.writeFrame(next.frame, to: elem)
                let elapsed = CFAbsoluteTimeGetCurrent() - t0
                written = next

                self.lock.lock()
                if elapsed > 0.045 {
                    self.laggyPids.insert(pid)
                } else if elapsed < 0.014 {
                    self.laggyPids.remove(pid)
                }
                self.lock.unlock()
            }
            self.lock.lock()
            self.inFlightWindows.remove(windowId)
            self.lock.unlock()

            if isFinalSnap, let written {
                self.verifyFinalFrame(written.frame, generation: written.generation, windowId: windowId, elem: elem, queue: queue)
            }
        }
    }

    /// Apps often resize asynchronously, so a mismatch right after writing is not proof of a size limit.
    /// Re-apply once after a short delay and only then report the size the window insists on.
    private func verifyFinalFrame(_ frame: CGRect, generation: UInt64, windowId: UInt32, elem: AXUIElement, queue: DispatchQueue) {
        guard let first = Self.readFrameResult(elem).frame, Self.sizeDiffers(first, frame) else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(70)) { [weak self] in
            guard let self, self.isCurrentGeneration(generation, windowId: windowId) else { return }
            guard let settled = Self.readFrameResult(elem).frame, Self.sizeDiffers(settled, frame) else { return }
            Self.writeFrame(frame, to: elem)
            queue.asyncAfter(deadline: .now() + .milliseconds(40)) { [weak self] in
                guard let self, self.isCurrentGeneration(generation, windowId: windowId),
                      let actual = Self.readFrameResult(elem).frame, Self.sizeDiffers(actual, frame) else { return }
                DispatchQueue.main.async { [weak self] in
                    self?.onActualFrameCommitted?(windowId, frame, actual)
                }
            }
        }
    }

    private func isCurrentGeneration(_ generation: UInt64, windowId: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return desiredFrames[windowId]?.generation == generation
    }

    private static func sizeDiffers(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.width - b.width) > 3.0 || abs(a.height - b.height) > 3.0
    }

    public func applyPositionOnly(_ origin: CGPoint, to windowId: UInt32, pid: Int32) {
        lock.lock()
        guard let elem = elementByWindowId[windowId] else {
            lock.unlock()
            return
        }
        parkedWindowIds.insert(windowId)
        // Supersede any queued frame write so it cannot pull a parked window back on screen
        desiredFrames.removeValue(forKey: windowId)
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
        parkedWindowIds.remove(windowId)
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

    /// Registers for window events of `pid`. An app that is still launching rejects registrations, so failures are
    /// retried with backoff instead of leaving the app permanently unobserved.
    private func registerAXObserver(for pid: Int32, attempt: Int = 0) {
        guard isAccessibilityTrusted() else { return }
        // A retry chain is already running for this app
        if attempt == 0 && observerRetryPids.contains(pid) { return }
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
                    if LiveAXWindowService.isElementMinimized(element) == true {
                        DispatchQueue.main.async {
                            service.onWindowMiniaturized?(wid, pidVal)
                        }
                    } else {
                        DispatchQueue.main.async {
                            service.onExternalWindowFocused?(wid, pidVal, .axFocusedWindowChanged)
                        }
                    }
                }
            } else if notifName == (kAXWindowMiniaturizedNotification as String) {
                var wid: CGWindowID = 0
                var pidVal: pid_t = 0
                AXUIElementGetPid(element, &pidVal)
                let minWid = (_AXUIElementGetWindow(element, &wid) == .success) ? wid : 0
                DispatchQueue.main.async {
                    if minWid != 0 {
                        service.onWindowMiniaturized?(minWid, pidVal)
                    }
                    service.onWindowsChanged?()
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
            } else if notifName == (kAXUIElementDestroyedNotification as String) {
                var wid: CGWindowID = 0
                var pidVal: pid_t = 0
                AXUIElementGetPid(element, &pidVal)
                let deadWid = (_AXUIElementGetWindow(element, &wid) == .success) ? wid : 0
                DispatchQueue.main.async {
                    if deadWid != 0 {
                        service.onWindowDestroyed?(deadWid, pidVal)
                    }
                    service.onWindowsChanged?()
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
            let err = AXObserverAddNotification(observer, appElem, notif as CFString, selfPtr)
            let isEssential = (notif == kAXWindowCreatedNotification || notif == kAXFocusedWindowChangedNotification)
            guard err == .cannotComplete || (isEssential && err != .success && err != .notificationAlreadyRegistered) else {
                continue
            }
            // Dropping `observer` here discards the partial registration. Bail out right away: each further call
            // to an unresponsive app would block the main thread for the full messaging timeout.
            guard attempt < 6, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
                if err != .cannotComplete { continue } // Permanently unsupported: keep the notifications that do work
                observerRetryPids.remove(pid)
                return
            }
            observerRetryPids.insert(pid)
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100 << attempt)) { [weak self] in
                self?.registerAXObserver(for: pid, attempt: attempt + 1)
            }
            return
        }
        observerRetryPids.remove(pid)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)

        lock.lock()
        observersByPid[pid] = observer
        lock.unlock()

        if attempt > 0 {
            // Windows may have opened while the app was not observable yet
            onWindowsChanged?()
        }
    }

    /// Destruction and per-window miniaturize/deminiaturize events are only reported reliably across all toolkits
    /// when registered directly on the window element itself.
    private func observeWindowDestruction(_ windows: [(UInt32, Int32)], existingIds: Set<UInt32>) {
        destructionObservedIds.formIntersection(existingIds)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let perWindowNotifications: [String] = [
            kAXUIElementDestroyedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification
        ]
        for (wid, pid) in windows where !destructionObservedIds.contains(wid) {
            lock.lock()
            let observer = observersByPid[pid]
            let elem = elementByWindowId[wid]
            lock.unlock()
            guard let observer, let elem else { continue }
            var observedAny = false
            for notif in perWindowNotifications {
                let err = AXObserverAddNotification(observer, elem, notif as CFString, selfPtr)
                if err == .success || err == .notificationAlreadyRegistered {
                    observedAny = true
                }
            }
            if observedAny {
                destructionObservedIds.insert(wid)
            }
        }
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

    private struct WindowAttributes {
        var isMinimized = false
        var isFullscreen = false
        var role: String?
        var subrole: String?
        var title: String?
        var frame: CGRect?
    }

    /// Reads everything a scan needs in a single round trip. Games answer AX only once per rendered frame, so reading
    /// attributes one by one takes hundreds of milliseconds per window. Returns `nil` if the app did not answer in time.
    private static func readWindowAttributes(_ elem: AXUIElement) -> WindowAttributes? {
        let names = [
            kAXMinimizedAttribute, "AXFullScreen", kAXRoleAttribute, kAXSubroleAttribute,
            kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute
        ]
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(elem, names as CFArray, AXCopyMultipleAttributeOptions(), &valuesRef)
        if err == .cannotComplete { return nil }
        guard err == .success, let values = valuesRef as? [AnyObject], values.count == names.count else {
            return WindowAttributes()
        }

        // Attributes that could not be read are returned as an AXValue wrapping their AXError
        func axValue(_ index: Int) -> AXValue? {
            CFGetTypeID(values[index]) == AXValueGetTypeID() ? (values[index] as! AXValue) : nil
        }
        for index in names.indices {
            var itemError = AXError.success
            if let value = axValue(index), AXValueGetType(value) == .axError,
               AXValueGetValue(value, .axError, &itemError), itemError == .cannotComplete {
                return nil
            }
        }

        var out = WindowAttributes()
        out.isMinimized = (values[0] as? NSNumber)?.boolValue ?? false
        out.isFullscreen = (values[1] as? NSNumber)?.boolValue ?? false
        out.role = values[2] as? String
        out.subrole = values[3] as? String
        out.title = values[4] as? String
        var origin = CGPoint.zero
        var size = CGSize.zero
        if let position = axValue(5), let extent = axValue(6),
           AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(extent, .cgSize, &size) {
            out.frame = CGRect(origin: origin, size: size)
        }
        return out
    }

    private static func readStringResult(_ elem: AXUIElement, _ attr: String) -> (value: String?, timedOut: Bool) {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(elem, attr as CFString, &ref)
        if err == .cannotComplete { return (nil, true) }
        guard err == .success else { return (nil, false) }
        return (ref as? String, false)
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
