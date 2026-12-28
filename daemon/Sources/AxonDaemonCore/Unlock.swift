import AppKit
import ApplicationServices

/// Electron and Chromium describe their pages only after an assistive client asks. This asks, once per app, and takes it back later.
final class Unlocker {
    private struct Asked { let attribute: String, launched: Date?; var used: Date }
    private var asked: [pid_t: Asked] = [:]
    private let lock = NSLock()
    /// The full tree costs the app some speed, so it is given up after this long without a read.
    private let idle: TimeInterval

    init(idle: TimeInterval = 120) { self.idle = idle }

    /// Electron has an attribute of its own, without the side effects of AXEnhancedUserInterface, which disturbs window
    /// managers and window animations. Chromium browsers know only the latter. Other apps need neither.
    static func attribute(_ root: AXUIElement, _ bundle: URL?) -> String? {
        if LiveElement.isSettable(root, "AXManualAccessibility") { return "AXManualAccessibility" }
        return bundle.map(isChromium) == true ? "AXEnhancedUserInterface" : nil
    }
    /// Every Chromium build carries this file in its framework.
    static func isChromium(_ bundle: URL) -> Bool {
        let dir = bundle.appendingPathComponent("Contents/Frameworks")
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.contains {
            $0.hasSuffix(".framework") && FileManager.default.fileExists(atPath: dir.appendingPathComponent("\($0)/Resources/chrome_100_percent.pak").path)
        } ?? false
    }

    /// Returns whether it has just asked. The app waits 2 s before it builds the tree, in case the request is taken back.
    func unlock(_ pid: pid_t, _ root: AXUIElement) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let app = Apps.onMain { NSRunningApplication(processIdentifier: pid) }
        if let a = asked[pid], a.launched == app?.launchDate {
            asked[pid]!.used = Date()
            return false
        }
        // Asking again would restart that wait, so this happens once. Someone else's request is left alone.
        guard let name = Self.attribute(root, app?.bundleURL), LiveElement.copy(root, name) as? Bool != true else { return false }
        AXUIElementSetAttributeValue(root, name as CFString, kCFBooleanTrue)
        asked[pid] = Asked(attribute: name, launched: app?.launchDate, used: Date())
        expire(pid)
        return true
    }

    private func expire(_ pid: pid_t) {
        DispatchQueue.global().asyncAfter(deadline: .now() + idle) { [weak self] in
            guard let self else { return }
            lock.lock(); defer { lock.unlock() }
            guard let a = asked[pid] else { return }
            if Date().timeIntervalSince(a.used) < idle { return expire(pid) }
            release(pid, a)
        }
    }
    private func release(_ pid: pid_t, _ a: Asked) {
        asked[pid] = nil
        guard NSRunningApplication(processIdentifier: pid)?.launchDate == a.launched else { return }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), a.attribute as CFString, kCFBooleanFalse)
    }
    deinit { for (pid, a) in asked { release(pid, a) } }
}
