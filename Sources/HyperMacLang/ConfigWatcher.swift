import Foundation

public final class ConfigWatcher {
    private let configURL: URL
    private let queue = DispatchQueue(label: "com.hypermac.config-watcher", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileFD: Int32 = -1
    private var lastContentSignature: Data?
    private var debounceWorkItem: DispatchWorkItem?
    private let onChange: (URL) -> Void

    public init(configURL: URL = HyprlangParser.defaultConfigURL(), onChange: @escaping (URL) -> Void) {
        self.configURL = configURL
        self.onChange = onChange
    }

    public func start() {
        stop()
        let dirURL = configURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        lastContentSignature = try? Data(contentsOf: configURL)

        fileFD = open(dirURL.path, O_EVTONLY)
        guard fileFD >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileFD,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleCheck()
        }
        source.setCancelHandler { [fd = fileFD] in
            if fd >= 0 { close(fd) }
        }
        self.dirSource = source
        source.resume()
    }

    public func recordSelfWrite() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lastContentSignature = try? Data(contentsOf: self.configURL)
        }
    }

    public func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        dirSource?.cancel()
        dirSource = nil
        fileFD = -1
    }

    private func scheduleCheck() {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let currentData = try? Data(contentsOf: self.configURL) else { return }
            if currentData != self.lastContentSignature {
                self.lastContentSignature = currentData
                self.onChange(self.configURL)
            }
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + .milliseconds(60), execute: work)
    }

    deinit {
        stop()
    }
}
