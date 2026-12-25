import Foundation

/// The Linux worker VM. Xpra gives it a desktop without a screen, so each window can appear on the Mac on its own.
public final class LinuxSandbox: SandboxControl, @unchecked Sendable {
    public let tart: Tart, base: String, session: String, workspace: URL
    /// Shows the Linux windows on the Mac. Without it they stay hidden, but the agent can still use them.
    @MainActor public var windows: XpraWindows?
    @MainActor public var screen = CGSize(width: 2880, height: 1800)
    @MainActor public var onAttach: (XpraClient) -> Void = { _ in }
    @MainActor private var viewer: XpraClient?
    /// Set before the VM starts.
    var extras = VMExtras()
    private(set) var ssh: [String] = []
    private let browsing = BrowserTools.State()
    /// Stopping the VM would close these windows and lose unsaved work.
    @MainActor public var inUse: Bool { windows != nil && viewer?.hasWindows == true }
    public init(tart: Tart = Tart(), base: String? = nil, session: String? = nil, workspace: URL = VMConfig().workspace) {
        self.tart = tart; self.base = base ?? env("AXON_LINUX_BASE", "axon-linux-base"); self.session = session ?? env("AXON_LINUX_SESSION", "axon-linux"); self.workspace = workspace
    }

    public func boot() async throws {
        if try await tart.info(session) == nil {
            guard try await tart.info(base) != nil else { throw AxonError("There is no \(base) image yet. Build it with: axon vm init --linux") }
            try await tart.ok(["clone", base, session])
        }
        // Tart cannot suspend Linux guests, so this one stops and boots in a few seconds instead.
        if try await tart.info(session)?.running != true { try await tart.boot(session, headless: true, share: workspace, suspendable: false, vnc: false, extras: extras) }
        try await tart.waitForGuest(session)
        try await tart.guest(
            session,
            "for i in $(seq 150); do [ -S /run/user/1000/xpra/100/socket ] && DISPLAY=:100 xwininfo -root >/dev/null 2>&1 && exit 0; sleep 0.2; done; journalctl _UID=1000 -t xpra --no-pager | tail -5; exit 1",
            shell: "/bin/bash")
        ssh = try await tart.ssh(session, shell: "/bin/bash", viaSocket: extras.viaSocket)
    }
    /// Connects the windows. A new connection replaces an older one.
    @MainActor @discardableResult
    public func attach() async throws -> XpraClient {
        detach()
        let c = windowsCommand
        func open() async throws -> XpraClient {
            try await XpraClient(program: c.program, args: c.args, screen: screen, windows: windows) { [weak self] in self?.onAttach($0) }
        }
        // Just after boot the socket can exist before the server answers on it.
        for _ in 0..<5 {
            if let v = try? await open() { viewer = v; return v }
            try await Task.sleep(for: .milliseconds(500))
        }
        let v = try await open()
        viewer = v
        return v
    }
    @MainActor func detach() { if let v = viewer { v.stop(); windows?.ended("Closed.") }; viewer = nil }
    public func connect() async throws -> ToolClient {
        try await boot()
        try await attach()
        let cua = try await MCPClient.stdio("ssh", ssh + ["/usr/local/bin/axon-cua"])
        let desktop = CuaDesktop.linux(cua: cua, shell: LinuxShell(tart: try Programs.path("tart"), vm: session))
        return BrowserTools(desktop, host: GuestBrowser(tart: tart, vm: session, linux: true) { [ssh] in ssh }, state: browsing)
    }
    /// Carries the Xpra protocol over SSH, so Xpra itself does not listen on the network. Works once the VM is up.
    public var windowsCommand: (program: String, args: [String]) { ("ssh", ssh + ["socat - UNIX-CONNECT:/run/user/1000/xpra/100/socket"]) }
    public func running() async -> Bool { (try? await tart.info(session)?.running) == true }

    public func reset() async throws { try await destroy(); try await boot() }
    public func destroy() async throws { browsing.active = false; await detach(); try await tart.remove(session) }
    public func suspend() async throws { browsing.active = false; await detach(); try await tart.stop(session) }
    public func peekURL() -> String? { nil }
    public func sharedFiles() async throws -> String { try await tart.guest(session, "ls -lA /mnt/shared/workspace", shell: "/bin/bash") }
}

/// Runs commands in the Linux guest. The local shell tool brings the time limit, the output limit and cancelling.
final class LinuxShell: ToolClient {
    private let local = LocalTools(highlight: false), prefix: String
    init(tart: String, vm: String) { prefix = "exec \(shellQuote(tart)) exec \(shellQuote(vm)) /bin/bash -lc " }
    func listTools() async throws -> [Tool] { try await local.listTools() }
    func call(_ name: String, _ args: JSON) async throws -> ToolOutput {
        guard name == "run_shell", let cmd = args["cmd"] as? String else { return ToolOutput("There is no tool named \(name).", isError: true) }
        return try await local.call("run_shell", args.merging(["cmd": prefix + shellQuote(cmd)]) { $1 })
    }
    func close() async {}
}

