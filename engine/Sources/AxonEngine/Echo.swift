import Accelerate
import Foundation

/// Removes the Mac's own sound from the microphone. It learns how the speakers sound in this room from the two signals
/// alone, subtracts that, and then turns down what is left of it. Works on 16 kHz blocks of 16 ms.
///
/// The filter is the partitioned one from J.-S. Valin, "On Adjusting the Learning Rate in Frequency Domain Echo
/// Cancellation With Double-Talk" (2007), so it keeps still while the person speaks over the sound.
public final class EchoCanceller {
    public static let block = 256
    private static let n = block, size = 2 * block, bins = block + 1, parts = 20 // 320 ms of speaker delay and room
    private struct Spectrum: Equatable { var re = [Float](repeating: 0, count: bins), im = [Float](repeating: 0, count: bins) }

    private let setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!
    private var x = [Float](repeating: 0, count: size) // two blocks of the speaker signal
    private var history = [Spectrum](repeating: Spectrum(), count: parts)
    /// How many blocks the speakers have been silent. Once every part of the history is silent there is nothing to remove.
    private var silent = parts + 2
    private var learning = [Spectrum](repeating: Spectrum(), count: parts), trusted = [Spectrum](repeating: Spectrum(), count: parts)
    private var power = [Float](repeating: 1, count: bins), errorMean = [Float](repeating: 0, count: bins), echoMean = [Float](repeating: 0, count: bins)
    private var pey: Float = 1, pyy: Float = 1, leak: Float = 0, learned: Float = 0, adapted = false
    private var gain1: Float = 0, gain2: Float = 0, var1: Float = 0, var2: Float = 0
    private var lastMic: Float = 0, lastSpeaker: Float = 0, lastOut: Float = 0
    private var tailError = [Float](repeating: 0, count: block), tailEcho = [Float](repeating: 0, count: block), overlap = [Float](repeating: 0, count: block)
    private var gains = [Float](repeating: 1, count: bins)
    private let window: [Float] = (0..<size).map { sin(.pi * (Float($0) + 0.5) / Float(size)) }
    /// How much quieter the speakers' part has become, in decibels, averaged over about 2 seconds.
    public private(set) var removed: Float = 0
    private var micNow: Float = 0, outNow: Float = 0, hold = 25, level: Float = 1
    private var before: Float = 0, after: Float = 0
    public init() {}
    deinit { vDSP_destroy_fftsetup(setup) }

