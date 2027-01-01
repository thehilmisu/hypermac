import Foundation
import CoreGraphics
import HyperMacLang

public enum SplitAxis: String, Codable, Equatable, Sendable {
    case horizontal // Left | Right
    case vertical   // Top / Bottom

    public var toggled: SplitAxis {
        self == .horizontal ? .vertical : .horizontal
    }
}

/// Binary Space Partitioning tree implementing Hyprland's `dwindle` (Fibonacci spiral) layout.
public indirect enum DwindleNode: Codable, Equatable, Sendable {
    case leaf(UInt32)
    case split(axis: SplitAxis, ratio: Double, first: DwindleNode, second: DwindleNode)

    public var allWindowIds: [UInt32] {
        switch self {
        case .leaf(let id):
            return [id]
        case .split(_, _, let first, let second):
            return first.allWindowIds + second.allWindowIds
        }
    }

    public func contains(_ id: UInt32) -> Bool {
        switch self {
        case .leaf(let leafId):
            return leafId == id
        case .split(_, _, let first, let second):
            return first.contains(id) || second.contains(id)
        }
    }

    /// Inserts `newId` splitting `anchorId` (or the deepest leaf if `anchorId` is nil/missing)
    /// along the Fibonacci spiral axis determined by the cell's aspect ratio.
    public func inserting(
        _ newId: UInt32,
        near anchorId: UInt32?,
        in bounds: CGRect,
        defaultRatio: Double = 0.5,
        forceSplit: Int = 0
    ) -> DwindleNode {
        if contains(newId) { return self }
        let targetId = (anchorId != nil && contains(anchorId!)) ? anchorId! : allWindowIds.last!
        return insertingRecursive(
            newId,
            targetId: targetId,
            rect: bounds,
            depth: 0,
            defaultRatio: defaultRatio,
            forceSplit: forceSplit
        )
    }

    private func insertingRecursive(
        _ newId: UInt32,
        targetId: UInt32,
        rect: CGRect,
        depth: Int,
        defaultRatio: Double,
        forceSplit: Int
    ) -> DwindleNode {
        switch self {
        case .leaf(let existingId):
            guard existingId == targetId else { return self }
            let axis: SplitAxis
            if rect.width >= rect.height {
                axis = .horizontal
            } else {
                axis = .vertical
            }
            if forceSplit == 1 {
                return .split(axis: axis, ratio: defaultRatio, first: .leaf(newId), second: .leaf(existingId))
            } else {
                return .split(axis: axis, ratio: defaultRatio, first: .leaf(existingId), second: .leaf(newId))
            }

        case .split(let axis, let ratio, let first, let second):
            let (r1, r2) = Self.subdivide(rect: rect, axis: axis, ratio: ratio, gap: 0)
            if first.contains(targetId) {
                return .split(
                    axis: axis,
                    ratio: ratio,
                    first: first.insertingRecursive(newId, targetId: targetId, rect: r1, depth: depth + 1, defaultRatio: defaultRatio, forceSplit: forceSplit),
                    second: second
                )
            } else {
                return .split(
                    axis: axis,
                    ratio: ratio,
                    first: first,
                    second: second.insertingRecursive(newId, targetId: targetId, rect: r2, depth: depth + 1, defaultRatio: defaultRatio, forceSplit: forceSplit)
                )
            }
        }
    }

    public func removing(_ targetId: UInt32) -> DwindleNode? {
        switch self {
        case .leaf(let id):
            return id == targetId ? nil : self
        case .split(let axis, let ratio, let first, let second):
            let newFirst = first.removing(targetId)
            let newSecond = second.removing(targetId)
            switch (newFirst, newSecond) {
            case (nil, nil):
                return nil
            case (let f?, nil):
                return f
            case (nil, let s?):
                return s
            case (let f?, let s?):
                return .split(axis: axis, ratio: ratio, first: f, second: s)
            }
        }
    }

    public func swapping(_ a: UInt32, _ b: UInt32) -> DwindleNode {
        guard a != b else { return self }
        switch self {
        case .leaf(let id):
            if id == a { return .leaf(b) }
            if id == b { return .leaf(a) }
            return self
        case .split(let axis, let ratio, let first, let second):
            return .split(
                axis: axis,
                ratio: ratio,
                first: first.swapping(a, b),
                second: second.swapping(a, b)
            )
        }
    }

    /// Puts `newId` into the exact slot of `oldId`, keeping every split ratio intact.
    public func replacing(_ oldId: UInt32, with newId: UInt32) -> DwindleNode {
        contains(newId) ? self : swapping(oldId, newId)
    }

    public func togglingSplit(around targetId: UInt32) -> DwindleNode {
        switch self {
        case .leaf:
            return self
        case .split(let axis, let ratio, let first, let second):
            if case .leaf(let fId) = first, fId == targetId {
                return .split(axis: axis.toggled, ratio: ratio, first: first, second: second)
            }
            if case .leaf(let sId) = second, sId == targetId {
                return .split(axis: axis.toggled, ratio: ratio, first: first, second: second)
            }
            if first.contains(targetId) {
                return .split(axis: axis, ratio: ratio, first: first.togglingSplit(around: targetId), second: second)
            } else if second.contains(targetId) {
                return .split(axis: axis, ratio: ratio, first: first, second: second.togglingSplit(around: targetId))
            }
            return self
        }
    }

    public func adjustingRatio(around targetId: UInt32, delta: Double, preferredAxis: SplitAxis? = nil) -> DwindleNode {
        let result = adjustRatioInner(targetId: targetId, delta: delta, preferredAxis: preferredAxis)
        return result.node
    }

    private func adjustRatioInner(targetId: UInt32, delta: Double, preferredAxis: SplitAxis?) -> (node: DwindleNode, handled: Bool) {
        switch self {
        case .leaf:
            return (self, false)
        case .split(let axis, let ratio, let first, let second):
            let inFirst = first.contains(targetId)
            let inSecond = second.contains(targetId)
            guard inFirst || inSecond else { return (self, false) }

            if inFirst {
                let sub = first.adjustRatioInner(targetId: targetId, delta: delta, preferredAxis: preferredAxis)
                if sub.handled {
                    return (.split(axis: axis, ratio: ratio, first: sub.node, second: second), true)
                }
            } else {
                let sub = second.adjustRatioInner(targetId: targetId, delta: delta, preferredAxis: preferredAxis)
                if sub.handled {
                    return (.split(axis: axis, ratio: ratio, first: first, second: sub.node), true)
                }
            }

            if let preferredAxis, preferredAxis != axis {
                return (self, false)
            }

            let signedDelta = inFirst ? delta : -delta
            let clamped = min(max(ratio + signedDelta, 0.15), 0.85)
            return (.split(axis: axis, ratio: clamped, first: first, second: second), true)
        }
    }

    public func computeFrames(in rect: CGRect, gapsIn: CGFloat) -> [UInt32: CGRect] {
        var out: [UInt32: CGRect] = [:]
        populateFrames(rect: rect, gapsIn: gapsIn, into: &out)
        return out
    }

    private func populateFrames(rect: CGRect, gapsIn: CGFloat, into out: inout [UInt32: CGRect]) {
        switch self {
        case .leaf(let id):
            out[id] = rect.integral
        case .split(let axis, let ratio, let first, let second):
            let (r1, r2) = Self.subdivide(rect: rect, axis: axis, ratio: ratio, gap: gapsIn * 2.0)
            first.populateFrames(rect: r1, gapsIn: gapsIn, into: &out)
            second.populateFrames(rect: r2, gapsIn: gapsIn, into: &out)
        }
    }

    public static func subdivide(rect: CGRect, axis: SplitAxis, ratio: Double, gap: CGFloat) -> (CGRect, CGRect) {
        let clampedRatio = CGFloat(min(max(ratio, 0.15), 0.85))
        switch axis {
        case .horizontal:
            let availableW = max(80, rect.width - gap)
            let w1 = round(availableW * clampedRatio)
            let w2 = max(40, availableW - w1)
            let r1 = CGRect(x: rect.minX, y: rect.minY, width: w1, height: rect.height)
            let r2 = CGRect(x: rect.minX + w1 + gap, y: rect.minY, width: w2, height: rect.height)
            return (r1, r2)
        case .vertical:
            let availableH = max(80, rect.height - gap)
            let h1 = round(availableH * clampedRatio)
            let h2 = max(40, availableH - h1)
            let r1 = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: h1)
            let r2 = CGRect(x: rect.minX, y: rect.minY + h1 + gap, width: rect.width, height: h2)
            return (r1, r2)
        }
    }
}

