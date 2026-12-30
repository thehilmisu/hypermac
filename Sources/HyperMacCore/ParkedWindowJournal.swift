import Foundation
import CoreGraphics

public struct ParkedWindowRecord: Codable, Equatable, Sendable {
    public var windowId: UInt32
    public var pid: Int32
    public var workspaceId: Int
    public var originalX: Double
    public var originalY: Double
    public var originalWidth: Double
    public var originalHeight: Double
    public var parkedX: Double
    public var parkedY: Double

    public var originalFrame: CGRect {
        CGRect(x: originalX, y: originalY, width: originalWidth, height: originalHeight)
    }

    public init(
        windowId: UInt32,
        pid: Int32,
        workspaceId: Int,
        originalFrame: CGRect,
        parkedOrigin: CGPoint
    ) {
        self.windowId = windowId
        self.pid = pid
        self.workspaceId = workspaceId
        self.originalX = originalFrame.origin.x
        self.originalY = originalFrame.origin.y
        self.originalWidth = originalFrame.size.width
        self.originalHeight = originalFrame.size.height
        self.parkedX = parkedOrigin.x
        self.parkedY = parkedOrigin.y
    }
}

/// Atomic disk journal (`~/.local/state/hypermac/parked.json`) ensuring windows parked at
/// the bottom-right 1px corner are always restored on quit, crash recovery, or `hypermacctl dispatch restoreparked`.
public final class ParkedWindowJournal {
    private let journalURL: URL
    private var entries: [UInt32: ParkedWindowRecord] = [:]
    private let lock = NSLock()

    public init(journalURL: URL = ParkedWindowJournal.defaultJournalURL()) {
        self.journalURL = journalURL
    }

    public static func defaultJournalURL() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".local/state/hypermac/parked.json")
    }

    /// Reads any leftover parked window records from an earlier crash or hard kill.
    public func loadStaleRecords() -> [ParkedWindowRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: journalURL),
              let decoded = try? JSONDecoder().decode([ParkedWindowRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    public func recordParked(_ record: ParkedWindowRecord) {
        lock.lock()
        entries[record.windowId] = record
        let snapshot = Array(entries.values)
        lock.unlock()
        persist(snapshot)
    }

    public func markUnparked(windowId: UInt32) {
        lock.lock()
        let removed = entries.removeValue(forKey: windowId)
        let snapshot = Array(entries.values)
        lock.unlock()
        if removed != nil {
            persist(snapshot)
        }
    }

    public func currentParkedRecords() -> [ParkedWindowRecord] {
        lock.lock()
        defer { lock.unlock() }
        return Array(entries.values)
    }

    public func parkedRecord(for windowId: UInt32) -> ParkedWindowRecord? {
        lock.lock()
        defer { lock.unlock() }
        return entries[windowId]
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: journalURL)
    }

    private func persist(_ records: [ParkedWindowRecord]) {
        let fm = FileManager.default
        if records.isEmpty {
            try? fm.removeItem(at: journalURL)
            return
        }
        let dir = journalURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: journalURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)
        }
    }
}
