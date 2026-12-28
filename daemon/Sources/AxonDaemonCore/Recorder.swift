import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Watches the person's own clicks, menu choices and typing, and writes them down as skill steps.
///
/// The event tap sees each event before the app does, so a button can be named before the click closes its
/// window. Such a tap needs the Accessibility permission and not Input Monitoring. Typed text is not collected
/// key by key: the field is read when the person moves on, so corrections and input methods come out right.
public final class Recorder {
    private struct Entry { var step: SkillStep; let element: AXUIElement?, pid: pid_t, time: Date; var before: Int?; let waking: Bool, serial: Int }
    private struct Typing { let element: AXUIElement, step: SkillStep, before: String, app: AppInfo, start: Date, look: Int? }
    private struct Look { let front: Accessibility.Front?, print: Int, serial: Int, settled: Bool }

    static let longest: TimeInterval = 15 * 60
    /// Stops when nobody has asked for the state this long, so a crashed Axon never leaves a recording on.
    static let alone: TimeInterval = 20
    /// The desktop's own parts. A replay opens apps itself.
    static let ignored: Set<String> = [
        "com.apple.dock", "com.apple.Spotlight", "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.WindowManager", "com.apple.loginwindow",
        Apps.ownUI,
    ]
    static let secretLabel = #"(?i)pass(word|code|phrase)|\bpin\b|\bcvv\b|\bcvc\b|card number|security code|secret|token|api key|one.time|verification code|парол|код"#

    private let ax: Accessibility, lock = NSLock()
    private var entries: [Entry] = [], typing: Typing?, looks: [pid_t: Look] = [:]
    private var privateApps = "", started = Date(), asked = Date()
    private var tap: CFMachPort?, loop: CFRunLoop?, down: (at: CGPoint, time: Date, menu: Bool) = (.zero, .distantPast, false), rightClicked: Entry?
    private var active = false
    /// Counts the person's inputs, to tell which one a change on the screen belongs to. `seen` is the count before the current one.
    private var serial = 0, seen = 0, hidden = false, secret: AXUIElement?

    init(_ ax: Accessibility) { self.ax = ax }

