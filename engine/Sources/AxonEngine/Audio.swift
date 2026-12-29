import AVFoundation
import COrt
import CoreAudio
import Foundation

public typealias PCM = [Int16]

/// One ONNX model on one CPU thread.
final class Model {
    private let session: OpaquePointer
    init(_ file: URL) throws {
        var e = [CChar](repeating: 0, count: 512)
        guard let s = cort_open(Config.onnxRuntime.path, file.path, &e, e.count) else { throw AxonError("\(file.lastPathComponent) did not load: \(String(cString: e))") }
        session = s
    }
    deinit { cort_close(session) }

    enum Input {
        case floats([Float], [Int64])
        case int64(Int64)
    }
    /// Inputs and outputs are in the model's own order. Each output is given room for `sizes[i]` values.
    func run(_ inputs: [(String?, Input)], sizes: [Int]) throws -> [[Float]] {
        var keep: [UnsafeMutableRawPointer] = []
        defer { for k in keep { k.deallocate() } }
        func copy<T>(_ a: [T]) -> UnsafeMutablePointer<T> {
            let p = UnsafeMutablePointer<T>.allocate(capacity: max(1, a.count))
            p.initialize(from: a, count: a.count); keep.append(UnsafeMutableRawPointer(p)); return p
        }
        let ins = inputs.enumerated().map { i, x -> COrtInput in
            let name = x.0.map { UnsafePointer(copy(Array($0.utf8CString))) } ?? cort_input_name(session, i)
            switch x.1 {
            case .floats(let v, let shape): return COrtInput(name: name, data: copy(v), is_int64: 0, shape: copy(shape), rank: shape.count)
            case .int64(let v): return COrtInput(name: name, data: copy([v]), is_int64: 1, shape: copy([Int64]()), rank: 0)
            }
        }
        let buffers = sizes.map { copy([Float](repeating: 0, count: $0)) }
        var counts = [Int](repeating: 0, count: sizes.count), e = [CChar](repeating: 0, count: 512)
        let pointers: [UnsafeMutablePointer<Float>?] = buffers
        guard cort_run(session, ins, ins.count, pointers, sizes, &counts, sizes.count, &e, e.count) == 1 else { throw AxonError(String(cString: e)) }
        return zip(buffers, counts).map { Array(UnsafeBufferPointer(start: $0, count: $1)) }
    }
}

/// The openWakeWord front end: 80 ms of audio in, one 96-value embedding out.
public final class Embedder {
    public static let chunk = 1280
    private let mel: Model, embedding: Model
    private var audio = [Float](repeating: 0, count: chunk + 480)
    private var frames = [Float](repeating: 1, count: 76 * 32)
    public init() throws { mel = try Model(Config.modelFile("melspectrogram.onnx")); embedding = try Model(Config.modelFile("embedding_model.onnx")) }
    public func reset() { audio = .init(repeating: 0, count: audio.count); frames = .init(repeating: 1, count: frames.count) }
    public func push(_ c: PCM) throws -> [Float] {
        // The spectrogram needs 30 ms of earlier audio to continue without a seam.
        audio.removeFirst(Self.chunk); audio += c.map(Float.init)
        let m = try mel.run([(nil, .floats(audio, [1, Int64(audio.count)]))], sizes: [4096])[0]
        frames.removeFirst(m.count); frames += m.map { $0 / 10 + 2 }
        return try embedding.run([(nil, .floats(frames, [1, 76, 32, 1]))], sizes: [96])[0]
    }
}

public final class WakeWord {
    public static let window = 16
    private let embedder: Embedder, head: ([Float]) throws -> Float
    private var recent: [[Float]] = []
    /// Without a trained head this hears "Axon".
    public init(_ trained: WakeHead? = nil) throws {
        embedder = try Embedder()
        if let trained { head = { trained($0)[0] }; return }
        let model = try Model(Config.modelFile("axon.onnx"))
        head = { try model.run([(nil, .floats($0, [1, Int64(Self.window), 96]))], sizes: [8])[0][0] }
    }
    public func reset() { recent = []; embedder.reset() }
    /// How sure the model is, from 0 to 1, that the wake word just ended.
    public func push(_ c: PCM) throws -> Float {
        recent.append(try embedder.push(c))
        if recent.count > Self.window { recent.removeFirst() }
        if recent.count < Self.window { return 0 }
        return try head(recent.flatMap { $0 })
    }
}

/// Silero voice detection. It wants 32 ms frames, so it keeps the remainder between calls.
public final class VoiceDetector {
    private let model: Model
    private var h = [Float](repeating: 0, count: 128), c = [Float](repeating: 0, count: 128), rest: PCM = []
    public init() throws { model = try Model(Config.modelFile("silero_vad.onnx")) }
    public func reset() { h = .init(repeating: 0, count: 128); c = h; rest = [] }
    /// The highest speech probability in this chunk.
    public func push(_ chunk: PCM) throws -> Float {
        rest += chunk
        var best: Float = 0
        while rest.count >= 512 {
            let x = rest.prefix(512).map { Float($0) / 32768 }
            rest.removeFirst(512)
            let r = try model.run([("input", .floats(x, [1, 512])), ("sr", .int64(16_000)), ("h", .floats(h, [2, 1, 64])), ("c", .floats(c, [2, 1, 64]))], sizes: [1, 128, 128])
            best = max(best, r[0][0]); h = r[1]; c = r[2]
        }
        return best
    }
}

