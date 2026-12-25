import Combine
import Foundation

/// Walks the person through a new wake phrase: say it, train, try it out, and only then replace the old one.
/// The recordings stay in memory and are gone when this object is.
@MainActor
public final class WakeSetup: ObservableObject {
    public enum Step: Equatable, Sendable {
        case choosing
        /// Saying the phrase, or reading one of `sentences` aloud.
        case recording, reading
        case training(Double)
        case trying
        case failed(String)
    }
    public static let takes = 6, tries = 3
    @Published public private(set) var step = Step.choosing
    @Published public private(set) var phrase = WakePhrase("")
    /// How many recordings, sentences or tries of the current step are done.
    @Published public private(set) var done = 0
    /// What went wrong with the last recording, or what was heard.
    @Published public private(set) var note = ""
    @Published public private(set) var level = 0.0
    @Published public private(set) var falseTriggersPerHour = 0.0

    private let engine: Engine
    private var own: [PCM] = [], ordinary: [PCM] = [], misheard: [String] = []
    private var result: WakeTrainer.Result?, work: Task<Void, Never>?, listener: Listener?
    private var detector: VoiceDetector?, before: [PCM] = [], speech: [PCM] = [], quiet = 0
    var train: @Sendable (WakeTrainer, @escaping @Sendable (Double) -> Void) async throws -> WakeTrainer.Result = { try await $0.train(progress: $1) }

    public init(_ engine: Engine) { self.engine = engine }
    /// Why a recording cannot start now, if so.
    public var blocked: String? {
        if engine.speech == nil { return "Axon is not listening. Allow the microphone, or wait until Axon has started." }
        if engine.busy { return "Axon is working on a task. Wait for it or stop it first." }
        return nil
    }
    public var microphoneOff: Bool { engine.muted }
    public func turnMicrophoneOn() { engine.muted = false; objectWillChange.send() }
    public var sentences: [String] { phrase.cyrillic ? Array(WakeTrainer.russian.prefix(2)) : Array(WakeTrainer.english.prefix(2)) }
    public var recommended: Bool { done >= 2 }

    public func record(_ text: String) {
        let p = WakePhrase(text)
        guard p.advice?.blocks != true, blocked == nil else { return }
        do { detector = try VoiceDetector() } catch { step = .failed(error.localizedDescription); return }
        work?.cancel()
        phrase = p; own = []; ordinary = []; misheard = []; result = nil; listener = nil; note = ""; done = 0
        step = .recording
        clear()
        engine.tap = { [weak self] in await self?.hear($0) }
    }
    private func clear() { before = []; speech = []; quiet = 0; detector?.reset() }

    private func hear(_ c: PCM) async {
        level = min(1, Double(c.map { abs(Int($0)) }.max() ?? 0) / 16_000)
        if step == .trying { return await tryOut(c) }
        guard step == .recording || step == .reading, let voice = try? detector?.push(c) else { return }
        if speech.isEmpty {
            before = before.suffix(5) + [c]
            if voice > 0.5 { speech = before; quiet = 0 }
            return
        }
        speech.append(c)
        quiet = voice > 0.5 ? 0 : quiet + 1
        if quiet < 9, speech.count < 125 { return }
        let take = speech.flatMap { $0 }
        clear()
        await step == .recording ? keep(take) : keepSentence(take)
    }
    private func keep(_ take: PCM) async {
        guard let recognize = engine.speech, let sound = WakeTrainer.trimmed(take) else { note = "That was too short. Say it again."; return }
        guard sound.count < 16_000 * 3 else { note = "That was too long. Say only “\(phrase.text)”."; return }
        guard sound.map({ abs(Int($0)) }).max()! < 32_700 else { note = "That was too loud. Move back a little."; return }
        let said: String
        do { said = try await recognize(take, phrase) } catch { note = error.localizedDescription; return }
        guard step == .recording else { return } // closed meanwhile
        if phrase.learn(said) {
            own.append(take); done += 1; note = ""
        } else {
            misheard.append(said)
            note = said.isEmpty ? "I did not catch that. Say it again." : "I heard “\(said)”. Say it again."
            // Axon checks the text too, so a phrase that is never written down right would not work.
            if misheard.count >= 4, misheard.count > own.count {
                end()
                step = .failed("Speech recognition does not understand “\(phrase.text)” well: it heard “\(said)”. Choose another phrase.")
            }
            return
        }
        if done == Self.takes { step = .reading; done = 0 }
    }
    private func keepSentence(_ take: PCM) {
        guard take.count > 16_000 else { note = "Read the whole sentence."; return }
        ordinary.append(take); done += 1; note = ""
        if done == sentences.count { startTraining() }
    }

    private func startTraining() {
        engine.tap = nil
        step = .training(0); level = 0
        let trainer = WakeTrainer(phrase, own: own, ordinary: ordinary), train = train
        work = Task { [weak self] in
            do {
                let r = try await train(trainer) { p in
                    Task { @MainActor in if case .training(let old)? = self?.step, p > old { self?.step = .training(p) } }
                }
                try Task.checkCancellation()
                self?.startTrying(r)
            } catch is CancellationError {} catch { self?.step = .failed(error.localizedDescription) }
        }
    }
    /// The real listener with the new model, but what it hears is only counted.
    private func startTrying(_ r: WakeTrainer.Result) {
        guard let recognize = engine.speech else { step = .failed(blocked ?? "Axon stopped listening."); return }
        let phrase = phrase
        do {
            listener = Listener(
                ears: try ModelEars(r.head), phrase: phrase, onText: { [weak self] t, named in Task { @MainActor in self?.tried(t, named) } }, transcribe: { try await recognize($0, phrase) })
        } catch { step = .failed(error.localizedDescription); return }
        result = r; falseTriggersPerHour = r.falseTriggersPerHour; done = 0; note = ""
        step = .trying
        engine.tap = { [weak self] in await self?.hear($0) }
    }
    private func tryOut(_ c: PCM) async {
        do { _ = try await listener?.push(c) } catch { note = error.localizedDescription }
    }
    private func tried(_ text: String, _ named: Bool) {
        guard step == .trying else { return }
        if named { done += 1; note = "Heard: \(text)" } else { note = "Heard no “\(phrase.text)” in: \(text)" }
        let l = listener
        Task { await l?.sleep() } // each try starts with the phrase again
    }

    /// Replaces the old phrase with the new one.
    public func accept() throws {
        guard let result, step == .trying else { return }
        try engine.use(phrase, result.head)
        cancel()
    }
    /// Stops and forgets every recording. The phrase in use stays.
    public func cancel() { end(); step = .choosing }
    private func end() {
        work?.cancel(); work = nil; engine.tap = nil
        own = []; ordinary = []; misheard = []; result = nil; listener = nil; done = 0; note = ""; level = 0
        clear()
    }
}

extension Engine {
    func use(_ p: WakePhrase, _ head: WakeHead) throws {
        try store.save(.init(phrase: p, head: head))
        voice = Voice(phrase: p, head: head)
        log("Now listening for “\(p.text)”")
    }
    /// Goes back to "Axon" and deletes what was learned from the person's voice.
    public func useDefaultPhrase() throws {
        try store.clear()
        voice = Voice(phrase: .axon, head: nil)
        log("Now listening for “Axon”")
    }
}
