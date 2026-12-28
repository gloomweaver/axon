import Foundation

/// The private folder of one session, with the copies that its VM sees. A small shell process removes the folder and the VM
/// when this object ends, and also when Axon crashes or is killed, because it waits on a pipe that only Axon holds open.
final class ProfileFolder: @unchecked Sendable {
    let url: URL, vm: String
    var browser: URL { url.appendingPathComponent("browser") }
    private let lock: Int32, cleaner = Process(), hold = Pipe(), gone = Pipe()
    static let root = URL(fileURLWithPath: "/tmp")

    init(target: Mode, root: URL = ProfileFolder.root, tart: String? = nil) throws {
        let id = UUID().uuidString.lowercased()
        url = root.appendingPathComponent("axon-profile-\(id)")
        vm = "axon-profile-\(target == .vmLinux ? "linux" : "mac")-\(id.prefix(8))"
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        lock = open(url.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_CLOEXEC, 0o600)
        cleaner.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The guest may have taken the permissions away from its copy.
        cleaner.arguments = [
            "-c",
            """
            trap '' INT TERM HUP; cat >/dev/null
            if [ -n "$1" ] && "$1" list --source local --quiet | grep -qxF "$2"; then "$1" stop "$2" --timeout 5 >/dev/null; "$1" delete "$2" >/dev/null; fi
            chflags -RP nouchg "$3"; chmod -RP u+rwX "$3"; rm -rf "$3"
            """, "axon-cleanup", try tart ?? Programs.path("tart"), vm, url.path,
        ]
        cleaner.standardInput = hold; cleaner.standardOutput = gone; cleaner.standardError = FileHandle.nullDevice
        do { try cleaner.run() } catch { close(lock); try? FileManager.default.removeItem(at: url); throw error }
    }
    /// Deletes the VM and the folder, and returns when both are gone.
    func remove() async {
        try? hold.fileHandleForWriting.close()
        // The cleaner writes nothing, so its output ends when it does. `waitUntilExit` sometimes missed the exit and never returned.
        await withCheckedContinuation { k in
            DispatchQueue.global().async { [gone] in
                _ = gone.fileHandleForReading.readDataToEndOfFile(); k.resume()
            }
        }
    }
    deinit { try? hold.fileHandleForWriting.close(); close(lock) }

    /// Removes what an earlier session left behind when both Axon and its cleaner were stopped, such as in a power cut.
    static func sweep(_ tart: Tart, root: URL = ProfileFolder.root) async {
        let all = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { $0.has(#"\Aaxon-profile-[0-9a-f-]{36}\z"#) }
        var live: Set<String> = []
        for n in all {
            let dir = root.appendingPathComponent(n)
            var st = stat()
            guard lstat(dir.path, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFDIR else { continue }
            let fd = open(dir.appendingPathComponent("lock").path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
            if fd < 0 || flock(fd, LOCK_EX | LOCK_NB) != 0 {
                live.insert(String(n.dropFirst(13).prefix(8)))
            } else {
                _ = try? await Programs.run("chmod", ["-RP", "u+rwX", dir.path])
                try? FileManager.default.removeItem(at: dir)
            }
            if fd >= 0 { close(fd) }
        }
        for v in (try? await tart.list()) ?? [] where v.source == "local" && v.name.has(#"\Aaxon-profile-(mac|linux)-[0-9a-f]{8}\z"#) && !live.contains(String(v.name.suffix(8))) {
            try? await tart.remove(v.name)
        }
    }

    /// Copies a file or folder. On APFS this takes no time and no space until one side changes.
    static func copy(_ from: URL, to: URL) throws {
        if clonefile(from.path, to.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        // Another volume, or not APFS.
        guard [EXDEV, ENOTSUP].contains(errno) else { throw AxonError("Could not copy \(from.lastPathComponent): \(String(cString: strerror(errno)))") }
        try FileManager.default.copyItem(at: from, to: to)
    }
    /// Copies the saved browser, so that nothing the session does reaches it.
    func cloneBrowser(_ saved: URL) throws {
        let use = try BrowserLock(saved, alone: false)
        defer { withExtendedLifetime(use) {} }
        try Self.copy(saved, to: browser)
        for n in ["SingletonLock", "SingletonCookie", "SingletonSocket"] { unlink(browser.appendingPathComponent(n).path) }
    }
}

/// Setup writes to the saved browser, so nothing may copy it at that moment.
final class BrowserLock {
    private let fd: Int32
    init(_ saved: URL, alone: Bool) throws {
        fd = open(saved.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0, flock(fd, (alone ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            throw AxonError(alone ? "This profile is in use." : "This profile is being set up. Finish that first.")
        }
    }
    deinit { close(fd) }
}
