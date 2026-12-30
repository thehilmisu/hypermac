import Foundation
import Darwin
import HyperMacLang

/// Lightweight POSIX Unix-domain socket server answering `hypermacctl` requests inside the single HyperMac process.
public final class UnixSocketServer {
    private let socketPath: String
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "com.hypermac.ipc-server", qos: .userInitiated)
    private let handler: (IPCRequest) -> IPCResponse

    public init(
        socketPath: String = IPCSocketConfig.socketPath,
        handler: @escaping (IPCRequest) -> IPCResponse
    ) {
        self.socketPath = socketPath
        self.handler = handler
    }

    @discardableResult
    public func start() -> Bool {
        stop()
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8CString)
        guard utf8.count <= maxLen else {
            close(fd)
            return false
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
            pathPtr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for (i, ch) in utf8.enumerated() {
                    dst[i] = ch
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, listen(fd, 16) == 0 else {
            close(fd)
            return false
        }

        chmod(socketPath, S_IRUSR | S_IWUSR)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        self.serverFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler { [socketPath] in
            close(fd)
            unlink(socketPath)
        }
        self.acceptSource = source
        source.resume()
        return true
    }

    public func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        serverFD = -1
    }

    private func acceptPendingConnections() {
        while serverFD >= 0 {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(serverFD, sa, &len)
                }
            }
            if clientFD < 0 { break }
            // On BSD/macOS, accepted sockets inherit O_NONBLOCK from serverFD; restore blocking mode + SO_NOSIGPIPE
            let cFlags = fcntl(clientFD, F_GETFL, 0)
            if cFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, cFlags & ~O_NONBLOCK)
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            handleClient(fd: clientFD)
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        var buffer = [UInt8](repeating: 0, count: 65536)
        var collected = Data()
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                collected.append(buffer, count: n)
                if collected.contains(0x0A) { // newline framed
                    break
                }
            } else {
                break
            }
        }

        let trimmedData: Data
        if let nl = collected.firstIndex(of: 0x0A) {
            trimmedData = collected[..<nl]
        } else {
            trimmedData = collected
        }

        let response: IPCResponse
        if let req = try? JSONDecoder().decode(IPCRequest.self, from: trimmedData) {
            if Thread.isMainThread {
                response = handler(req)
            } else {
                response = DispatchQueue.main.sync {
                    self.handler(req)
                }
            }
        } else {
            response = IPCResponse(ok: false, message: "Malformed IPCRequest payload")
        }

        if var outData = try? JSONEncoder().encode(response) {
            outData.append(0x0A)
            outData.withUnsafeBytes { rawPtr in
                if let base = rawPtr.baseAddress {
                    _ = write(fd, base, rawPtr.count)
                }
            }
        }
    }

    deinit {
        stop()
    }
}