    private func transform(_ t: [Float]) -> Spectrum {
        var re = t, im = [Float](repeating: 0, count: Self.size), s = Spectrum()
        run(&re, &im, FFTDirection(kFFTDirection_Forward))
        let k = 1 / Float(Self.size)
        for i in 0..<Self.bins { s.re[i] = re[i] * k; s.im[i] = im[i] * k }
        return s
    }
    private func inverse(_ s: Spectrum) -> [Float] {
        var re = [Float](repeating: 0, count: Self.size), im = re
        for i in 0..<Self.bins { re[i] = s.re[i]; im[i] = s.im[i] }
        for i in 1..<Self.n { re[Self.size - i] = s.re[i]; im[Self.size - i] = -s.im[i] }
        run(&re, &im, FFTDirection(kFFTDirection_Inverse))
        return re
    }
    private func run(_ re: inout [Float], _ im: inout [Float], _ d: FFTDirection) {
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(setup, &z, 1, 9, d)
            }
        }
    }
    private func echo(_ w: [Spectrum]) -> [Float] {
        var y = Spectrum()
        for (w, x) in zip(w, history) {
            for i in 0..<Self.bins {
                y.re[i] += w.re[i] * x.re[i] - w.im[i] * x.im[i]
                y.im[i] += w.re[i] * x.im[i] + w.im[i] * x.re[i]
            }
        }
        return Array(inverse(y)[Self.n...])
    }
    private func squares(_ a: [Float]) -> Float { vDSP.sumOfSquares(a) }
    private func energy(_ s: Spectrum) -> [Float] { (0..<Self.bins).map { s.re[$0] * s.re[$0] + s.im[$0] * s.im[$0] } }

    /// Returns the microphone block without the speakers, one block (16 ms) late.
    public func push(mic: [Float], speaker: [Float]) -> [Float] {
        // Speech has little energy in the high tones, so lift them first. The filter learns faster that way.
        var d = mic, s = speaker
        for i in 0..<Self.n { d[i] = mic[i] - 0.9 * (i > 0 ? mic[i - 1] : lastMic); s[i] = speaker[i] - 0.9 * (i > 0 ? speaker[i - 1] : lastSpeaker) }
        lastMic = mic[Self.n - 1]; lastSpeaker = speaker[Self.n - 1]

        x = Array(x[Self.n...]) + s
        let sxx = squares(s)
        silent = sxx < 1 ? min(Self.parts + 2, silent + 1) : 0
        if silent > Self.parts + 1 { return finish(rest(d), d, sxx) }
        history.removeLast(); history.insert(transform(x), at: 0)
        let xf = energy(history[0])

        // Two filters: one keeps learning, and its result is only used once it has proven better.
        let y1 = echo(trusted), e1 = vDSP.subtract(d, y1), y2 = echo(learning), e2 = vDSP.subtract(d, y2)
        let sff = squares(e1), see = squares(e2), dbf = squares(vDSP.subtract(y1, y2)) + 10
        gain1 = 0.6 * gain1 + 0.4 * (sff - see); var1 = 0.36 * var1 + 0.16 * sff * dbf
        gain2 = 0.85 * gain2 + 0.15 * (sff - see); var2 = 0.7225 * var2 + 0.0225 * sff * dbf
        var y = y1, e = e1
        if (sff - see) * abs(sff - see) > sff * dbf || gain1 * abs(gain1) > 0.5 * var1 || gain2 * abs(gain2) > 0.25 * var2 {
            trusted = learning
            gain1 = 0; gain2 = 0; var1 = 0; var2 = 0
            // Fade from the old filter to the new one inside this block.
            for i in 0..<Self.n { let k = 0.5 - 0.5 * cos(.pi * Float(i) / Float(Self.n)); e[i] = (1 - k) * e1[i] + k * e2[i]; y[i] = d[i] - e[i] }
        } else if -(sff - see) * abs(sff - see) > 4 * sff * dbf || -gain1 * abs(gain1) > 4 * var1 || -gain2 * abs(gain2) > 4 * var2 {
            learning = trusted // it got worse, so start over from the good one
            gain1 = 0; gain2 = 0; var1 = 0; var2 = 0
        }
        learn(from: e2, echo: y2, sxx: sxx, xf: xf)

        return finish(suppress(e, y), d, sxx)
    }
    private func finish(_ clean: [Float], _ d: [Float], _ sxx: Float) -> [Float] {
        let out = gate(clean, mic: d, playing: sxx > 1e5)
        before = 0.99 * before + 0.01 * squares(d); after = 0.99 * after + 0.01 * squares(out)
        removed = sxx < 1e4 ? 0 : 10 * log10(max(1, before / max(1, after)))
        return out.map {
            lastOut = $0 + 0.9 * lastOut; return lastOut
        }
    }

    /// Silences what is left of the speakers while nobody speaks over them. Drum beats would pass for speech otherwise.
    private func gate(_ out: [Float], mic d: [Float], playing: Bool) -> [Float] {
        micNow = 0.8 * micNow + 0.2 * squares(d); outNow = 0.8 * outNow + 0.2 * squares(out)
        if !adapted || !playing || outNow > 0.03 * micNow { hold = 25 } else { hold = max(0, hold - 1) } // 0.4 s
        let to: Float = hold > 0 ? 1 : 0.03, from = level
        level = to
        return out.enumerated().map { $1 * (from + (to - from) * Float($0) / Float(Self.n)) }
    }

    private func learn(from e: [Float], echo y: [Float], sxx: Float, xf: [Float]) {
        let zero = [Float](repeating: 0, count: Self.n), es = transform(zero + e), ef = energy(es), yf = energy(transform(zero + y))
        let see = squares(e) + 100, syy = squares(y), sey = abs(vDSP.dot(e, y))
        let ss = 0.35 / Float(Self.parts)
        for i in 0..<Self.bins { power[i] = (1 - ss) * power[i] + 1 + ss * xf[i] }
        // How much echo is still in the error, from how the two rise and fall together.
        var cross: Float = 0, own: Float = 0
        let spectral = Float(Self.n) / 16_000
        for i in 0..<Self.bins {
            let a = ef[i] - errorMean[i], b = yf[i] - echoMean[i]
            cross += a * b; own += b * b
            errorMean[i] += spectral * a; echoMean[i] += spectral * b
        }
        own = own.squareRoot(); cross = own > 0 ? cross / own : 0
        let rate = min(2 * spectral * syy, 0.5 * spectral * see) / see
        pey = max((1 - rate) * pey + rate * cross, 0.005 * max(pyy, 1)); pyy = max((1 - rate) * pyy + rate * own, 1); pey = min(pey, pyy)
        leak = pey / pyy
        var rer = (0.0001 * sxx + 3 * leak * syy) / see
        rer = min(0.5, max(rer, sey * sey / (1 + see * syy)))
        if !adapted, learned > Float(Self.parts), leak * syy > 0.03 * syy { adapted = true }
        var step = [Float](repeating: 0, count: Self.bins)
        if adapted {
            for i in 0..<Self.bins {
                let r = min(leak * yf[i], 0.5 * (ef[i] + 1))
                step[i] = (0.7 * r + 0.3 * rer * (ef[i] + 1)) / ((ef[i] + 1) * (power[i] + 10))
            }
        } else if sxx > Float(Self.n) * 1000 {
            let r = min(0.25 * sxx, 0.25 * see) / see
            for i in 0..<Self.bins { step[i] = r / (power[i] + 10) }
            learned += r
        } else {
            return
        }
        // Parts of the room response that matter more may move more.
        let weight = learning.map { sqrt(energy($0).reduce(1e-6, +)) }, top = max(weight.max()!, 1e-3), total = weight.reduce(0) { $0 + $1 + 0.1 * top }
        for p in 0..<Self.parts {
            let k = 0.99 * (weight[p] + 0.1 * top) / total
            var g = Spectrum()
            for i in 0..<Self.bins {
                let a = history[p].re[i], b = history[p].im[i], m = step[i] * k * Float(Self.size)
                g.re[i] = m * (a * es.re[i] + b * es.im[i]) / Float(Self.size)
                g.im[i] = m * (a * es.im[i] - b * es.re[i]) / Float(Self.size)
            }
            // Only the first half of each part may be used, or the end of a block leaks into its start.
            var t = inverse(g)
            for i in Self.n..<Self.size { t[i] = 0 }
            let c = transform(t)
            vDSP.add(learning[p].re, c.re, result: &learning[p].re); vDSP.add(learning[p].im, c.im, result: &learning[p].im)
        }
    }

    /// The same as `suppress` without anything to turn down: the two windows add up to one, so the last block comes out as it was.
    private func rest(_ d: [Float]) -> [Float] {
        if gains.contains(where: { $0 < 0.999 }) || tailEcho.contains(where: { $0 != 0 }) { return suppress(d, [Float](repeating: 0, count: Self.n)) }
        let out = tailError
        tailError = d
        for i in 0..<Self.n { overlap[i] = window[Self.n + i] * window[Self.n + i] * d[i] }
        return out
    }

    /// Turns down each tone by the share of it that is probably still echo.
    private func suppress(_ e: [Float], _ y: [Float]) -> [Float] {
        var es = transform(vDSP.multiply(window, tailError + e))
        let yf = energy(transform(vDSP.multiply(window, tailEcho + y))), ef = energy(es)
        tailError = e; tailEcho = y
        let share = adapted ? min(1, 2 * leak) : 0
        for i in 0..<Self.bins {
            let g = max(0.1, 1 - share * yf[i] / (ef[i] + 1e-3))
            gains[i] = g < gains[i] ? g : 0.5 * gains[i] + 0.5 * g
            es.re[i] *= gains[i]; es.im[i] *= gains[i]
        }
        let t = vDSP.multiply(window, inverse(es)), out = vDSP.add(overlap, Array(t[..<Self.n]))
        overlap = Array(t[Self.n...])
        return out
    }
}