/// Builds the Linux image: Ubuntu, Xpra, cua-driver and a few apps.
public enum LinuxInit {
    static let image = env("AXON_LINUX_IMAGE", "ghcr.io/cirruslabs/ubuntu:latest")
    static let script = #"""
        set -euo pipefail
        export DEBIAN_FRONTEND=noninteractive
        sudo -E apt-get update -q
        sudo -E apt-get install -qy --no-install-recommends ca-certificates curl
        sudo curl -fsSL -o /usr/share/keyrings/xpra.asc https://xpra.org/xpra.asc
        . /etc/os-release
        echo "deb [signed-by=/usr/share/keyrings/xpra.asc arch=arm64] https://xpra.org $VERSION_CODENAME main" | sudo tee /etc/apt/sources.list.d/xpra.list
        sudo -E apt-get update -q
        sudo -E apt-get install -qy --no-install-recommends xpra-server xpra-x11 xpra-codecs xvfb xauth x11-utils xdotool xclip socat dbus-x11 at-spi2-core \
          fonts-dejavu-core fonts-noto-color-emoji adwaita-icon-theme librsvg2-common gnome-calculator gnome-text-editor nautilus epiphany-browser libnss3-tools
        # The package brings Google's own signed source for updates.
        curl -fsSL -o /tmp/chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_arm64.deb
        sudo -E apt-get install -qy --no-install-recommends /tmp/chrome.deb && rm /tmp/chrome.deb
        # Links open in Chrome, and its first start skips the welcome window.
        xdg-mime default google-chrome.desktop x-scheme-handler/http x-scheme-handler/https text/html
        mkdir -p ~/.config/google-chrome && touch ~/.config/google-chrome/'First Run'

        v=0.86.0; f=/tmp/cua.tar.gz
        curl -fsSL -o $f https://github.com/trycua/cua/releases/download/cua-driver-rs-v$v/cua-driver-rs-$v-linux-arm64.tar.gz
        echo "58766b1e06dd9d91f5f3bb992b5110dfd2f97db26cab09488dce371ff42eba4d  $f" | sha256sum -c
        sudo mkdir -p /opt/cua-driver && sudo tar -C /opt/cua-driver --strip-components=1 -xzf $f && rm $f

        # Apps started by D-Bus or systemd need the display too, and GTK must offer its accessibility tree.
        # Twice the pixels keep text sharp on the Mac's screen.
        mkdir -p ~/.config/environment.d ~/.config/systemd/user
        printf 'DISPLAY=:100\nXAUTHORITY=%s/.Xauthority\nGDK_BACKEND=x11\nGTK_A11Y=atspi\nNO_AT_BRIDGE=0\nGDK_SCALE=2\nQT_SCALE_FACTOR=2\n' "$HOME" > ~/.config/environment.d/axon.conf
        sudo tee /usr/local/bin/axon-cua >/dev/null <<'C'
        #!/bin/bash
        export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus CUA_TELEMETRY_ENABLED=0 CUA_DRIVER_RS_TELEMETRY_ENABLED=0
        set -a; . "$HOME/.config/environment.d/axon.conf"; set +a
        exec /opt/cua-driver/cua-driver mcp --legacy-mcp 2>/dev/null
        C
        sudo chmod 755 /usr/local/bin/axon-cua
        cat > ~/.config/systemd/user/axon-xpra.service <<'U'
        [Unit]
        Description=Axon desktop, one window at a time
        [Service]
        # A socket left by a hard stop would hold up the start for seconds.
        ExecStartPre=/bin/rm -rf %h/.xpra
        ExecStart=/usr/bin/xpra start :100 --daemon=no --dbus=no --mdns=no --notifications=no --audio=no --webcam=no --printing=no --file-transfer=no --open-files=no --open-url=no --html=off --ssh=no --start-new-commands=no --clipboard=yes --session-name=Axon
        Restart=always
        [Install]
        WantedBy=default.target
        U
        # The folder shared with the Mac.
        sudo mkdir -p /mnt/shared
        echo 'com.apple.virtio-fs.automount /mnt/shared virtiofs rw,nofail 0 0' | sudo tee -a /etc/fstab
        sudo loginctl enable-linger "$USER"
        sleep 1
        export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
        systemctl --user daemon-reload && systemctl --user enable --now axon-xpra
        # Only SSH may listen on the network, and only for Axon's own key.
        sudo systemctl disable --now xpra.socket xpra.service
        printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin no\nX11Forwarding no\n' | sudo tee /etc/ssh/sshd_config.d/00-axon.conf
        sudo systemctl disable --now ssh.socket || true
        sudo systemctl enable --now ssh.service
        sudo sshd -T | grep -x 'passwordauthentication no'
        gsettings set org.gnome.desktop.interface toolkit-accessibility true
        for i in $(seq 50); do [ -S $XDG_RUNTIME_DIR/xpra/100/socket ] && exit 0; sleep 0.2; done
        journalctl --user -u axon-xpra --no-pager | tail -20 >&2; exit 1
        """#

    public static func run(force: Bool = false, tart: Tart = Tart(), base: String = LinuxSandbox().base, log: (String) -> Void) async throws {
        if try await tart.info(base) != nil, !force { return log("\(base) already exists. Use --force to rebuild it.") }
        let draft = "\(base)-draft"
        try await tart.remove(draft)
        log("Cloning \(image) (the first time downloads about 5 GB)")
        try await tart.ok(["clone", image, draft])
        try await tart.ok(["set", draft, "--cpu", "4", "--memory", "4096"])
        log("Installing Xpra, cua-driver and apps")
        try await tart.boot(draft, headless: true, suspendable: false, vnc: false)
        try await tart.waitForGuest(draft)
        try await tart.guest(draft, "bash", input: Data(script.utf8), shell: "/bin/bash")
        log("Shutting down cleanly")
        try await tart.shutDown(draft, "sudo systemctl poweroff")
        try await tart.remove(base)
        try await tart.ok(["rename", draft, base])
        log("\(base) is ready")
    }
}