public struct SideDockItem: Equatable, Sendable {
    public var windowId: UInt32
    public var side: Direction // .left or .right
    public var aspectRatio: CGFloat // width / height, e.g. ~0.48 for iPhone Simulator

    public init(windowId: UInt32, side: Direction, aspectRatio: CGFloat) {
        self.windowId = windowId
        self.side = side == .left ? .left : .right
        self.aspectRatio = min(max(aspectRatio, 0.30), 1.60)
    }
}

public enum LayoutSolver {
    /// Solves a complete workspace layout including outer gaps, optional aspect-locked `side-dock` columns
    /// (for iOS Simulator / Android Emulator), and `dwindle` or `master` main tiles.
    public static func solveWorkspace(
        usableBounds: CGRect,
        layoutKind: LayoutKind,
        dwindleRoot: DwindleNode?,
        orderedTiledIds: [UInt32],
        sideDockItems: [SideDockItem],
        config: HyperConfig
    ) -> [UInt32: CGRect] {
        let gapsOut = CGFloat(config.general.gapsOut)
        let gapsIn = CGFloat(config.general.gapsIn)
        let innerGapSpan = gapsIn * 2.0

        var canvas = usableBounds.insetBy(dx: gapsOut, dy: gapsOut)
        if canvas.width < 100 || canvas.height < 100 {
            canvas = usableBounds
        }

        var frames: [UInt32: CGRect] = [:]

        // 1. Carve out Left and Right aspect-locked side-dock columns if any simulator/emulator windows exist
        let leftDock = sideDockItems.filter { $0.side == .left }
        let rightDock = sideDockItems.filter { $0.side != .left }
        let hasMainTiles = !orderedTiledIds.isEmpty

        if !leftDock.isEmpty {
            let colWidth = computeDockColumnWidth(
                items: leftDock,
                canvas: canvas,
                maxFraction: hasMainTiles ? CGFloat(config.general.sideDockFractionMax) : 0.95,
                gapSpan: innerGapSpan
            )
            let dockRect = CGRect(x: canvas.minX, y: canvas.minY, width: colWidth, height: canvas.height)
            layoutDockColumn(items: leftDock, in: dockRect, gapSpan: innerGapSpan, into: &frames)
            if hasMainTiles {
                canvas.origin.x += colWidth + innerGapSpan
                canvas.size.width = max(120, canvas.size.width - colWidth - innerGapSpan)
            }
        }

        if !rightDock.isEmpty {
            let colWidth = computeDockColumnWidth(
                items: rightDock,
                canvas: canvas,
                maxFraction: hasMainTiles ? CGFloat(config.general.sideDockFractionMax) : 0.95,
                gapSpan: innerGapSpan
            )
            let dockRect = CGRect(
                x: hasMainTiles ? (canvas.maxX - colWidth) : (canvas.midX - colWidth * 0.5),
                y: canvas.minY,
                width: colWidth,
                height: canvas.height
            )
            layoutDockColumn(items: rightDock, in: dockRect, gapSpan: innerGapSpan, into: &frames)
            if hasMainTiles {
                canvas.size.width = max(120, canvas.size.width - colWidth - innerGapSpan)
            }
        }

        guard !orderedTiledIds.isEmpty else {
            return frames
        }

        // 2. Layout main tiled windows using either Dwindle or Master
        switch layoutKind {
        case .dwindle:
            if let root = dwindleRoot {
                let tileFrames = root.computeFrames(in: canvas, gapsIn: gapsIn)
                for (id, rect) in tileFrames {
                    frames[id] = rect
                }
            } else {
                // Rebuild balanced fallback tree if nil
                var tempRoot: DwindleNode = .leaf(orderedTiledIds[0])
                for id in orderedTiledIds.dropFirst() {
                    tempRoot = tempRoot.inserting(id, near: nil, in: canvas, defaultRatio: config.dwindle.defaultSplitRatio)
                }
                for (id, rect) in tempRoot.computeFrames(in: canvas, gapsIn: gapsIn) {
                    frames[id] = rect
                }
            }

        case .master:
            let masterFrames = solveMaster(
                ids: orderedTiledIds,
                in: canvas,
                mfact: CGFloat(config.master.mfact),
                masterOnRight: config.master.masterOnRight,
                gapSpan: innerGapSpan
            )
            for (id, rect) in masterFrames {
                frames[id] = rect
            }
        }

        return frames
    }

