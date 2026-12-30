import Foundation
import CoreGraphics
import Carbon.HIToolbox
import HyperMacLang

/// Global `CGEventTap` input engine running on its own dedicated real-time thread so UI/AX work on the main thread
/// can never cause system-wide typing or cursor lag.
public final class InputEventTap {
    private static let nxDeviceLeftAltMask: UInt64  = 0x00000020
    private static let nxDeviceRightAltMask: UInt64 = 0x00000040

    /// Schmitt-trigger hysteresis thresholds for yielding the Omarchy Top Bar to macOS's native Menu Bar.
    public static let topEdgeEnterThreshold: CGFloat = 3.0
    public static let topEdgeExitThreshold: CGFloat = 44.0

    public var onActionDispatched: ((DispatchAction) -> Void)?
    public var onMouseHoverQuartz: ((CGPoint) -> Void)?
    public var onMouseDragBegan: ((MouseDragAction, CGPoint) -> Void)?
    public var onMouseDragMoved: ((CGPoint) -> Void)?
    public var onMouseDragEnded: (() -> Void)?
    public var onTopScreenEdgeHoverChanged: ((Bool) -> Void)?
    /// Notifies when the user begins or ends a normal (unmodified) macOS left-mouse drag (e.g. dragging a floating game window's titlebar).
    public var onNativeMouseDragStateChanged: ((Bool) -> Void)?

    private var keyBinds: [KeyBindDef] = []
    private var mouseBinds: [MouseBindDef] = []
    private var monitorFrames: [CGRect] = []
    private var followMouseEnabled: Bool = false
    private let lock = NSLock()

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?

    private var isDraggingViaMod = false
    private var activeDragButton: Int?
    private var isPassthroughLeftButtonDown = false
    private var isNativeLeftDragActive = false
    private var isHoveringTopEdge = false

    public init(config: HyperConfig) {
        updateBindings(from: config)
    }

    public func updateBindings(from config: HyperConfig) {
        lock.lock()
        self.keyBinds = config.keyBinds
        self.mouseBinds = config.mouseBinds
        self.followMouseEnabled = config.input.followMouse
        lock.unlock()
    }

    public func updateMonitors(_ monitors: [MonitorDescriptor]) {
        lock.lock()
        self.monitorFrames = monitors.map(\.frame)
        lock.unlock()
    }

    @discardableResult
    public func start() -> Bool {
        stop()

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let engine = Unmanaged<InputEventTap>.fromOpaque(userInfo).takeUnretainedValue()
            return engine.handleEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else {
            return false
        }

        self.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source

        let readySem = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.lock.lock()
            self?.tapRunLoop = rl
            self?.lock.unlock()

            if let source {
                CFRunLoopAddSource(rl, source, .commonModes)
            }
            CGEvent.tapEnable(tap: tap, enable: true)
            readySem.signal()
            CFRunLoopRun()
        }
        thread.name = "com.hypermac.event-tap"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()
        _ = readySem.wait(timeout: .now() + .milliseconds(250))
        return true
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        lock.lock()
        let rl = tapRunLoop
        tapRunLoop = nil
        lock.unlock()

