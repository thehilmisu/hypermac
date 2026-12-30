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

    /// AppKit `NSScreen` / `NSWindow` rect (bottom-left origin) -> Quartz / `AXUIElement` rect (top-left origin).
    public static func appKitToQuartz(_ rect: CGRect, primaryHeight: CGFloat = primaryDisplayHeight()) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Quartz / `AXUIElement` rect (top-left origin) -> AppKit `NSWindow` rect (bottom-left origin).
    public static func quartzToAppKit(_ rect: CGRect, primaryHeight: CGFloat = primaryDisplayHeight()) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// AppKit mouse point (`NSEvent.mouseLocation`, bottom-left origin) -> Quartz point (top-left origin).
    public static func appKitPointToQuartz(_ point: CGPoint, primaryHeight: CGFloat = primaryDisplayHeight()) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }
}

public protocol WindowDriverProtocol: AnyObject {
    func isAccessibilityTrusted(prompt: Bool) -> Bool
    func scanManageableWindows() -> [WindowMetadata]
    func applyFrame(_ frame: CGRect, to windowId: UInt32, pid: Int32, isFinalSnap: Bool)
    func applyPositionOnly(_ origin: CGPoint, to windowId: UInt32, pid: Int32)
    func focusWindow(_ windowId: UInt32, pid: Int32, warpCursorTo center: CGPoint?)
    func closeWindow(_ windowId: UInt32, pid: Int32)
}

public final class LiveAXWindowService: WindowDriverProtocol {
    public var onWindowsChanged: (() -> Void)?
    public var onExternalWindowFocused: ((UInt32, Int32) -> Void)?

    private var elementByWindowId: [UInt32: AXUIElement] = [:]
    private var observersByPid: [Int32: AXObserver] = [:]
    private var perPidQueues: [Int32: DispatchQueue] = [:]
    private var pendingFrames: [UInt32: CGRect] = [:]
    private var inFlightWindows: Set<UInt32> = []
    private var laggyPids: Set<Int32> = []
    private let lock = NSLock()
    private let ownPid = ProcessInfo.processInfo.processIdentifier

    public init() {}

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
        wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != self.ownPid else { return }
            if let focusedWinId = self.focusedWindowId(for: app.processIdentifier) {
                self.onExternalWindowFocused?(focusedWinId, app.processIdentifier)
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.onWindowsChanged?()
        }

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != ownPid {
            registerAXObserver(for: app.processIdentifier)
        }
    }

    public func focusedWindowId(for pid: Int32) -> UInt32? {
        guard isAccessibilityTrusted() else { return nil }
        let appElem = AXUIElementCreateApplication(pid)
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
        guard isAccessibilityTrusted() else { return [] }

        // Build set of on-screen normal layer (0) CGWindowIDs for fast filtering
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
        var freshElements: [UInt32: AXUIElement] = [:]

        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid != ownPid,
                  app.activationPolicy == .regular,
                  !app.isHidden,
                  !app.isTerminated else { continue }

            registerAXObserver(for: pid)

            let appElement = AXUIElementCreateApplication(pid)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let axWindows = windowsRef as? [AXUIElement] else {
                continue
            }

            let bundleId = app.bundleIdentifier ?? ""
            let appName = app.localizedName ?? bundleId
            let execPath = app.executableURL?.path ?? ""

            for winElem in axWindows {
                var wid: CGWindowID = 0
                guard _AXUIElementGetWindow(winElem, &wid) == .success, wid != 0 else { continue }

                // Skip minimized windows
                if Self.readBool(winElem, kAXMinimizedAttribute) == true { continue }

                // Check role/subrole
                let role = Self.readString(winElem, kAXRoleAttribute) ?? "AXWindow"
                let subrole = Self.readString(winElem, kAXSubroleAttribute) ?? "AXStandardWindow"
                if role != "AXWindow" { continue }
                if subrole == "AXUnknown" || subrole == "AXDesktop" { continue }

                guard let frame = Self.readFrame(winElem), frame.width >= 48, frame.height >= 48 else {
                    continue
                }

                // Either currently visible on layer 0 OR previously tracked (e.g. parked at 1px corner)
                lock.lock()
                let wasTracked = elementByWindowId[wid] != nil
                lock.unlock()
                if !onScreenLayer0Ids.contains(wid) && !wasTracked {
                    continue
                }

                let title = Self.readString(winElem, kAXTitleAttribute) ?? ""
                let isNativeFS = Self.readBool(winElem, "AXFullScreen") == true
                var sizeSettable: DarwinBoolean = false
                let resizable = (AXUIElementIsAttributeSettable(winElem, kAXSizeAttribute as CFString, &sizeSettable) == .success) && sizeSettable.boolValue

                freshElements[wid] = winElem
                discovered.append(WindowMetadata(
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
        }

        lock.lock()
        for (k, v) in freshElements {
            elementByWindowId[k] = v
        }
        lock.unlock()

        return discovered
    }

    public func applyFrame(_ frame: CGRect, to windowId: UInt32, pid: Int32, isFinalSnap: Bool) {
        lock.lock()
        guard let elem = elementByWindowId[windowId] else {
            lock.unlock()
            return
        }
        let isLaggy = laggyPids.contains(pid)
        if isLaggy && !isFinalSnap {
            // Instant snap fallback for sluggish apps: skip intermediate 120 Hz frames and wait for final snap
            lock.unlock()
            return
        }

        pendingFrames[windowId] = frame
        if inFlightWindows.contains(windowId) && !isFinalSnap {
            // Coalesce intermediate frames so per-app IPC queue never backs up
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

    /// Synchronous position restore used exclusively during shutdown/signal cleanup.
    public func restoreFrameSynchronously(_ frame: CGRect, windowId: UInt32, pid: Int32) {
        lock.lock()
        let cached = elementByWindowId[windowId]
        lock.unlock()

        if let cached {
            Self.writeFrame(frame, to: cached)
            return
        }

        // Re-discover by PID + windowId if recovering from a stale crash journal on cold start
        let appElem = AXUIElementCreateApplication(pid)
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
        lock.unlock()

        if let elem {
            AXUIElementSetAttributeValue(elem, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(elem, kAXRaiseAction as CFString)
        }
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate()
        }
        if let center {
            CGWarpMouseCursorPosition(center)
        }
    }

    public func closeWindow(_ windowId: UInt32, pid: Int32) {
        lock.lock()
        let elem = elementByWindowId[windowId]
        lock.unlock()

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

        // Fallback for borderless windows without an AXCloseButton: synthesize Cmd+W to target PID
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: true), // 13 = kVK_ANSI_W
           let up = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: false) {
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(pid)
            up.postToPid(pid)
        }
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
                        service.onExternalWindowFocused?(wid, pidVal)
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
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let notifications: [String] = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXFocusedWindowChangedNotification,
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

    private static func readString(_ elem: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func readBool(_ elem: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &ref) == .success else { return nil }
        return (ref as? NSNumber)?.boolValue
    }

    private static func readFrame(_ elem: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func writeFrame(_ rect: CGRect, to elem: AXUIElement) {
        // Standard macOS AX resize->move->resize dance ensures windows crossing display boundaries resize cleanly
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
