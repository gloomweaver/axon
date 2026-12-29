import AxonEngine
import SwiftUI

struct SoundSettings: View {
    @ObservedObject var model: Model

    private var statusText: String {
        if !model.listens { return "Microphone off" }
        if model.state.muted { return "Muted" }
        if model.mood == .dictating { return "Dictating" }
        if model.mood == .listening { return "Hearing you" }
        return model.alwaysListen ? "Always listening" : "Listening for “\(model.engine.phrase.text)”"
    }

    private var statusColor: Color {
        if !model.listens || model.state.muted { return .red }
        if model.mood == .listening || model.mood == .dictating { return Color(red: 0.22, green: 0.74, blue: 0.97) }
        return model.alwaysListen ? Color(red: 0.24, green: 0.85, blue: 0.58) : Color(red: 0.65, green: 0.48, blue: 1.0)
    }

    private var previewText: String {
        let live = model.state.live.trimmingCharacters(in: .whitespacesAndNewlines)
        if !live.isEmpty { return live }
        let heard = model.state.heard.trimmingCharacters(in: .whitespacesAndNewlines)
        if !heard.isEmpty { return heard }
        return model.listens && !model.state.muted ? "Speak to preview what Axon hears…" : "Turn on the microphone to preview live audio."
    }

    private var isLivePreview: Bool {
        !model.state.live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: statusColor.opacity(0.75), radius: 5)
                    Text(statusText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                    Spacer()
                    Text(model.echoCancellation ? "Echo Cancel ON" : "Raw Mic")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(model.echoCancellation ? Color(red: 0.22, green: 0.74, blue: 0.97) : Color.white.opacity(0.6))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(
                            (model.echoCancellation ? Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.16) : Color.white.opacity(0.08)),
                            in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(
                                model.echoCancellation ? Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.38) : Color.white.opacity(0.14),
                                lineWidth: 0.75))
                }

                SoundwaveCanvas(
                    level: model.listens && !model.state.muted ? Double(model.audioLevel) : 0,
                    active: model.listens && !model.state.muted,
                    accent: statusColor)
                    .frame(height: 92)

                HStack(spacing: 8) {
                    Image(systemName: isLivePreview ? "waveform" : "quote.bubble")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isLivePreview ? Color(red: 0.22, green: 0.74, blue: 0.97) : Color.white.opacity(0.45))
                    Text(previewText)
                        .font(.system(size: 12.5, weight: isLivePreview ? .medium : .regular))
                        .foregroundStyle(isLivePreview ? Color.white.opacity(0.68) : Color.white.opacity(0.45))
                        .lineLimit(2)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
            }
            .padding(14)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.082, green: 0.098, blue: 0.140), Color(red: 0.042, green: 0.050, blue: 0.078)],
                            startPoint: .top, endPoint: .bottom))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.85))
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            .listRowBackground(Color.clear)
        } header: {
            Text("Live Input Preview")
        }

        Section("Audio Processing") {
            Toggle(isOn: $model.echoCancellation) {
                Text("Echo cancellation")
                Text("Removes your Mac's speaker audio from the microphone so videos and music don't trigger Axon.")
            }
            .disabled(!model.listens)
            Toggle(isOn: $model.wakeChime) {
                Text("Wake chime")
                Text("Plays a subtle sound when Axon hears its wake word.")
            }
            .disabled(!model.listens)
        }

        Section("Voice Input") {
            Toggle(isOn: $model.listens) {
                Text("Listen for “Axon”")
                Text("When this is off, the microphone stays closed, also after a restart. Dictation needs it too.")
            }
            Toggle(isOn: $model.alwaysListen) {
                Text("Always listen")
                Text("Act on anything you say without saying “Axon” first. Best in a quiet room.")
            }
            .disabled(!model.listens)
            Toggle(
                isOn: Binding(
                    get: { model.state.muted },
                    set: { model.engine.muted = $0 })
            ) {
                Text("Mute microphone")
                Text("Temporarily closes the microphone until you unmute it.")
            }
            .disabled(!model.listens)
        }

        Section("Spoken Answers") {
            Toggle(
                isOn: Binding(
                    get: { (model.choices["answers"] ?? model.engine.settings["answers"]) == "on" },
                    set: { try? model.engine.settings.set("answers", $0 ? "on" : "off", by: .hand) })
            ) {
                Text("Speak answers aloud")
                Text("Reads replies out loud when you speak to Axon.")
            }
            Picker(
                "Speaking speed",
                selection: Binding(
                    get: { model.choices["speed"] ?? model.engine.settings["speed"] },
                    set: { try? model.engine.settings.set("speed", $0, by: .hand) })
            ) {
                ForEach(["slow", "normal", "fast", "very fast"], id: \.self) { speed in
                    Text(speed.capitalized).tag(speed)
                }
            }
        }
    }
}

/// Multi-layered liquid soundwave visualizer driven by real-time microphone audio levels.
struct SoundwaveCanvas: View {
    let level: Double
    let active: Bool
    let accent: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let midY = size.height / 2
                let energy = active ? max(0.06, min(1.0, level)) : 0.02

                // Subtle reactive spectrum bars behind the liquid waves
                let barCount = 36
                let barSpacing = size.width / CGFloat(barCount)
                for i in 0..<barCount {
                    let norm = Double(i) / Double(barCount - 1)
                    let bell = sin(norm * .pi) // taper at left/right edges
                    let ripple = 0.5 + 0.5 * sin(t * 4.2 + norm * 14.0) * cos(t * 2.3 - norm * 7.0)
                    let h = max(3.0, size.height * 0.68 * energy * bell * (0.35 + 0.65 * ripple))
                    let x = CGFloat(i) * barSpacing + barSpacing * 0.28
                    let rect = CGRect(x: x, y: midY - h / 2, width: max(2.0, barSpacing * 0.44), height: h)
                    let barPath = Path(roundedRect: rect, cornerRadius: 2)
                    context.fill(barPath, with: .color(accent.opacity(0.14 + 0.22 * energy * bell)))
                }

                // Three layered liquid sine waves
                let layers: [(amp: Double, freq: Double, speed: Double, phase: Double, width: CGFloat, color: Color)] = [
                    (0.42, 2.2, 3.1, 0.0, 2.2, Color(red: 0.65, green: 0.48, blue: 1.0).opacity(0.65)),
                    (0.36, 3.1, -3.9, 1.4, 2.0, accent.opacity(0.85)),
                    (0.24, 4.4, 5.2, 2.7, 1.3, Color.white.opacity(0.72)),
                ]

                for layer in layers {
                    var path = Path()
                    let steps = 80
                    for s in 0...steps {
                        let u = Double(s) / Double(steps)
                        let x = CGFloat(u) * size.width
                        let env = pow(sin(u * .pi), 1.4)
                        let yOffset = sin(u * .pi * 2.0 * layer.freq + t * layer.speed + layer.phase)
                            * (size.height * layer.amp * energy * env)
                        let pt = CGPoint(x: x, y: midY + CGFloat(yOffset))
                        if s == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                    }
                    context.stroke(path, with: .color(layer.color), style: StrokeStyle(lineWidth: layer.width, lineCap: .round, lineJoin: .round))
                }

                // Hairline center horizon glow
                var horizon = Path()
                horizon.move(to: CGPoint(x: 0, y: midY))
                horizon.addLine(to: CGPoint(x: size.width, y: midY))
                context.stroke(horizon, with: .color(Color.white.opacity(0.08)), lineWidth: 0.75)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
