import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum Screen {
    private final class Box<T>: @unchecked Sendable { var value: Result<T, Error>? }

    static func wait<T>(_ seconds: Double, _ body: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + seconds) == .success, let r = box.value else { throw ToolError("Screen capture timed out.") }
        return try r.get()
    }

    public struct Shot { public let png: Data; public let width: Int; public let height: Int; public let subject: String }

    /// Windows come front to back; layer 0 holds normal windows.
    private static func window(of app: AppInfo, in content: SCShareableContent) -> SCWindow? {
        content.windows.first { $0.owningApplication?.processID == app.pid && $0.windowLayer == 0 && $0.frame.width > 40 && $0.frame.height > 40 }
    }
    /// Where the window is that a screenshot of this app shows.
    static func frame(of app: AppInfo) throws -> CGRect {
        let f = try wait(15) { window(of: app, in: try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true))?.frame }
        guard let f else { throw ToolError("The app has no window to click in.") }
        return f
    }

    public static func capture(windowOnly: Bool, appName: String? = nil, maxSide: Int = 1568) throws -> Shot {
        guard CGPreflightScreenCaptureAccess() else {
            throw ToolError("Screen Recording permission is not granted to axon-daemon. Grant it in System Settings > Privacy & Security.")
        }
        let front: AppInfo?
        if let appName, !appName.isEmpty {
            guard let found = Apps.find(appName) else { throw ToolError("\"\(appName)\" is not running. Use open_app first.") }
            front = found
        } else {
            front = Apps.frontmost()
        }
        let (image, subject): (CGImage, String) = try wait(15) {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let filter: SCContentFilter
            let subject: String
            if windowOnly {
                guard let front, let w = window(of: front, in: content) else { throw ToolError("The app has no window to capture. Use window_only: false.") }
                filter = SCContentFilter(desktopIndependentWindow: w)
                subject = "\(front.name): \(w.title ?? "window")"
            } else {
                guard let d = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                    throw ToolError("There is no display to capture.")
                }
                filter = SCContentFilter(display: d, excludingApplications: content.applications.filter { $0.bundleIdentifier == Apps.ownUI }, exceptingWindows: [])
                subject = "Main display"
            }
            let config = SCStreamConfiguration()
            let native = CGSize(
                width: filter.contentRect.width * CGFloat(filter.pointPixelScale),
                height: filter.contentRect.height * CGFloat(filter.pointPixelScale))
            let k = min(1, CGFloat(maxSide) / max(native.width, native.height))
            config.width = max(1, Int(native.width * k))
            config.height = max(1, Int(native.height * k))
            config.showsCursor = false
            return (try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config), subject)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw ToolError("PNG encoding failed.") }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("PNG encoding failed.") }
        return Shot(png: data as Data, width: image.width, height: image.height, subject: subject)
    }
}

/// A short-lived box drawn around the element about to be used.
public enum Highlighter {
    public static func flash(_ axFrame: CGRect) {
        DispatchQueue.main.async {
            guard let primary = NSScreen.screens.first else { return }
            // AX uses a top-left origin; AppKit uses bottom-left of the primary screen.
            let r = CGRect(x: axFrame.minX, y: primary.frame.height - axFrame.maxY, width: axFrame.width, height: axFrame.height).insetBy(dx: -4, dy: -4)
            let w = NSWindow(contentRect: r, styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.isOpaque = false
            w.backgroundColor = .clear
            w.ignoresMouseEvents = true
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            let v = NSView(frame: CGRect(origin: .zero, size: r.size))
            v.wantsLayer = true
            v.layer?.borderColor = NSColor.systemOrange.cgColor
            v.layer?.borderWidth = 3
            v.layer?.cornerRadius = 6
            w.contentView = v
            w.orderFrontRegardless()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { w.close() }
        }
        usleep(250_000)
    }
}