    private static func computeDockColumnWidth(
        items: [SideDockItem],
        canvas: CGRect,
        maxFraction: CGFloat,
        gapSpan: CGFloat
    ) -> CGFloat {
        let count = CGFloat(items.count)
        let perItemHeight = max(120, (canvas.height - gapSpan * (count - 1)) / count)
        let widestDesired = items.map { perItemHeight * $0.aspectRatio }.max() ?? 320
        return round(min(widestDesired, canvas.width * maxFraction))
    }

    private static func layoutDockColumn(
        items: [SideDockItem],
        in columnRect: CGRect,
        gapSpan: CGFloat,
        into frames: inout [UInt32: CGRect]
    ) {
        let count = CGFloat(items.count)
        let slotHeight = max(120, (columnRect.height - gapSpan * (count - 1)) / count)

        for (index, item) in items.enumerated() {
            let slotY = columnRect.minY + CGFloat(index) * (slotHeight + gapSpan)
            // Preserve exact aspect ratio inside the dock slot without squishing
            var w = columnRect.width
            var h = w / item.aspectRatio
            if h > slotHeight {
                h = slotHeight
                w = h * item.aspectRatio
            }
            let centeredX = columnRect.minX + (columnRect.width - w) * 0.5
            let centeredY = slotY + (slotHeight - h) * 0.5
            frames[item.windowId] = CGRect(x: centeredX, y: centeredY, width: w, height: h).integral
        }
    }