public enum Wav {
    public static func encode(_ pcm: PCM) -> Data {
        var d = Data()
        func n<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let bytes = UInt32(pcm.count * 2)
        d += Data("RIFF".utf8); n(36 + bytes); d += Data("WAVEfmt ".utf8); n(UInt32(16)); n(UInt16(1)); n(UInt16(1))
        n(UInt32(16_000)); n(UInt32(32_000)); n(UInt16(2)); n(UInt16(16)); d += Data("data".utf8); n(bytes)
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
    /// Samples of a 16 kHz mono 16-bit file.
    public static func decode(_ d: Data) throws -> PCM {
        let b = [UInt8](d)
        func u32(_ i: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[i + $1]) << (8 * $1) } }
        var at = 12
        while at + 8 <= b.count {
            let size = u32(at + 4)
            if b[at..<at + 4].elementsEqual("data".utf8) {
                let n = min(size, b.count - at - 8) / 2
                return (0..<n).map { Int16(bitPattern: UInt16(b[at + 8 + $0 * 2]) | UInt16(b[at + 9 + $0 * 2]) << 8) }
            }
            at += 8 + size + (size & 1)
        }
        throw AxonError("Not a WAV file")
    }
}

/// Speech as AAC, about a tenth of its size. It is made in memory, so nothing touches the disk.
public enum AAC {
    /// Nil when the system cannot do it.
    static func encode(_ pcm: PCM) -> Data? {
        var to = AudioStreamBasicDescription()
        to.mSampleRate = 16_000; to.mFormatID = kAudioFormatMPEG4AAC; to.mChannelsPerFrame = 1; to.mFramesPerPacket = 1024
        guard !pcm.isEmpty, let from = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true), let aac = AVAudioFormat(streamDescription: &to),
            let c = AVAudioConverter(from: from, to: aac), let input = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: AVAudioFrameCount(pcm.count))
        else { return nil }
        c.bitRate = 24_000
        input.frameLength = input.frameCapacity
        pcm.withUnsafeBufferPointer { input.int16ChannelData![0].update(from: $0.baseAddress!, count: pcm.count) }
        var all = Data(), given = false
        while true {
            let o = AVAudioCompressedBuffer(format: aac, packetCapacity: 16, maximumPacketSize: c.maximumOutputPacketSize)
            let status = c.convert(to: o, error: nil) { _, s in
                s.pointee = given ? .endOfStream : .haveData
                defer { given = true }
                return given ? nil : input
            }
            guard status != .error else { return nil }
            for i in 0..<Int(o.packetCount) {
                let p = o.packetDescriptions![i], n = Int(p.mDataByteSize) + 7
                // The header players look for before each packet: AAC-LC, 16 kHz, one channel, and the length.
                all += [0xFF, 0xF1, 0x60, 0x40 | UInt8(n >> 11), UInt8(n >> 3 & 0xFF), UInt8(n & 7) << 5 | 0x1F, 0xFC]
                all += Data(bytes: o.data + Int(p.mStartOffset), count: Int(p.mDataByteSize))
            }
            if status == .endOfStream || o.packetCount == 0 { return all }
        }
    }
}

