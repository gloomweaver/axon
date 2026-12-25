import AppKit
import AxonDaemonCore

let usage = """
    axon-daemon: macOS perception and input as an MCP server.

      axon-daemon --stdio [--highlight]
      axon-daemon --http HOST:PORT --token-file PATH [--highlight]
      axon-daemon --unix PATH [--highlight]
      axon-daemon --check      print permission status as JSON
    """

func die(_ m: String) -> Never {
    FileHandle.standardError.write(Data((m + "\n").utf8))
    exit(2)
}

func shutDown(_ code: Int32) -> Never {
    Shell.killAll()
    exit(code)
}

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

if args.contains("--check") {
    print("{\"accessibility\":\(AXIsProcessTrusted()),\"screen_recording\":\(CGPreflightScreenCaptureAccess()),\"post_events\":\(CGPreflightPostEventAccess())}")
    exit(0)
}

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let server = MCPServer(tools: AxonTools(highlight: args.contains("--highlight")))
var http: HTTPServer?

var signals: [DispatchSourceSignal] = []
for s in [SIGTERM, SIGINT, SIGHUP] {
    signal(s, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: s, queue: .global())
    src.setEventHandler { shutDown(0) }
    src.resume()
    signals.append(src)
}

do {
    if args.contains("--stdio") {
        Thread.detachNewThread {
            StdioTransport.run(server); shutDown(0)
        }
    } else if let spec = option("--http") {
        let parts = spec.split(separator: ":")
        guard parts.count == 2, let port = UInt16(parts[1]) else { die("--http takes HOST:PORT") }
        guard let file = option("--token-file") else { die("--http needs --token-file") }
        http = HTTPServer(server: server, address: .tcp(host: String(parts[0]), port: port)) {
            (try? String(contentsOfFile: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let bound = try http!.start()
        FileHandle.standardError.write(Data("listening on \(parts[0]):\(bound)\n".utf8))
    } else if let path = option("--unix") {
        http = HTTPServer(server: server, address: .unix(path: path), token: nil)
        try http!.start()
        FileHandle.standardError.write(Data("listening on \(path)\n".utf8))
    } else {
        die(usage)
    }
} catch { die("\(error)") }

// The main run loop keeps the list of running apps current and draws highlights.
app.run()