    /// `privateApps` is a pattern of bundle ids whose contents are never recorded.
    func start(privateApps: String) throws {
        try ax.requireTrust()
        lock.lock(); defer { lock.unlock() }
        guard !active else { throw ToolError("A recording is already running.") }
        entries = []; typing = nil; looks = [:]; rightClicked = nil; secret = nil; hidden = false; serial = 0; self.privateApps = privateApps; started = Date(); asked = started
        let kinds: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown]
        let me = Unmanaged.passUnretained(self).toOpaque() // the tap is gone before stop() returns
        guard
            let tap = CGEvent.tapCreate(
                tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: kinds.reduce(0) { $0 | 1 << $1.rawValue },
                callback: { _, type, event, me in
                    Unmanaged<Recorder>.fromOpaque(me!).takeUnretainedValue().handle(type, event)
                    return Unmanaged.passUnretained(event)
                }, userInfo: me)
        else { throw ToolError("macOS did not let Axon watch the clicks. Check the Accessibility permission.") }
        self.tap = tap
        active = true
        let ready = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            ready.signal()
            while lock.withLock({ active }) { CFRunLoopRunInMode(.defaultMode, 0.5, false) }
        }
        ready.wait()
        Thread.detachNewThread { [self] in
            while lock.withLock({ active }) {
                watch()
                if Date().timeIntervalSince(started) > Self.longest || Date().timeIntervalSince(lock.withLock { asked }) > Self.alone { end() }
                usleep(250_000)
            }
        }
    }

    /// Steps so far, and whether it still records.
    func status() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        asked = Date()
        let steps = entries.count + (typing == nil ? 0 : 1)
        let click = typing.map { t in entries.last?.step.kind == .click && entries.last?.element.map { CFEqual($0, t.element) } == true } ?? false // it becomes part of the typing
        return ["recording": active, "count": click ? steps - 1 : steps]
    }

    func stop() -> [SkillStep] {
        lock.withLock { flush() }
        if lock.withLock({ active }) { watch() } // the effect of the last step
        end()
        lock.lock(); defer { lock.unlock() }
        defer { entries = []; looks = [:] }
        var last: Date?
        // The first click on a window behind others usually only brings it to the front.
        return entries.filter { !$0.waking || $0.step.changes == true }.map { e in
            var s = e.step
            if let last { s.after = (e.time.timeIntervalSince(last) * 10).rounded() / 10 }
            last = e.time
            return s
        }
    }
    private func end() {
        lock.lock(); defer { lock.unlock() }
        guard active else { return }
        flush()
        active = false
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil
        if let loop { CFRunLoopStop(loop) }
    }

    /// Keeps a recent picture of the front app: to notice what a step changed, and to count elements that look the same.
    private func watch() {
        guard let app = Apps.frontmost(), !Self.ignored.contains(app.bundleID), app.pid != getpid(), !isPrivate(app) else { return }
        let count = lock.withLock { serial }
        let front = ax.front(app.pid), print = ax.fingerprint(app.pid, front)
        lock.lock(); defer { lock.unlock() }
        guard serial == count else { return } // something was pressed meanwhile, so this picture belongs to neither
        looks[app.pid] = Look(front: front, print: print, serial: serial, settled: looks[app.pid]?.print == print)
        noticeSecret(app)
        if typing == nil, let i = entries.indices.last, entries[i].serial == serial, Date().timeIntervalSince(entries[i].time) < 4, entries[i].pid == app.pid, !Self.onlyFocuses(entries[i].step),
            let before = entries[i].before, before != print
        {
            entries[i].step.changes = true
        }
    }

    private static func onlyFocuses(_ s: SkillStep) -> Bool { s.kind == .click && ["TextField", "TextArea", "SearchField", "ComboBox"].contains(s.role) }

    // MARK: Events

    private func handle(_ type: CGEventType, _ e: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { if let tap { CGEvent.tapEnable(tap: tap, enable: true) }; return }
        let pid = pid_t(e.getIntegerValueField(.eventTargetUnixProcessID))
        guard pid != getpid(), let app = owner(pid), !Self.ignored.contains(app.bundleID) else { return }
        lock.lock(); defer { lock.unlock() }
        guard active else { return }
        seen = serial
        if type != .leftMouseUp { serial += 1 }
        if isPrivate(app) {
            flush()
            if entries.last?.step.app.bundle != app.bundleID { add(.init(.other, app: .init(app)), "Something in \(app.name). Axon does not record there.", app) }
            return
        }
        switch type {
        case .leftMouseDown: pressed(app, e)
        case .leftMouseUp: released(app, e)
        case .rightMouseDown:
            flush()
            rightClicked = target(app, e.location, any: true).map { entry($0.step, app, $0.element) }
        case .keyDown: key(app, e)
        default: break
        }
    }
    /// File panels run in a helper process, and belong to the app in front.
    private func owner(_ pid: pid_t) -> AppInfo? {
        if let a = NSRunningApplication(processIdentifier: pid), a.activationPolicy != .prohibited { return Apps.info(a) }
        return NSWorkspace.shared.frontmostApplication.map(Apps.info)
    }
    private func isPrivate(_ app: AppInfo) -> Bool {
        Guard.hides(app.pid) || (!privateApps.isEmpty && app.bundleID.range(of: privateApps, options: .regularExpression) != nil)
    }

    private func entry(_ s: SkillStep, _ app: AppInfo, _ e: AXUIElement?, before: Int? = nil, waking: Bool = false, time: Date = Date()) -> Entry {
        Entry(step: s, element: e, pid: app.pid, time: time, before: before ?? current(app), waking: waking, serial: serial)
    }
    private func current(_ app: AppInfo) -> Int? { looks[app.pid].flatMap { $0.serial == seen && $0.settled ? $0.print : nil } }
    private func add(_ s: SkillStep, _ note: String, _ app: AppInfo) {
        var s = s
        s.text = note
        entries.append(entry(s, app, nil))
    }

    private static func under(_ app: AppInfo, _ p: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        let root = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(root, 0.4) // the person's click waits for this
        return AXUIElementCopyElementAtPosition(root, Float(p.x), Float(p.y), &hit) == .success ? hit : nil
    }
    private func window(_ app: AppInfo) -> SkillStep.Window? {
        // The picture may be older than a dialog that just opened.
        (looks[app.pid].flatMap { $0.serial == seen ? $0.front : nil } ?? ax.front(app.pid))?.window
    }

    /// The element a click means: the button around an icon, or the row around a text.
    private func target(_ app: AppInfo, _ p: CGPoint, any: Bool = false) -> (step: SkillStep, element: AXUIElement)? {
        guard let hit = Self.under(app, p) else { return nil }
        var at: AXUIElement? = hit
        for _ in 0..<10 {
            guard let e = at else { break }
            let live = LiveElement(e), a = live.attributes()
            if ["AXWindow", "AXSheet", "AXApplication", ""].contains(a.role) { break }
            let text = TreePruner.textInputs.contains(a.role), plain = text && !LiveElement.isSettable(e, kAXValueAttribute) && !LiveElement.isSettable(e, kAXSelectedTextAttribute)
            if a.role == "AXRow" || TreePruner.interactive.contains(a.role) && !plain || TreePruner.maybePressable.contains(a.role) && live.actions().contains(kAXPressAction) {
                return (describe(live, app, .click), e)
            }
            at = LiveElement.child(e, kAXParentAttribute)
        }
        if any { return (describe(LiveElement(hit), app, .click), hit) }
        return nil
    }
    private func describe(_ live: LiveElement, _ app: AppInfo, _ kind: SkillStep.Kind) -> SkillStep {
        let a = live.attributes()
        var s = SkillStep(kind, app: .init(app), window: window(app))
        let role = TreePruner.roleName(a), label = Accessibility.name(role, TreePruner.label(live, a))
        s.role = role; s.label = label
        s.identifier = Accessibility.identifier(live.element)
        let near = Accessibility.surroundings(live.element)
        if !near.isEmpty { s.inside = near }
        let same = (looks[app.pid]?.front?.tree.entries ?? []).filter { $0.role == role && Accessibility.name($0.role, $0.label) == label }
        if same.count > 1, let n = same.firstIndex(where: { ($0.source as? LiveElement).map { CFEqual($0.element, live.element) } ?? false }) { s.nth = n; s.of = same.count }
        return s
    }

    private func pressed(_ app: AppInfo, _ e: CGEvent) {
        let p = e.location
        flush()
        let onMenu = Self.under(app, p).map { [kAXMenuItemRole, kAXMenuBarItemRole, kAXMenuRole].contains(LiveElement.role($0)) } ?? false
        down = (p, Date(), onMenu)
        if onMenu { return } // the choice counts when the button is released
        rightClicked = nil
        guard case (var step, let element)? = target(app, p) else {
            if let w = looks[app.pid]?.front.flatMap({ LiveElement.frame($0.element) }), w.contains(p), p.y > w.minY + 52 {
                add(.init(.other, app: .init(app), window: window(app)), "A click in \(app.name) on something without a name.", app)
            }
            return
        }
        if ["CheckBox", "Switch", "DisclosureTriangle"].contains(step.role) { step.state = LiveElement(element).attributes().value == "on" ? "off" : "on" }
        if step.role == "RadioButton" { step.state = "on" }
        let role = LiveElement.role(element)
        if step.role == "SecureTextField" { return addSecret(step, app, element) }
        if e.getIntegerValueField(.mouseEventClickState) == 2, !TreePruner.interactive.contains(role), let last = entries.last, let was = last.element, CFEqual(was, element) {
            entries[entries.count - 1].step.double = true
            return
        }
        let behind = NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid
        entries.append(entry(step, app, element, before: behind ? ax.fingerprint(app.pid, ax.front(app.pid)) : nil, waking: behind))
    }

    private func released(_ app: AppInfo, _ e: CGEvent) {
        let p = e.location, far = hypot(p.x - down.at.x, p.y - down.at.y)
        // A menu opens under the pointer. Letting go right away does not choose anything.
        if far > 5 || down.menu || Date().timeIntervalSince(down.time) > 0.5, let hit = Self.under(app, p), LiveElement.role(hit) == kAXMenuItemRole { return chose(hit, app) }
        if far > 12, !down.menu, let last = entries.last, last.time >= down.time {
            entries.removeLast()
            add(.init(.other, app: last.step.app, window: last.step.window), "A drag in \(app.name).", app)
        }
    }
    private func chose(_ item: AXUIElement, _ app: AppInfo) {
        let live = LiveElement(item)
        if !live.attributes().enabled || live.children().contains(where: { $0.attributes().role == kAXMenuRole }) { return }
        var path: [String] = [], at: AXUIElement? = item, bar = false
        while let e = at {
            let role = LiveElement.role(e)
            if role == kAXMenuBarRole { bar = true; break }
            if role == kAXMenuItemRole || role == kAXMenuBarItemRole { path.insert(TreePruner.clean(LiveElement.string(e, kAXTitleAttribute) ?? ""), at: 0) } else if role != kAXMenuRole { break }
            at = LiveElement.child(e, kAXParentAttribute)
        }
        var s: SkillStep, element: AXUIElement?, before: Int?
        if bar {
            s = SkillStep(.menu, app: .init(app), window: window(app))
        } else if let r = rightClicked {
            s = r.step; s.rightClick = true; element = r.element; before = r.before
        } else if let last = entries.last, last.step.kind == .click, last.pid == app.pid, ["PopUpButton", "MenuButton", "ComboBox", "Button"].contains(last.step.role) {
            s = last.step; element = last.element; before = last.before // from before the menu opened
            entries.removeLast()
        } else {
            return add(.init(.other, app: .init(app), window: window(app)), "A menu choice in \(app.name): \(path.joined(separator: " > ")).", app)
        }
        s.kind = .menu; s.path = path; s.changes = nil
        // For a menu of its own, the owner is what has to be found again.
        if element == nil { s.identifier = Accessibility.identifier(item) }
        rightClicked = nil
        var made = entry(s, app, element)
        if element != nil { made.before = before }
        entries.append(made)
    }

    private func key(_ app: AppInfo, _ e: CGEvent) {
        let code = CGKeyCode(e.getIntegerValueField(.keyboardEventKeycode)), repeated = e.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let held = Modifier.allCases.filter { $0 != .function && e.flags.contains($0.flag) }, name = Input.name(code)
        let special: Set<String> = ["return", "tab", "escape", "delete", "forwarddelete", "home", "end", "pageup", "pagedown", "left", "right", "up", "down"]
        let isSpecial = name.map { special.contains($0) || Self.isFunctionKey($0) } ?? false
        func press() {
            guard !repeated, let name else { return }
            let words = held.map { m in ["command": "cmd", "option": "opt", "control": "ctrl"]["\(m)"] ?? "\(m)" } + [name]
            let keys = words.joined(separator: "+")
            if ["cmd+tab", "cmd+shift+tab", "cmd+space", "cmd+opt+d", "cmd+shift+option+escape", "cmd+shift+escape"].contains(keys) { return }
            var s = SkillStep(.hotkey, app: .init(app), window: window(app))
            s.keys = keys
            entries.append(entry(s, app, nil))
        }
        if held.contains(.command) || held.contains(.control) {
            flush()
            return press()
        }
        let focus = LiveElement.child(AXUIElementCreateApplication(app.pid), kAXFocusedUIElementAttribute)
        let live = focus.map { LiveElement($0) }, a = live?.attributes() ?? UIAttributes()
        let isText = TreePruner.textInputs.contains(a.role) || (focus.map { LiveElement.isSettable($0, kAXSelectedTextAttribute) } ?? false)
        let isSecret = a.subrole == kAXSecureTextFieldSubrole || IsSecureEventInputEnabled() || isText && TreePruner.label(live!, a).range(of: Self.secretLabel, options: .regularExpression) != nil
        let leaves = name == "escape" || a.role != kAXTextAreaRole && (name == "return" || name == "tab")
        if isSecret, !leaves {
            flush()
            guard entries.last?.step.kind != .password else { return }
            if isText, let live {
                addSecret(describe(live, app, .password), app, live.element)
            } else {
                entries.append(entry(SkillStep(.password, app: .init(app), window: window(app)), app, nil))
            }
            return
        }
        if isText, let live {
            if leaves { flush(); return press() }
            if let t = typing, CFEqual(t.element, live.element) { return }
            flush()
            typing = Typing(
                element: live.element, step: describe(live, app, .type), before: LiveElement.string(live.element, kAXValueAttribute) ?? "", app: app, start: Date(), look: current(app))
            return
        }
        flush()
        if isSpecial { return press() }
        var length = 0, units = [UniChar](repeating: 0, count: 8)
        e.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &units)
        let typed = String(decoding: units.prefix(length), as: UTF16.self)
        guard !typed.isEmpty else { return }
        if let last = entries.last, last.step.kind == .keys, last.pid == app.pid { entries[entries.count - 1].step.text! += typed; return }
        var s = SkillStep(.keys, app: .init(app), window: window(app))
        s.text = typed
        entries.append(entry(s, app, nil))
    }

    private static func isFunctionKey(_ n: String) -> Bool { n.range(of: #"^f\d+$"#, options: .regularExpression) != nil }

    /// macOS hides the keys of password fields from everybody, so the field itself has to be noticed.
    private func noticeSecret(_ app: AppInfo) {
        let focus = LiveElement.child(AXUIElementCreateApplication(app.pid), kAXFocusedUIElementAttribute)
        if let focus, LiveElement.string(focus, kAXSubroleAttribute) == kAXSecureTextFieldSubrole {
            if let secret, CFEqual(secret, focus) { return } // it keeps the focus while the person clicks elsewhere
            flush()
            addSecret(describe(LiveElement(focus), app, .password), app, focus)
        } else if IsSecureEventInputEnabled() {
            if !hidden { add(.init(.other, app: .init(app), window: window(app)), "macOS hid the typing in \(app.name).", app) }
            hidden = true
            return
        }
        hidden = false
        // A dialog takes the focus and gives it back. Only another text field ends the password.
        if let focus, TreePruner.textInputs.contains(LiveElement.role(focus)) { secret = nil }
    }
    private func addSecret(_ s: SkillStep, _ app: AppInfo, _ e: AXUIElement) {
        if let last = entries.last, last.step.kind == .password, last.element.map({ CFEqual($0, e) }) == true { return }
        secret = e
        dropClick(on: e)
        var s = s
        s.kind = .password
        entries.append(entry(s, app, e))
    }

    /// A click that only put the cursor somewhere is part of the typing.
    private func dropClick(on e: AXUIElement) {
        if let last = entries.last, last.step.kind == .click, let was = last.element, CFEqual(was, e) { entries.removeLast() }
    }
    /// Turns what happened to the text field into one step.
    private func flush() {
        guard let t = typing else { return }
        typing = nil
        guard let now = LiveElement.string(t.element, kAXValueAttribute) else {
            return add(.init(.other, app: t.step.app, window: t.step.window), "Text typed in \(t.app.name) that could not be read.", t.app)
        }
        if now == t.before { return }
        var s = t.step
        let area = s.role == "TextArea"
        if now.hasPrefix(t.before), area || !t.before.isEmpty { // a field that was empty is set, in case it is not empty next time
            s.text = String(now.dropFirst(t.before.count))
        } else if !area {
            s.text = now; s.replace = true
        } else {
            return add(.init(.other, app: s.app, window: s.window), "A change in the middle of a text in \(t.app.name).", t.app)
        }
        dropClick(on: t.element)
        entries.append(entry(s, t.app, t.element, before: t.look, time: t.start))
    }
}

extension SkillStep.App { init(_ a: AppInfo) { self.init(name: a.name, bundle: a.bundleID) } }