        if let rl {
            if let src = runLoopSource {
                CFRunLoopRemoveSource(rl, src, .commonModes)
            }
            CFRunLoopStop(rl)
        }
        eventTap = nil
        runLoopSource = nil
        tapThread = nil
    }

    /// Evaluates Schmitt-trigger top-edge hysteresis for a cursor position (exposed for unit testing).
    public static func evaluateTopEdgeHysteresis(
        currentlyYielding: Bool,
        cursorQuartz: CGPoint,
        monitorFrames: [CGRect]
    ) -> Bool {
        let localTopDistance: CGFloat
        if let mon = monitorFrames.first(where: { cursorQuartz.x >= $0.minX && cursorQuartz.x < $0.maxX && cursorQuartz.y >= $0.minY - 5 && cursorQuartz.y < $0.maxY }) {
            localTopDistance = cursorQuartz.y - mon.minY
        } else {
            localTopDistance = cursorQuartz.y
        }

        if !currentlyYielding {
            return localTopDistance <= topEdgeEnterThreshold
        } else {
            return localTopDistance <= topEdgeExitThreshold
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let activeMods = Self.extractModifiers(from: event.flags)

        switch type {
        case .keyDown:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            guard let keyName = Self.keyName(for: keyCode) else {
                return Unmanaged.passUnretained(event)
            }

            lock.lock()
            let matchedAction = keyBinds.first(where: {
                $0.key == keyName && $0.modifiers.matches(active: activeMods)
            })?.action
            lock.unlock()

            if let action = matchedAction {
                let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if !isAutorepeat || action.allowsKeyRepeat {
                    DispatchQueue.main.async { [weak self] in
                        self?.onActionDispatched?(action)
                    }
                }
                // Always swallow matched chord (even on suppressed key-repeat) so stray symbols never leak
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .mouseMoved:
            let loc = event.location
            lock.lock()
            let monFrames = self.monitorFrames
            let shouldFollowMouse = self.followMouseEnabled
            lock.unlock()

            let nextYield = Self.evaluateTopEdgeHysteresis(
                currentlyYielding: isHoveringTopEdge,
                cursorQuartz: loc,
                monitorFrames: monFrames
            )
            if nextYield != isHoveringTopEdge {
                isHoveringTopEdge = nextYield
                DispatchQueue.main.async { [weak self] in
                    self?.onTopScreenEdgeHoverChanged?(nextYield)
                }
            }

            if shouldFollowMouse {
                DispatchQueue.main.async { [weak self] in
                    self?.onMouseHoverQuartz?(loc)
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDown, .rightMouseDown:
            let btn = (type == .leftMouseDown) ? 0 : 1
            lock.lock()
            let matchedDrag = mouseBinds.first(where: {
                $0.button == btn && $0.modifiers.matches(active: activeMods)
            })?.action
            lock.unlock()

            if let dragAction = matchedDrag {
                isDraggingViaMod = true
                activeDragButton = btn
                let loc = event.location
                DispatchQueue.main.async { [weak self] in
                    self?.onMouseDragBegan?(dragAction, loc)
                }
                return nil
            }
            if btn == 0 {
                isPassthroughLeftButtonDown = true
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDragged, .rightMouseDragged:
            let btn = (type == .leftMouseDragged) ? 0 : 1
            if isDraggingViaMod && activeDragButton == btn {
                let loc = event.location
                DispatchQueue.main.async { [weak self] in
                    self?.onMouseDragMoved?(loc)
                }
                return nil
            }
            if btn == 0 && isPassthroughLeftButtonDown && !isNativeLeftDragActive {
                isNativeLeftDragActive = true
                DispatchQueue.main.async { [weak self] in
                    self?.onNativeMouseDragStateChanged?(true)
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseUp, .rightMouseUp:
            let btn = (type == .leftMouseUp) ? 0 : 1
            if isDraggingViaMod && activeDragButton == btn {
                isDraggingViaMod = false
                activeDragButton = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onMouseDragEnded?()
                }
                return nil
            }
            if btn == 0 {
                isPassthroughLeftButtonDown = false
                if isNativeLeftDragActive {
                    isNativeLeftDragActive = false
                    DispatchQueue.main.async { [weak self] in
                        self?.onNativeMouseDragStateChanged?(false)
                    }
                }
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    public static func extractModifiers(from flags: CGEventFlags) -> ModifierMask {
        var out: ModifierMask = []
        let raw = flags.rawValue

        if flags.contains(.maskAlternate) {
            let hasLeft = (raw & nxDeviceLeftAltMask) != 0
            let hasRight = (raw & nxDeviceRightAltMask) != 0
            if hasLeft { out.insert(.leftAlt) }
            if hasRight { out.insert(.rightAlt) }
            if !hasLeft && !hasRight { out.insert(.leftAlt) }
        }
        if flags.contains(.maskShift) { out.insert(.shift) }
        if flags.contains(.maskControl) { out.insert(.control) }
        if flags.contains(.maskCommand) { out.insert(.command) }
        return out
    }

    public static func keyName(for keyCode: UInt16) -> String? {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "a"
        case kVK_ANSI_B: return "b"
        case kVK_ANSI_C: return "c"
        case kVK_ANSI_D: return "d"
        case kVK_ANSI_E: return "e"
        case kVK_ANSI_F: return "f"
        case kVK_ANSI_G: return "g"
        case kVK_ANSI_H: return "h"
        case kVK_ANSI_I: return "i"
        case kVK_ANSI_J: return "j"
        case kVK_ANSI_K: return "k"
        case kVK_ANSI_L: return "l"
        case kVK_ANSI_M: return "m"
        case kVK_ANSI_N: return "n"
        case kVK_ANSI_O: return "o"
        case kVK_ANSI_P: return "p"
        case kVK_ANSI_Q: return "q"
        case kVK_ANSI_R: return "r"
        case kVK_ANSI_S: return "s"
        case kVK_ANSI_T: return "t"
        case kVK_ANSI_U: return "u"
        case kVK_ANSI_V: return "v"
        case kVK_ANSI_W: return "w"
        case kVK_ANSI_X: return "x"
        case kVK_ANSI_Y: return "y"
        case kVK_ANSI_Z: return "z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Return, kVK_ANSI_KeypadEnter: return "return"
        case kVK_Space: return "space"
        case kVK_Escape: return "escape"
        case kVK_Tab: return "tab"
        case kVK_Delete: return "delete"
        case kVK_ANSI_Minus: return "minus"
        case kVK_ANSI_Equal: return "equal"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_LeftArrow: return "left"
        case kVK_RightArrow: return "right"
        case kVK_UpArrow: return "up"
        case kVK_DownArrow: return "down"
        default: return nil
        }
    }

    deinit {
        stop()
    }
}