/// The microphone as 16 kHz mono chunks of 80 ms.
public final class Microphone: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private let queue = DispatchQueue(label: "axon.mic")
    private var pending: PCM = [], observer: NSObjectProtocol?
    private var out: AsyncThrowingStream<PCM, Error>.Continuation?
    private var room: RoomAudio?, listener: AudioObjectPropertyListenerBlock?
    private let opening = DispatchQueue(label: "axon.room.open")
    /// Counts starts, so that a late result of an earlier one is ignored.
    private var round = 0
    private var allowed = false, paused = false, echoCancellation = true
    /// Why the plain microphone does not work, if so.
    private var problem: AxonError?
    private let lock = NSLock()
    /// When the speakers were last read, and when they last made a sound.
    private var checked = Date.distantPast, sounded = Date.distantPast
    /// Whether the speakers may be heard right now. True as well when that is not known.
    public var playing: Bool {
        let (c, s) = lock.withLock { (checked, sounded) }, now = Date()
        // Without the permission for it, macOS gives silence instead of the Mac's sound.
        if s == .distantPast, RoomAudio.outputRuns { return true }
        return now.timeIntervalSince(c) > 1 || now.timeIntervalSince(s) < 0.5
    }
    private func note(_ speaker: [Float]) {
        let loud = speaker.contains { abs($0) > 30 } // -60 dB
        lock.withLock {
            checked = Date(); if loud { sounded = checked }
        }
    }
    private let access: (@escaping @Sendable (Bool) -> Void) -> Void
    private let source: () -> RoomAudio.Source?
    /// Gets the same sound as the wake word, so there is only one microphone stream.
    private let sounds: SoundWatch?
    /// Whether the Mac's own sound was ever seen. Without the permission for it, macOS gives silence instead.
    private var sawSpeaker = false
    public init(
        access: @escaping (@escaping @Sendable (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) },
        source: @escaping () -> RoomAudio.Source? = { RoomAudio.defaultInput.map { .device($0) } }, sounds: SoundWatch? = nil, echoCancellation: Bool = true
    ) { self.access = access; self.source = source; self.sounds = sounds; self.echoCancellation = echoCancellation }

    /// Turns echo cancellation (system audio tap + AEC) on or off while the microphone is running.
    public func setEchoCancellation(_ on: Bool) {
        queue.async {
            guard on != self.echoCancellation else { return }
            self.echoCancellation = on
            guard self.allowed, !self.paused, self.out != nil else { return }
            self.pending = []
            self.halt()
            self.start()
        }
    }

    public func chunks() -> AsyncThrowingStream<PCM, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(250)) { k in
            out = k
            k.onTermination = { _ in self.stop() } // the stream keeps this object, and so the microphone, alive
            access { ok in
                self.queue.async { if ok { self.allowed = true; if !self.paused { self.start() } } else { k.finish(throwing: AxonError("Axon can't hear you yet. In System Settings, turn it on under Privacy & Security, Microphone.")) } }
            }
        }
    }
    /// Closes the microphone, so that nothing is recorded and macOS stops showing it as in use, or opens it again.
    public func pause(_ off: Bool) {
        queue.async {
            guard off != self.paused else { return }
            self.paused = off
            guard self.allowed, self.out != nil else { return }
            self.pending = []
            if off { self.halt() } else { self.start() }
        }
    }
    /// Listens at once with the plain microphone, and moves to the one without the Mac's own sound as soon as macOS
    /// allows it. Starting that one waits while macOS asks the person, so it must not hold up the listening.
    private func start() {
        watch()
        startPlain()
        round += 1
        if echoCancellation { open(round, tries: 30) }
    }
    private func open(_ mine: Int, tries: Int) {
        guard let source = source() else { out?.finish(throwing: problem ?? AxonError("There is no microphone.")); return }
        opening.async { [weak self] in
            let room = RoomAudio(), feed = EchoFeed()
            do {
                try room.start(source) { [weak self] mic, speaker in
                    self?.note(speaker)
                    let clean = feed.push(mic, speaker)
                    self?.queue.async { if self?.room === room { self?.take(clean, speaker) } }
                }
            } catch {
                room.stop()
                self?.queue.async { if let p = self?.problem, mine == self?.round { self?.out?.finish(throwing: p) } } // neither way works
                self?.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                    if let self, mine == self.round, tries > 1 { self.open(mine, tries: tries - 1) }
                }
                return
            }
            guard let self else { return room.stop() }
            self.queue.async {
                guard mine == self.round else { return room.stop() }
                self.haltPlain(); self.room = room
            }
        }
    }
    /// Starts again when another microphone becomes the default, such as when headphones are plugged in.
    private func watch() {
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.paused else { return }; self.halt(); self.start()
        }
        listener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.input, queue, block)
    }
    private static var input = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private func startPlain() {
        problem = nil
        let input = engine.inputNode, format = format
        guard input.outputFormat(forBus: 0).sampleRate > 0 else { problem = AxonError("There is no microphone."); return }
        var converter: AVAudioConverter?
        // The device's format can change at any time, so it is taken from the sound itself.
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            let source = buffer.format
            if converter?.inputFormat != source { converter = AVAudioConverter(from: source, to: format) }
            guard let o = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / source.sampleRate) + 32) else { return }
            var used = false
            converter?.convert(to: o, error: nil) { _, status in
                status.pointee = used ? .noDataNow : .haveData
                defer { used = true }
                return used ? nil : buffer
            }
            guard o.frameLength > 0, let p = o.int16ChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: p, count: Int(o.frameLength)))
            self?.queue.async { self?.take(samples) }
        }
        do { try engine.start() } catch { problem = AxonError("The microphone did not start: \(error.localizedDescription)"); return }
        // A changed format stops the engine; start it again.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self, !self.paused, self.room == nil, self.out != nil else { return }; self.haltPlain(); self.startPlain()
            }
        }
    }
    private func take(_ s: PCM, _ speaker: [Float]? = nil) {
        if let sounds {
            if !sawSpeaker { sawSpeaker = speaker?.contains { abs($0) > 30 } ?? false }
            sounds.push(s, speaker: speaker, playing: !(speaker != nil && sawSpeaker) && RoomAudio.outputRuns)
        }
        pending += s
        while pending.count >= Embedder.chunk { out?.yield(Array(pending.prefix(Embedder.chunk))); pending.removeFirst(Embedder.chunk) }
    }
    private func halt() {
        if let listener { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.input, queue, listener) }
        listener = nil; round += 1
        if let room { room.stop(); self.room = nil; return }
        haltPlain()
    }
    private func haltPlain() { if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil; engine.stop(); engine.inputNode.removeTap(onBus: 0); engine = AVAudioEngine() }
    private func stop() {
        queue.async {
            self.halt(); self.out = nil
        }
    }
}
