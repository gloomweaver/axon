import AppKit
import AudioToolbox
import CoreAudio

/// The volume of the default output, and what is playing.
enum Sound {
    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ at: AudioObjectPropertyAddress, _ empty: T) -> T? {
        var at = at, value = empty, size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &at, 0, nil, &size, &value) == noErr ? value : nil
    }
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let level = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    private static let mute = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)

    private static func set<T: BitwiseCopyable>(_ at: AudioObjectPropertyAddress, _ value: T) throws {
        var at = at, value = value
        guard let device = get(system, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)),
            AudioObjectSetPropertyData(device, &at, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
        else { throw ToolError("The volume of this sound output cannot be changed.") }
    }

    /// Percent. A change starts from the current volume, and also turns the sound on when it makes it louder.
    static func setVolume(_ percent: Int, relative: Bool) throws -> String {
        var to = percent
        if relative {
            guard let device = get(system, address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)), let now = get(device, level, Float32(0)) else {
                throw ToolError("The volume of this sound output cannot be read.")
            }
            to += Int((now * 100).rounded())
        }
        to = min(100, max(0, to))
        try set(level, Float32(to) / 100)
        if to > 0, !relative || percent > 0 { try? set(mute, UInt32(0)) } // not every output can be muted
        return "The volume is at \(to)%."
    }
    static func setMuted(_ on: Bool) throws -> String {
        try set(mute, UInt32(on ? 1 : 0))
        return "The sound is \(on ? "off" : "on")."
    }

    /// What macOS shows as Now Playing. Nil when no app has anything to play or pause.
    /// Only programs that come with macOS may ask this, so osascript does.
    static func isPlaying(cancel: Cancellation = Cancellation()) throws -> Bool? {
        let script = """
            ObjC.import("Foundation"); $.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/MediaRemote.framework/").load
            const now = $.NSClassFromString("MRNowPlayingRequest"), app = now.localNowPlayingPlayerPath
            app.isNil() || app.client.isNil() ? "none" : now.localIsPlaying ? "playing" : "paused"
            """
        let r = try Shell.run("/usr/bin/osascript -l JavaScript -e '\(script)'", timeout: 5, cancel: cancel)
        if r.cancelled { throw ToolError("Cancelled.") }
        switch r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "playing": return true
        case "paused": return false
        case "none": return nil
        default: throw ToolError("macOS did not say what is playing.")
        }
    }

    /// The play key switches between playing and paused, and opens Music when there is nothing to play. So it is pressed only when it does what was asked.
    static func play(_ on: Bool, cancel: Cancellation = Cancellation()) throws -> String {
        guard let playing = try isPlaying(cancel: cancel), on || playing else { throw ToolError("Nothing is \(on ? "paused" : "playing").") }
        let done = on ? "Playing." : "Paused."
        if playing == on { return done }
        try pressPlay()
        let end = Date(timeIntervalSinceNow: 3)
        while Date() < end {
            if cancel.isCancelled { throw ToolError("Cancelled.") }
            if try isPlaying(cancel: cancel) == on { return done }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw ToolError("The play key was pressed, but nothing changed.")
    }
    private static func pressPlay() throws {
        try Input.requirePost()
        for state in [0xA, 0xB] { // down, up
            let e = Apps.onMain {
                NSEvent.otherEvent(
                    with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)), timestamp: 0, windowNumber: 0, context: nil,
                    subtype: 8, data1: Int(NX_KEYTYPE_PLAY) << 16 | state << 8, data2: -1)?.cgEvent
            }
            guard let e else { throw ToolError("Could not create a keyboard event.") }
            e.post(tap: .cghidEventTap)
        }
    }
}
