import Foundation
import CoreGraphics
import HyperMacLang

/// Solves a CSS / Hyprland cubic-bezier(x1, y1, x2, y2) curve accurately,
/// supporting overshoot control points (y < 0 or y > 1).
public struct UnitBezier: Sendable, Equatable {
    private let cx: Double
    private let bx: Double
    private let ax: Double
    private let cy: Double
    private let by: Double
    private let ay: Double

    public init(x1: Double, y1: Double, x2: Double, y2: Double) {
        let clampedX1 = min(max(x1, 0.0), 1.0)
        let clampedX2 = min(max(x2, 0.0), 1.0)
        self.cx = 3.0 * clampedX1
        self.bx = 3.0 * (clampedX2 - clampedX1) - self.cx
        self.ax = 1.0 - self.cx - self.bx

        self.cy = 3.0 * y1
        self.by = 3.0 * (y2 - y1) - self.cy
        self.ay = 1.0 - self.cy - self.by
    }

    public init(curve: BezierCurveDef) {
        self.init(x1: curve.x1, y1: curve.y1, x2: curve.x2, y2: curve.y2)
    }

    @inline(__always)
    private func sampleCurveX(_ t: Double) -> Double {
        ((ax * t + bx) * t + cx) * t
    }

    @inline(__always)
    private func sampleCurveY(_ t: Double) -> Double {
        ((ay * t + by) * t + cy) * t
    }

    @inline(__always)
    private func sampleCurveDerivativeX(_ t: Double) -> Double {
        (3.0 * ax * t + 2.0 * bx) * t + cx
    }

    private func solveCurveX(_ x: Double, epsilon: Double = 1e-6) -> Double {
        var t2 = x
        // Fast Newton-Raphson iterations
        for _ in 0..<8 {
            let x2 = sampleCurveX(t2) - x
            if abs(x2) < epsilon { return t2 }
            let d2 = sampleCurveDerivativeX(t2)
            if abs(d2) < 1e-6 { break }
            t2 -= x2 / d2
        }

        // Fallback bisection
        var t0 = 0.0
        var t1 = 1.0
        t2 = x
        if t2 < t0 { return t0 }
        if t2 > t1 { return t1 }

        while t0 < t1 {
            let x2 = sampleCurveX(t2)
            if abs(x2 - x) < epsilon { return t2 }
            if x > x2 {
                t0 = t2
            } else {
                t1 = t2
            }
            t2 = (t1 - t0) * 0.5 + t0
            if (t1 - t0) < epsilon { break }
        }
        return t2
    }

    public func evaluate(at progress: Double) -> Double {
        if progress <= 0.0 { return 0.0 }
        if progress >= 1.0 { return 1.0 }
        return sampleCurveY(solveCurveX(progress))
    }
}

public struct WindowAnimationTrack: Sendable {
    public var windowId: UInt32
    public var startFrame: CGRect
    public var targetFrame: CGRect
    public var startTime: TimeInterval
    public var duration: TimeInterval
    public var bezier: UnitBezier

    public init(
        windowId: UInt32,
        startFrame: CGRect,
        targetFrame: CGRect,
        startTime: TimeInterval,
        duration: TimeInterval,
        bezier: UnitBezier
    ) {
        self.windowId = windowId
        self.startFrame = startFrame
        self.targetFrame = targetFrame
        self.startTime = startTime
        self.duration = duration
        self.bezier = bezier
    }

    public func isFinished(at now: TimeInterval) -> Bool {
        duration <= 0.001 || (now - startTime) >= duration
    }

    public func frame(at now: TimeInterval) -> CGRect {
        if isFinished(at: now) {
            return targetFrame
        }
        let rawProgress = max(0.0, min(1.0, (now - startTime) / duration))
        let t = CGFloat(bezier.evaluate(at: rawProgress))
        return CGRect(
            x: startFrame.origin.x + (targetFrame.origin.x - startFrame.origin.x) * t,
            y: startFrame.origin.y + (targetFrame.origin.y - startFrame.origin.y) * t,
            width: max(40, startFrame.size.width + (targetFrame.size.width - startFrame.size.width) * t),
            height: max(40, startFrame.size.height + (targetFrame.size.height - startFrame.size.height) * t)
        )
    }
}

public final class WindowAnimator {
    private var tracks: [UInt32: WindowAnimationTrack] = [:]

    public init() {}

    public var hasActiveAnimations: Bool {
        !tracks.isEmpty
    }

    public func isAnimating(windowId: UInt32) -> Bool {
        tracks[windowId] != nil
    }

    /// Queues an interpolated bezier track if animations are enabled and duration > 5ms.
    /// Returns `true` when an async animation track was started, or `false` when the caller must apply `targetFrame` immediately.
    @discardableResult
    public func animate(
        windowId: UInt32,
        from currentFrame: CGRect,
        to targetFrame: CGRect,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        config: HyperConfig
    ) -> Bool {
        let rule = config.animations["windows"]
        let enabled = config.animationsEnabled && (rule?.enabled ?? true)
        let duration = enabled ? (rule?.durationSeconds ?? 0.18) : 0.0

        let effectiveStart = tracks[windowId]?.frame(at: now) ?? currentFrame
        if duration <= 0.005 || effectiveStart.equalTo(targetFrame) {
            tracks.removeValue(forKey: windowId)
            return false
        }

        let curveName = rule?.curveName ?? "easeOutQuint"
        let curveDef = config.beziers[curveName] ?? .defaultEaseOutQuint
        tracks[windowId] = WindowAnimationTrack(
            windowId: windowId,
            startFrame: effectiveStart,
            targetFrame: targetFrame,
            startTime: now,
            duration: duration,
            bezier: UnitBezier(curve: curveDef)
        )
        return true
    }

    public func cancel(windowId: UInt32) {
        tracks.removeValue(forKey: windowId)
    }

    public func cancelAll() {
        tracks.removeAll()
    }

    /// Steps all active animations at `now`, returning `(interpolatedFrames, finishedFinalFrames)`.
    public func step(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> (active: [UInt32: CGRect], completed: [UInt32: CGRect]) {
        var active: [UInt32: CGRect] = [:]
        var completed: [UInt32: CGRect] = [:]
        var finishedIds: [UInt32] = []

        for (id, track) in tracks {
            if track.isFinished(at: now) {
                completed[id] = track.targetFrame
                finishedIds.append(id)
            } else {
                active[id] = track.frame(at: now)
            }
        }
        for id in finishedIds {
            tracks.removeValue(forKey: id)
        }
        return (active, completed)
    }

    public func currentInterpolatedFrame(for windowId: UInt32, fallback: CGRect, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> CGRect {
        tracks[windowId]?.frame(at: now) ?? fallback
    }
}
