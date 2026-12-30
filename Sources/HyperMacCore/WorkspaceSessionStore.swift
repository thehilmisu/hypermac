import Foundation
import CoreGraphics
import CryptoKit
import HyperMacLang

public struct SavedWindowAssignment: Codable, Equatable, Sendable {
    public var windowId: UInt32
    public var bundleId: String
    public var appName: String
    /// Privacy-preserving SHA-256 hash of `(bundleId + "\0" + normalizedTitle)` — raw window titles are never written to disk.
    public var titleHash: String
    public var workspaceId: Int
    public var placement: WindowPlacementMode
    public var floatingX: Double
    public var floatingY: Double
    public var floatingWidth: Double
    public var floatingHeight: Double
    public var orderIndex: Int

    public var floatingFrame: CGRect {
        CGRect(x: floatingX, y: floatingY, width: floatingWidth, height: floatingHeight)
    }

    public init(
        windowId: UInt32,
        bundleId: String,
        appName: String,
        titleHash: String,
        workspaceId: Int,
        placement: WindowPlacementMode,
        floatingFrame: CGRect,
        orderIndex: Int
    ) {
        self.windowId = windowId
        self.bundleId = bundleId
        self.appName = appName
        self.titleHash = titleHash
        self.workspaceId = workspaceId
        self.placement = placement
        self.floatingX = floatingFrame.origin.x
        self.floatingY = floatingFrame.origin.y
        self.floatingWidth = floatingFrame.size.width
        self.floatingHeight = floatingFrame.size.height
        self.orderIndex = orderIndex
    }

    public init(
        windowId: UInt32,
        bundleId: String,
        appName: String,
        rawTitle: String,
        workspaceId: Int,
        placement: WindowPlacementMode,
        floatingFrame: CGRect,
        orderIndex: Int
    ) {
        self.init(
            windowId: windowId,
            bundleId: bundleId,
            appName: appName,
            titleHash: Self.hashTitle(bundleId: bundleId, rawTitle: rawTitle),
            workspaceId: workspaceId,
            placement: placement,
            floatingFrame: floatingFrame,
            orderIndex: orderIndex
        )
    }

    public static func hashTitle(bundleId: String, rawTitle: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data("\(bundleId)\0\(trimmed)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public struct WorkspaceSessionSnapshot: Codable, Equatable, Sendable {
    public var activeWorkspaceByMonitorName: [String: Int]
    public var workspaceLayouts: [Int: LayoutKind]
    public var focusedWindowId: UInt32?
    public var windows: [SavedWindowAssignment]
    public var savedAtEpoch: Double

    public init(
        activeWorkspaceByMonitorName: [String: Int] = [:],
        workspaceLayouts: [Int: LayoutKind] = [:],
        focusedWindowId: UInt32? = nil,
        windows: [SavedWindowAssignment] = [],
        savedAtEpoch: Double = Date().timeIntervalSince1970
    ) {
        self.activeWorkspaceByMonitorName = activeWorkspaceByMonitorName
        self.workspaceLayouts = workspaceLayouts
        self.focusedWindowId = focusedWindowId
        self.windows = windows
        self.savedAtEpoch = savedAtEpoch
    }
}

/// Persists window-to-workspace assignments, split ordering, floating frames, and per-monitor active workspaces
/// across HyperMac restarts and app relaunches (`~/.local/state/hypermac/session.json`) with SHA-256 title privacy and `0600` permissions.
public final class WorkspaceSessionStore {
    private let sessionURL: URL
    private let lock = NSLock()
    private var isFrozenForShutdown = false
    private var restoredSnapshot: WorkspaceSessionSnapshot?
    private var consumedIndices: Set<Int> = []
    /// In-memory cache of windows seen earlier in the current run (e.g. if a window briefly hid and re-appeared).
    private var runtimeRememberedByWindowId: [UInt32: SavedWindowAssignment] = [:]

    public init(sessionURL: URL = WorkspaceSessionStore.defaultSessionURL()) {
        self.sessionURL = sessionURL
        self.restoredSnapshot = Self.readFromDisk(url: sessionURL)
    }

    public static func defaultSessionURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".local/state/hypermac/session.json")
    }

