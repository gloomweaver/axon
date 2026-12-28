import CryptoKit
import Foundation

/// Builds the golden image: a clean macOS with axon-daemon in it.
public enum VMInit {
    static func plist(_ port: Int) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>dev.axon.daemon</string>
        <key>ProgramArguments</key><array>
        <string>/usr/local/bin/axon-daemon</string><string>--http</string><string>0.0.0.0:\(port)</string>
        <string>--token-file</string><string>/Users/admin/.axon/token</string></array>
        <key>LimitLoadToSessionType</key><string>Aqua</string>
        <key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
        <key>StandardErrorPath</key><string>/tmp/axon-daemon.log</string>
        </dict></plist>
        """
    }

    /// Grants a program its permissions in the guest. Works only in the Cirrus image, where SIP is off.
    public static func grant(_ client: String, byPath: Bool = false, services: [String] = ["Accessibility", "ScreenCapture", "PostEvent"]) -> String {
        #"""
        set -euo pipefail
        dbs=("/Library/Application Support/com.apple.TCC/TCC.db")
        if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ]; then
          # macOS 27 keeps the user database in a per-user container. Ask tccd which file is open.
          user="$(sudo lsof -a -u "$(id -u)" -c tccd -Fn | sed -n 's|^n\(/private/var/containers/Data/ProtectedSystem/.*/com.apple.TCC/TCC.db\)$|\1|p' | sort -u)"
          [ "$(printf '%s\n' "$user" | wc -l)" -eq 1 ] && [ -n "$user" ]
          dbs+=("$user")
        else
          dbs+=("$HOME/Library/Application Support/com.apple.TCC/TCC.db")
        fi
        for db in "${dbs[@]}"; do
          for service in \#(services.joined(separator: " ")); do
            sudo sqlite3 -cmd ".timeout 10000" "$db" "INSERT OR REPLACE INTO access (service,client_type,client,auth_value,auth_reason,auth_version,indirect_object_identifier_type,indirect_object_identifier) VALUES ('kTCCService$service',\#(byPath ? 1 : 0),'\#(client)',2,0,1,NULL,'UNUSED');"
          done
        done
        """#
    }

    /// Without this, macOS covers the guest's screen with its monthly "bypass the window picker" question at the first screenshot.
    public static func captureApproval(_ client: String = "/usr/local/bin/axon-daemon") -> String {
        #"""
        d="$HOME/Library/Group Containers/group.com.apple.replayd"; f="$d/ScreenCaptureApprovals.plist"; b='\#(client)'
        mkdir -p "$d"; [ -f "$f" ] || plutil -create xml1 "$f"
        /usr/libexec/PlistBuddy -c "Delete :$b" "$f" 2>/dev/null
        now="$(date -u)"; later="$(date -u -v+20y)"
        /usr/libexec/PlistBuddy -c "Add :$b dict" -c "Add :$b:kScreenCaptureAlertableUsageCount integer 1" -c "Add :$b:kScreenCaptureApprovalLastAlerted date $later" -c "Add :$b:kScreenCaptureApprovalLastUsed date $now" -c "Add :$b:kScreenCapturePrivacyHintDate date $later" -c "Add :$b:kScreenCapturePrivacyHintPolicy integer 630720000" "$f"
        killall replayd 2>/dev/null; true
        """#
    }

    /// For the browser of a profile. The signature is checked, because Google offers no fixed version to compare with.
    static let chrome = #"""
        set -euo pipefail
        cd /tmp
        curl -fsSL -o chrome.dmg https://dl.google.com/chrome/mac/universal/stable/GGRO/googlechrome.dmg
        hdiutil attach -nobrowse -quiet -mountpoint /tmp/chrome chrome.dmg
        codesign --verify --deep -R '=anchor apple generic and certificate leaf[subject.OU] = "EQHXZ8M8AV"' "/tmp/chrome/Google Chrome.app"
        cp -R "/tmp/chrome/Google Chrome.app" /Applications/
        hdiutil detach -quiet /tmp/chrome
        rm chrome.dmg
        """#

    /// Copies the current daemon into a running VM and starts it there.
    static func hasThisDaemon(_ tart: Tart, _ vm: String) async throws -> Bool {
        let sum = SHA256.hash(data: try Data(contentsOf: Config.daemon)).map { String(format: "%02x", $0) }.joined()
        return try await tart.guest(vm, "shasum -a 256 /usr/local/bin/axon-daemon || true").hasPrefix(sum)
    }
    public static func deploy(_ tart: Tart, _ vm: String, port: Int = VMConfig().port) async throws {
        let bin = try Data(contentsOf: Config.daemon)
        try await tart.guest(
            vm, "cat > /tmp/axon-daemon && sudo mkdir -p /usr/local/bin && sudo install -m 755 -o root -g wheel /tmp/axon-daemon /usr/local/bin/axon-daemon && rm /tmp/axon-daemon", input: bin)
        guard try await hasThisDaemon(tart, vm) else { throw AxonError("The daemon was damaged on its way into the guest.") }
        let file = "/Library/LaunchAgents/dev.axon.daemon.plist"
        try await tart.guest(vm, "sudo tee \(file) >/dev/null && sudo chown root:wheel \(file) && sudo chmod 644 \(file)", input: Data(plist(port).utf8))
        try await tart.guest(vm, "bash", input: Data(grant("/usr/local/bin/axon-daemon", byPath: true).utf8))
        try await tart.guest(vm, "bash", input: Data(captureApproval().utf8))
        try await tart.guest(vm, "sudo launchctl bootout gui/$(id -u)/dev.axon.daemon 2>/dev/null; sudo launchctl bootstrap gui/$(id -u) \(file)")
    }

    public static func run(force: Bool = false, tart: Tart = Tart(), vm: VMConfig = VMConfig(), log: (String) -> Void) async throws {
        if try await tart.info(vm.base) != nil, !force { return log("\(vm.base) already exists. Use --force to rebuild it.") }
        if let c = Config.checkout {
            log("Building the daemon")
            let r = try await Programs.run("swift", ["build", "-c", "release", "--package-path", c.appendingPathComponent("daemon").path, "--product", "axon-daemon"])
            guard r.code == 0 else { throw AxonError("The daemon did not build:\n\(r.stdout)\(r.stderr)") }
        }
        // Work on a separate name, so a failed run never leaves a half-made golden image.
        let draft = "\(vm.base)-draft"
        try await tart.remove(draft)
        log("Cloning \(vm.image) (the first time downloads about 34 GB)")
        try await tart.ok(["clone", vm.image, draft])
        try await tart.ok(["set", draft, "--cpu", "4", "--memory", "8192", "--display", "1440x900"])
        log("Booting the draft and installing the daemon")
        try await tart.boot(draft, headless: true, suspendable: false)
        try await tart.waitForGuest(draft)
        try await deploy(tart, draft, port: vm.port)
        try await tart.guest(draft, "for i in {1..60}; do curl -sf http://127.0.0.1:\(vm.port)/health | grep -q '\"accessibility\":true' && exit 0; sleep 1; done; cat /tmp/axon-daemon.log; exit 1")
        log("Installing Chrome")
        try await tart.guest(draft, "bash", input: Data(chrome.utf8))
        log("Shutting down cleanly")
        try await tart.shutDown(draft, "sudo shutdown -h now")
        try await tart.remove(vm.base)
        try await tart.ok(["rename", draft, vm.base])
        log("\(vm.base) is ready")
    }
}
