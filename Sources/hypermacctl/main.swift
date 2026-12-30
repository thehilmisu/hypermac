import Foundation
import Darwin
import HyperMacLang

enum HyperMacCLI {
    static func printUsage() {
        let usage = """
        hypermacctl — Control CLI for HyperMac (Hyprland + Omarchy for macOS)

        Usage:
          hypermacctl [-j|--json] <command> [arguments...]

        Commands:
          version                         Show HyperMac engine version
          monitors                        List connected monitors and active workspaces
          workspaces                      List workspaces 1..9 and window counts
          activewindow                    Show currently focused window metadata & bounds
          clients                         List all managed windows across workspaces
          theme [list|next|<theme-name>]  List or switch active Omarchy theme
          dispatch <dispatcher> [arg]     Execute a Hyprland/Omarchy dispatcher (e.g. workspace 2, monocle 1)
          keyword <key> <value>           Live-mutate a config setting in memory (e.g. general:gaps_in 12)
          reload                          Hot-reload ~/.config/hypermac/hypermac.conf
        """
        print(usage)
    }

    static func parseArguments(_ rawArgs: [String]) -> IPCRequest? {
        var args = rawArgs
        var jsonMode = false
        args.removeAll { arg in
            if arg == "-j" || arg == "--json" {
                jsonMode = true
                return true
            }
            return false
        }

        guard let sub = args.first?.lowercased() else {
            return nil
        }
        let rest = Array(args.dropFirst())

        switch sub {
        case "version", "-v", "--version":
            return IPCRequest(command: .version, jsonOutput: jsonMode)
        case "monitors":
            return IPCRequest(command: .monitors, jsonOutput: jsonMode)
        case "workspaces":
            return IPCRequest(command: .workspaces, jsonOutput: jsonMode)
        case "activewindow":
            return IPCRequest(command: .activeWindow, jsonOutput: jsonMode)
        case "clients":
            return IPCRequest(command: .clients, jsonOutput: jsonMode)
        case "themes":
            return IPCRequest(command: .themes, jsonOutput: jsonMode)
        case "theme":
            guard let first = rest.first else {
                return IPCRequest(command: .themes, jsonOutput: jsonMode)
            }
            if first.lowercased() == "list" {
                return IPCRequest(command: .themes, jsonOutput: jsonMode)
            } else if first.lowercased() == "set", rest.count >= 2 {
                return IPCRequest(command: .setTheme(rest.dropFirst().joined(separator: " ")), jsonOutput: jsonMode)
            } else {
                return IPCRequest(command: .setTheme(rest.joined(separator: " ")), jsonOutput: jsonMode)
            }
        case "dispatch":
            guard let dispatcher = rest.first else { return nil }
            let arg = rest.dropFirst().joined(separator: " ")
            return IPCRequest(command: .dispatch(dispatcher: dispatcher, argument: arg), jsonOutput: jsonMode)
        case "keyword":
            guard !rest.isEmpty else { return nil }
            return IPCRequest(command: .keyword(rest.joined(separator: " ")), jsonOutput: jsonMode)
        case "reload":
            return IPCRequest(command: .reload, jsonOutput: jsonMode)
        default:
            return nil
        }
    }

    static func sendRequest(_ request: IPCRequest, socketPath: String = IPCSocketConfig.socketPath) -> Result<IPCResponse, Error> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(NSError(domain: "hypermacctl", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to open socket"]))
        }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 2, tv_usec: 500_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8CString)
        guard utf8.count <= maxLen else {
            return .failure(NSError(domain: "hypermacctl", code: 2, userInfo: [NSLocalizedDescriptionKey: "Socket path too long"]))
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
            pathPtr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for (i, ch) in utf8.enumerated() {
                    dst[i] = ch
                }
            }
        }

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return .failure(NSError(
                domain: "hypermacctl",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "HyperMac is not running (no socket at \(socketPath)). Launch HyperMac.app first."]
            ))
        }

        guard var payload = try? JSONEncoder().encode(request) else {
            return .failure(NSError(domain: "hypermacctl", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to encode IPC request"]))
        }
        payload.append(0x0A)
        payload.withUnsafeBytes { rawPtr in
            if let base = rawPtr.baseAddress {
                _ = write(fd, base, rawPtr.count)
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 {
                responseData.append(buf, count: n)
                if responseData.contains(0x0A) { break }
            } else {
                break
            }
        }

        let clean: Data
        if let nl = responseData.firstIndex(of: 0x0A) {
            clean = responseData[..<nl]
        } else {
            clean = responseData
        }

        guard let decoded = try? JSONDecoder().decode(IPCResponse.self, from: clean) else {
            return .failure(NSError(domain: "hypermacctl", code: 5, userInfo: [NSLocalizedDescriptionKey: "Invalid response from HyperMac"]))
        }
        return .success(decoded)
    }
}

let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.isEmpty || cliArgs.contains("-h") || cliArgs.contains("--help") || cliArgs.first == "help" {
    HyperMacCLI.printUsage()
    exit(0)
}

guard let req = HyperMacCLI.parseArguments(cliArgs) else {
    fputs("error: invalid hypermacctl command or missing arguments.\n\n", stderr)
    HyperMacCLI.printUsage()
    exit(1)
}

switch HyperMacCLI.sendRequest(req) {
case .success(let resp):
    if req.jsonOutput, let json = resp.jsonPayload {
        print(json)
    } else {
        print(resp.message)
    }
    exit(resp.ok ? 0 : 1)
case .failure(let err):
    fputs("error: \(err.localizedDescription)\n", stderr)
    exit(2)
}
