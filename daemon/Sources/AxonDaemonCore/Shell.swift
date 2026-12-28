import Darwin
import Foundation

/// Lets another thread stop a running call.
public final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}

public struct ShellResult {
    public var stdout = ""
    public var stderr = ""
    public var exitCode: Int32?
    public var timedOut = false
    public var cancelled = false
    public var truncated = false
}

public enum Shell {
    private static let lock = NSLock()
    private static var groups: Set<pid_t> = []
    private static let disclaim = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim")
        .map { unsafeBitCast($0, to: (@convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32).self) }

    /// Called on shutdown, so that stopping the daemon also stops what it started.
    public static func killAll() {
        lock.lock(); defer { lock.unlock() }
        for g in groups { kill(-g, SIGKILL) }
    }

    public static func run(_ command: String, timeout: TimeInterval, cancel: Cancellation = Cancellation(), limit: Int = 64_000) throws -> ShellResult {
        var out: [Int32] = [0, 0], err: [Int32] = [0, 0]
        guard pipe(&out) == 0 else { throw ToolError("pipe failed") }
        guard pipe(&err) == 0 else { close(out[0]); close(out[1]); throw ToolError("pipe failed") }
        defer { close(out[0]); close(err[0]) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, out[1], 1)
        posix_spawn_file_actions_adddup2(&actions, err[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, NSHomeDirectory())
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Own process group, so children can be killed too. No other descriptor leaks in.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        // Otherwise macOS lets every command use Axon's own Accessibility and Screen Recording permissions, and with those
        // a script could do what Guard refuses. This is how browsers and debuggers start programs of their own too.
        guard let disclaim, disclaim(&attr, 1) == 0 else { throw ToolError("Could not separate the command from Axon's permissions, so it was not run.") }

        let argv: [UnsafeMutablePointer<CChar>?] = ["/bin/zsh", "-lc", command].map { strdup($0) } + [nil]
        defer { for a in argv { free(a) } }
        var pid: pid_t = 0
        lock.lock()
        let rc = posix_spawn(&pid, "/bin/zsh", &actions, &attr, argv, environ)
        if rc == 0 { groups.insert(pid) }
        lock.unlock()
        close(out[1]); close(err[1])
        guard rc == 0 else { throw ToolError("Could not start the shell: \(String(cString: strerror(rc)))") }
        defer { lock.lock(); groups.remove(pid); lock.unlock() }

        for fd in [out[0], err[0]] { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
        var result = ShellResult()
        var data = [Data(), Data()]
        var open = [true, true]
        let fds = [out[0], err[0]]
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 32_768)
        var status: Int32 = 0
        var exited = false
        var grace: Date?

        while true {
            var p = (0..<2).map { pollfd(fd: open[$0] ? fds[$0] : -1, events: Int16(POLLIN), revents: 0) }
            _ = poll(&p, 2, exited ? 20 : 50)
            for i in 0..<2 where open[i] && p[i].revents != 0 {
                let n = read(fds[i], &buf, buf.count)
                if n > 0 {
                    let room = limit - data[i].count
                    if room > 0 { data[i].append(contentsOf: buf[0..<min(n, room)]) }
                    if n > room { result.truncated = true }
                } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
                    open[i] = false
                }
            }
            if !exited && waitpid(pid, &status, WNOHANG) == pid { exited = true; grace = Date().addingTimeInterval(0.3) }
            if exited {
                // A background child may hold the pipe open; do not wait for it.
                if !(open[0] || open[1]) || Date() > grace! { break }
            } else if cancel.isCancelled || Date() > deadline {
                if cancel.isCancelled { result.cancelled = true } else { result.timedOut = true }
                kill(-pid, SIGKILL)
                waitpid(pid, &status, 0)
                break
            }
        }
        if !result.timedOut && !result.cancelled {
            result.exitCode = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        }
        result.stdout = String(decoding: data[0], as: UTF8.self)
        result.stderr = String(decoding: data[1], as: UTF8.self)
        return result
    }
}
