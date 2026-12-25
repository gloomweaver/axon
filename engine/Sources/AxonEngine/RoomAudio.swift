import AVFoundation
import CoreAudio

/// Reads a microphone and everything the Mac plays through one private aggregate device, so both share a clock.
/// The Mac's sound is only listened to. Its volume does not change.
public final class RoomAudio: @unchecked Sendable {
    public enum Source {
        case device(AudioObjectID)
        /// The sound of these processes, one of them playing the person. For tests on machines without a microphone.
        case processes([AudioObjectID], person: AudioObjectID)
    }
    private var taps: [AudioObjectID] = [], device = AudioObjectID(0), io: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "axon.room", qos: .userInteractive)
    static let rate = 16_000.0

    static func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ start: T) -> T? {
        var a = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v = start, size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(id, &a, 0, nil, &size, $0) } == noErr ? v : nil
    }
    static func uid(_ id: AudioObjectID) -> String? { read(id, kAudioDevicePropertyDeviceUID, nil as Unmanaged<CFString>?)??.takeRetainedValue() as String? }
    public static func process(_ pid: pid_t) -> AudioObjectID? {
        var a = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var p = pid, id = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<pid_t>.size), &p, &size, &id) == noErr && id != 0 ? id : nil
    }
    /// Whether macOS says that this process records sound right now.
    public static var recording: Bool { process(getpid()).flatMap { read($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) } == 1 }
    public static var defaultInput: AudioObjectID? { read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0)).flatMap { $0 == 0 ? nil : $0 } }
    static var defaultOutput: AudioObjectID? { read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)).flatMap { $0 == 0 ? nil : $0 } }

    /// Whether any app has the speakers open, even if it plays silence.
    static var outputRuns: Bool { defaultOutput.flatMap { read($0, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) } ?? 1 != 0 }

    private func check(_ s: OSStatus, _ what: String) throws { if s != noErr { stop(); throw AxonError("\(what) failed (\(s)).") } }
    private func tap(_ d: CATapDescription) throws -> [String: Any] {
        d.isPrivate = true; d.muteBehavior = .unmuted
        var id = AudioObjectID(0)
        try check(AudioHardwareCreateProcessTap(d, &id), "Listening to the Mac's sound")
        taps.append(id)
        return [kAudioSubTapUIDKey: d.uuid.uuidString, kAudioSubTapDriftCompensationKey: 1]
    }

    /// Calls take with equally long pieces of microphone and speaker sound, 16 kHz, in Int16 units.
    public func start(_ source: Source, take: @escaping @Sendable ([Float], [Float]) -> Void) throws {
        var list: [[String: Any]] = [], clock: AudioObjectID, person: [AudioObjectID] = []
        switch source {
        case .device(let d): clock = d
        case .processes(let p, let one):
            person = [one]
            guard let o = Self.defaultOutput else { throw AxonError("There is no sound device.") }
            clock = o
            list.append(try tap(CATapDescription(monoMixdownOfProcesses: p)))
        }
        list.append(try tap(CATapDescription(monoGlobalTapButExcludeProcesses: person)))
        guard let main = Self.uid(clock) else { stop(); throw AxonError("The microphone has no identifier.") }
        let about: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Axon", kAudioAggregateDeviceUIDKey: "dev.axon.room.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: 1, kAudioAggregateDeviceIsStackedKey: 0, kAudioAggregateDeviceMainSubDeviceKey: main,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: main]], kAudioAggregateDeviceTapListKey: list,
        ]
        try check(AudioHardwareCreateAggregateDevice(about as CFDictionary, &device), "Opening the microphone")
        guard let hz = Self.read(device, kAudioDevicePropertyNominalSampleRate, Float64(0)), hz > 0,
            let from = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hz, channels: 2, interleaved: false),
            let to = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.rate, channels: 2, interleaved: false),
            let converter = AVAudioConverter(from: from, to: to)
        else { stop(); throw AxonError("The microphone has no usable format.") }
        // One converter for both, so they stay in step.
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&io, device, queue) { _, input, _, _, _ in
                // The device's own streams come first, then the taps in order.
                let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard b.count >= 2, let mic = b[0].mData, let played = b[b.count - 1].mData else { return }
                let c0 = Int(b[0].mNumberChannels), c1 = Int(b[b.count - 1].mNumberChannels)
                guard c0 > 0, c1 > 0 else { return }
                let n = min(Int(b[0].mDataByteSize) / 4 / c0, Int(b[b.count - 1].mDataByteSize) / 4 / c1)
                guard n > 0, let i = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(n)),
                    let o = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: AVAudioFrameCount(Double(n) * Self.rate / hz) + 32)
                else { return }
                i.frameLength = AVAudioFrameCount(n)
                let m = mic.assumingMemoryBound(to: Float.self), p = played.assumingMemoryBound(to: Float.self)
                for k in 0..<n { i.floatChannelData![0][k] = m[k * c0]; i.floatChannelData![1][k] = p[k * c1] }
                var used = false
                converter.convert(to: o, error: nil) { _, status in
                    status.pointee = used ? .noDataNow : .haveData
                    defer { used = true }
                    return used ? nil : i
                }
                let count = Int(o.frameLength)
                guard count > 0 else { return }
                func side(_ c: Int) -> [Float] { (0..<count).map { o.floatChannelData![c][$0] * 32768 } }
                take(side(0), side(1))
            }, "Reading the microphone")
        try check(AudioDeviceStart(device, io), "Starting the microphone")
    }
    public init() {}
    public func stop() {
        if device != 0 {
            if let io { AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io) }
            AudioHardwareDestroyAggregateDevice(device)
        }
        for t in taps { AudioHardwareDestroyProcessTap(t) }
        taps = []; device = 0; io = nil
    }
}

/// Feeds matching pieces of any length through the canceller.
public final class EchoFeed {
    public init() {}
    private let canceller = EchoCanceller()
    // The microphone waits 32 ms, so the speakers' part always comes first, however the devices buffer.
    private var mic = [Float](repeating: 0, count: 2 * EchoCanceller.block), speaker: [Float] = []
    var removed: Float { canceller.removed }
    public func push(_ m: [Float], _ s: [Float]) -> PCM {
        mic += m; speaker += s
        var out: PCM = []
        while mic.count >= EchoCanceller.block, speaker.count >= EchoCanceller.block {
            let clean = canceller.push(mic: Array(mic.prefix(EchoCanceller.block)), speaker: Array(speaker.prefix(EchoCanceller.block)))
            mic.removeFirst(EchoCanceller.block); speaker.removeFirst(EchoCanceller.block)
            out += clean.map { Int16(max(-32768, min(32767, $0))) }
        }
        return out
    }
}