    public var initialSnapshot: WorkspaceSessionSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return restoredSnapshot
    }

    public func rememberRuntimeWindow(_ assignment: SavedWindowAssignment) {
        lock.lock()
        runtimeRememberedByWindowId[assignment.windowId] = assignment
        lock.unlock()
    }

    public struct ClaimedAssignment: Equatable, Sendable {
        public var assignment: SavedWindowAssignment
        /// `true` when this window existed earlier in the current HyperMac run (e.g. minimized or closed & reopened),
        /// as opposed to an initial cold-boot restore from `session.json`.
        public var isRuntimeReopen: Bool
    }

    /// Matches a newly discovered window against runtime memory or the saved session.
    public func claimSavedAssignmentWithSource(for meta: WindowMetadata) -> ClaimedAssignment? {
        lock.lock()
        defer { lock.unlock() }

        if let runtimeMatch = runtimeRememberedByWindowId.removeValue(forKey: meta.windowId),
           runtimeMatch.bundleId == meta.bundleId {
            // Also mark any matching snapshot slot consumed so it isn't double-claimed
            if let snap = restoredSnapshot,
               let idx = snap.windows.firstIndex(where: { $0.windowId == meta.windowId && $0.bundleId == meta.bundleId }) {
                consumedIndices.insert(idx)
            }
            return ClaimedAssignment(assignment: runtimeMatch, isRuntimeReopen: true)
        }

        guard let snap = restoredSnapshot else { return nil }

        // Tier 1: Exact CGWindowID + bundleId
        if let match = snap.windows.enumerated().first(where: { i, item in
            !consumedIndices.contains(i) &&
            item.windowId == meta.windowId &&
            item.bundleId == meta.bundleId
        }) {
            consumedIndices.insert(match.offset)
            return ClaimedAssignment(assignment: match.element, isRuntimeReopen: false)
        }

        // Tier 2: Same bundleId + exact non-empty SHA-256 titleHash
        let candidateHash = SavedWindowAssignment.hashTitle(bundleId: meta.bundleId, rawTitle: meta.title)
        if !candidateHash.isEmpty,
           let match = snap.windows.enumerated().first(where: { i, item in
               !consumedIndices.contains(i) &&
               item.bundleId == meta.bundleId &&
               !item.titleHash.isEmpty &&
               item.titleHash == candidateHash
           }) {
            consumedIndices.insert(match.offset)
            return ClaimedAssignment(assignment: match.element, isRuntimeReopen: false)
        }

        // Tier 3: Unique bundleId when that app had only 1 window in the saved session
        let sameBundleUnconsumed = snap.windows.enumerated().filter { i, item in
            !consumedIndices.contains(i) && !meta.bundleId.isEmpty && item.bundleId == meta.bundleId
        }
        let totalForBundle = snap.windows.filter { $0.bundleId == meta.bundleId }.count
        if totalForBundle == 1, let only = sameBundleUnconsumed.first {
            consumedIndices.insert(only.offset)
            return ClaimedAssignment(assignment: only.element, isRuntimeReopen: false)
        }

        return nil
    }

    public func claimSavedAssignment(for meta: WindowMetadata) -> SavedWindowAssignment? {
        claimSavedAssignmentWithSource(for: meta)?.assignment
    }

    public func freezeForShutdown() {
        lock.lock()
        isFrozenForShutdown = true
        lock.unlock()
    }

    public func save(_ snapshot: WorkspaceSessionSnapshot) {
        lock.lock()
        if isFrozenForShutdown {
            lock.unlock()
            return
        }
        if !snapshot.windows.isEmpty {
            restoredSnapshot = snapshot
            consumedIndices = Set(snapshot.windows.indices)
        }
        lock.unlock()

        guard !snapshot.windows.isEmpty else { return }
        let fm = FileManager.default
        let dir = sessionURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: sessionURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sessionURL.path)
        }
    }

    private static func readFromDisk(url: URL) -> WorkspaceSessionSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WorkspaceSessionSnapshot.self, from: data)
    }
}