    public static func solveMaster(
        ids: [UInt32],
        in canvas: CGRect,
        mfact: CGFloat,
        masterOnRight: Bool,
        gapSpan: CGFloat
    ) -> [UInt32: CGRect] {
        guard let masterId = ids.first else { return [:] }
        if ids.count == 1 {
            return [masterId: canvas.integral]
        }

        var out: [UInt32: CGRect] = [:]
        let availableW = max(120, canvas.width - gapSpan)
        let masterW = round(availableW * min(max(mfact, 0.2), 0.8))
        let stackW = max(80, availableW - masterW)

        let masterRect: CGRect
        let stackRect: CGRect
        if masterOnRight {
            stackRect = CGRect(x: canvas.minX, y: canvas.minY, width: stackW, height: canvas.height)
            masterRect = CGRect(x: canvas.minX + stackW + gapSpan, y: canvas.minY, width: masterW, height: canvas.height)
        } else {
            masterRect = CGRect(x: canvas.minX, y: canvas.minY, width: masterW, height: canvas.height)
            stackRect = CGRect(x: canvas.minX + masterW + gapSpan, y: canvas.minY, width: stackW, height: canvas.height)
        }
        out[masterId] = masterRect.integral

        let stackIds = Array(ids.dropFirst())
        let stackCount = CGFloat(stackIds.count)
        let eachH = max(60, (stackRect.height - gapSpan * (stackCount - 1)) / stackCount)
        for (idx, id) in stackIds.enumerated() {
            let y = stackRect.minY + CGFloat(idx) * (eachH + gapSpan)
            let h = (idx == stackIds.count - 1) ? max(60, stackRect.maxY - y) : eachH
            out[id] = CGRect(x: stackRect.minX, y: y, width: stackRect.width, height: h).integral
        }
        return out
    }
}

public enum DirectionalNavigator {
    /// Finds the nearest neighbor window in `direction` across visible windows (spanning multi-monitor frames seamlessly).
    public static func neighbor(
        from focusedId: UInt32,
        in direction: Direction,
        candidates: [UInt32: CGRect]
    ) -> UInt32? {
        guard let origin = candidates[focusedId] else { return nil }
        let originCenter = CGPoint(x: origin.midX, y: origin.midY)

        var bestId: UInt32?
        var bestScore = CGFloat.greatestFiniteMagnitude

        for (id, rect) in candidates where id != focusedId {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let dx = center.x - originCenter.x
            let dy = center.y - originCenter.y

            let primaryDistance: CGFloat
            let perpendicularDistance: CGFloat
            let overlapAmount: CGFloat

            switch direction {
            case .left:
                guard dx < -4 else { continue }
                primaryDistance = max(1, origin.minX - rect.maxX > 0 ? origin.minX - rect.maxX : -dx * 0.5)
                perpendicularDistance = abs(dy)
                overlapAmount = max(0, min(origin.maxY, rect.maxY) - max(origin.minY, rect.minY))
            case .right:
                guard dx > 4 else { continue }
                primaryDistance = max(1, rect.minX - origin.maxX > 0 ? rect.minX - origin.maxX : dx * 0.5)
                perpendicularDistance = abs(dy)
                overlapAmount = max(0, min(origin.maxY, rect.maxY) - max(origin.minY, rect.minY))
            case .up:
                guard dy < -4 else { continue }
                primaryDistance = max(1, origin.minY - rect.maxY > 0 ? origin.minY - rect.maxY : -dy * 0.5)
                perpendicularDistance = abs(dx)
                overlapAmount = max(0, min(origin.maxX, rect.maxX) - max(origin.minX, rect.minX))
            case .down:
                guard dy > 4 else { continue }
                primaryDistance = max(1, rect.minY - origin.maxY > 0 ? rect.minY - origin.maxY : dy * 0.5)
                perpendicularDistance = abs(dx)
                overlapAmount = max(0, min(origin.maxX, rect.maxX) - max(origin.minX, rect.minX))
            }

            let overlapBonus: CGFloat = overlapAmount > 8 ? 0.35 : 1.75
            let score = (primaryDistance + perpendicularDistance * 0.65) * overlapBonus
            if score < bestScore {
                bestScore = score
                bestId = id
            }
        }

        return bestId
    }
}
