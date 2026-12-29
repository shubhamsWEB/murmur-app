// Sound from what the network asks for in every frame: pulses that follow the pitch, and noise, both shaped by filters.
// After sound.rs of SVARANVA-1 (Abhitodan, Apache-2.0; scripts/licenses/voice). Nothing in here is learned.

import Foundation

struct SourceFilter {
    /// Samples a second, one channel.
    static let rate = 24_000
    /// Samples for every value of pitch and loudness.
    static let frame = 300

    /// What the network draws over the frequencies, twice a frame: loudness of the pulses, cosine and sine of their
    /// phase, loudness of the noise, and how much the noise follows the pulses (four curves). One more number moves
    /// the pulses in time.
    private static let curves = 8, points = 80, row = curves * points + 1
    /// Four times a frame: the loudness of short bursts, as in p, t and k.
    private static let burstPoints = 24
    private static let loudest: Float = 6, harmonics: Float = 64, highest: Float = 11_000, unvoiced: Float = 10

    private let windows = Spectrum(size: 600, hop: 150), bursts = Spectrum(size: 150, hop: 75)
    private let between: Between, burstBetween: Between

    init() {
        between = Between(bins: windows.bins, points: Self.points)
        burstBetween = Between(bins: bursts.bins, points: Self.burstPoints)
    }

    /// `f0`: hertz for every frame. `noise`: normal random numbers, `frame` for every frame.
    func render(filters: ArraySlice<Float>, bursts drawnBursts: ArraySlice<Float>, f0: [Float], noise: ArraySlice<Float>) throws -> [Float] {
        let frames = f0.count, row = Self.row, points = Self.points
        guard frames > 1, filters.count == 2 * frames * row, drawnBursts.count == 4 * frames * Self.burstPoints, noise.count == frames * Self.frame else {
            throw SpeakingError.file("its parts don't fit together")
        }
        let filters = Array(filters), drawnBursts = Array(drawnBursts), noise = Array(noise)
        let signals = excite(f0, noise)
        let bins = windows.bins
        var voice = Overlap(noise.count), clicks = Overlap(noise.count)
        var re = [Float](repeating: 0, count: bins), im = re
        var work = Spectrum.Work(windows)
        filters.withUnsafeBufferPointer { all in
            for window in 0...2 * frames {
                let half = min(window, 2 * frames - 1)  // there is one window more than half frames
                let drawn = all.baseAddress! + half * row
                let breath = windows.forward(noise, window, &work)
                let nearby = f0[max(0, window / 2 - 2)..<min(frames, (window + 1) / 2 + 1)]
                if nearby.allSatisfy({ $0 <= Self.unvoiced }) {
                    for bin in 0..<bins {
                        let gain = expf(min(between.at(drawn + 3 * points, bin), Self.loudest))
                        re[bin] = breath.re[bin] * gain
                        im[bin] = breath.im[bin] * gain
                    }
                } else {
                    let pulses = signals.map { windows.forward($0, window, &work) }
                    let shift = 0.5 * tanh(Double(drawn[row - 1])) * 2 * .pi
                    let turn = shift * Double(Self.rate / 2) / Double(bins - 1) / Double(max(f0[half / 2], 60))
                    for bin in 0..<bins {
                        let cosine = between.at(drawn + points, bin), sine = between.at(drawn + 2 * points, bin)
                        let gain = expf(min(between.at(drawn, bin), Self.loudest)) / max((cosine * cosine + sine * sine).squareRoot(), 1e-4)
                        let angle = turn * Double(bin), a = Float(cos(angle)), b = Float(sin(angle))
                        let fr = (cosine * a - sine * b) * gain, fi = (cosine * b + sine * a) * gain
                        var ar = breath.re[bin], ai = breath.im[bin]
                        for i in 1..<5 {
                            let share = between.at(drawn + (3 + i) * points, bin)
                            ar += pulses[i].re[bin] * share
                            ai += pulses[i].im[bin] * share
                        }
                        let air = expf(min(between.at(drawn + 3 * points, bin), Self.loudest))
                        let (pr, pi) = (pulses[0].re[bin], pulses[0].im[bin])
                        re[bin] = pr * fr - pi * fi + ar * air
                        im[bin] = pr * fi + pi * fr + ai * air
                    }
                }
                windows.back(re, im, window, &voice, &work)
            }
        }
        let backwards = Array(noise.reversed())
        var small = Spectrum.Work(bursts)
        drawnBursts.withUnsafeBufferPointer { all in
            for window in 0...4 * frames {
                let drawn = all.baseAddress! + min(window, 4 * frames - 1) * Self.burstPoints
                var spectrum = bursts.forward(backwards, window, &small)
                for bin in 0..<bursts.bins {
                    let gain = expf(min(burstBetween.at(drawn, bin), Self.loudest))
                    spectrum.re[bin] *= gain
                    spectrum.im[bin] *= gain
                }
                bursts.back(spectrum.re, spectrum.im, window, &clicks, &small)
            }
        }
        return zip(voice.finish(), clicks.finish()).map { $0 + $1 }
    }

    /// The pulses, and noise that swells and fades with them, once and twice a cycle. The pitch is given for the middle
    /// of every frame; in between, the phase moves evenly.
    private func excite(_ f0: [Float], _ noise: [Float]) -> [[Float]] {
        var out = [[Float]](repeating: [Float](repeating: 0, count: noise.count), count: 5)
        func step(_ i: Int) -> Double { Double(f0[i]) * Double(Self.frame) / Double(Self.rate) }  // cycles from the frame before to this one
        var phase = 0.0, before: Float = 0
        for (i, pitch) in f0.enumerated() {
            phase = (phase + step(i)).truncatingRemainder(dividingBy: 1)
            let now = Float(phase)
            if pitch > Self.unvoiced {
                let count = min(max((Self.highest / pitch).rounded(.up) - 1, 0), Self.harmonics)
                let first: (Float, Float) = i == 0 ? (now, 0) : (before, Float(step(i)))
                let second: (Float, Float) = (now, i + 1 == f0.count ? 0 : Float(step(i + 1)))
                for (half, part) in [first, second].enumerated() {
                    let start = i * Self.frame + half * Self.frame / 2, passed: Float = 0.5 - 0.5 * Float(half)
                    for j in 0..<Self.frame / 2 {
                        let cycles = part.0 + part.1 * (passed + (Float(j) + 0.5) / Float(Self.frame))
                        let x = Float.pi * (cycles - cycles.rounded(.toNearestOrEven))
                        // sin 2x + sin 4x + … + sin 2nx = sin nx · sin (n + 1)x / sin x
                        let s = sinf(x), c = cosf(x), near = abs(x) < 1e-4
                        let sum = near ? count * (count + 1) * x : sinf(count * x) * sinf((count + 1) * x) / s
                        let at = start + j, air = noise[at]
                        let once = (1 - 2 * s * s, 2 * s * c)
                        out[0][at] = 0.1 * sum
                        out[1][at] = air * once.0
                        out[2][at] = air * once.1
                        out[3][at] = air * (2 * once.0 * once.0 - 1)
                        out[4][at] = air * 2 * once.1 * once.0
                    }
                }
            }
            before = now
        }
        return out
    }

    /// Values at every frequency from a few points that are equally spaced for the ear.
    private struct Between {
        let lower: [Int], share: [Float]
        init(bins: Int, points: Int) {
            func mel(_ bin: Int) -> Float { log1pf(Float(SourceFilter.rate) / 2 * Float(bin) / Float(bins - 1) / 700) }
            let places = (0..<bins).map { mel($0) / mel(bins - 1) * Float(points - 1) }
            lower = places.map { min(Int($0), points - 2) }
            share = zip(places, lower).map { $0 - Float($1) }
        }
        @inline(__always) func at(_ points: UnsafePointer<Float>, _ bin: Int) -> Float {
            points[lower[bin]] * (1 - share[bin]) + points[lower[bin] + 1] * share[bin]
        }
    }
}

/// Spectra of overlapping windows whose middles lie `hop` samples apart, and the way back.
struct Spectrum {
    struct Bins { var re: [Float], im: [Float] }
    /// Room to work in, kept from one window to the next.
    struct Work {
        var re: [Float], im: [Float], re2: [Float], im2: [Float]
        init(_ s: Spectrum) { re = [Float](repeating: 0, count: s.size); im = re; re2 = re; im2 = re }
    }
    let size: Int, hop: Int, bins: Int
    private let window: [Float], factors: [Int], cosine: [Float], sine: [Float]

    init(size: Int, hop: Int) {
        self.size = size
        self.hop = hop
        bins = size / 2 + 1
        window = (0..<size).map { 0.5 - 0.5 * cosf(2 * .pi * Float($0) / Float(size)) }
        cosine = (0..<size).map { Float(cos(2 * Double.pi * Double($0) / Double(size))) }
        sine = (0..<size).map { Float(sin(2 * Double.pi * Double($0) / Double(size))) }
        var rest = size, found: [Int] = []
        for f in [4, 2, 3, 5] { while rest % f == 0 { found.append(f); rest /= f } }
        precondition(rest == 1)
        factors = found
    }

    /// The Fourier transform of work.re and work.im, in place (Stockham's way: no reordering afterwards). `way`: -1, or 1 for back.
    private func transform(_ work: inout Work, _ way: Float) {
        var before = 1
        let n = size
        cosine.withUnsafeBufferPointer { cosine in sine.withUnsafeBufferPointer { sine in
            for f in factors {
                let after = n / (before * f)
                work.re.withUnsafeBufferPointer { ar in work.im.withUnsafeBufferPointer { ai in
                    work.re2.withUnsafeMutableBufferPointer { br in work.im2.withUnsafeMutableBufferPointer { bi in
                        for k in 0..<before {
                            for q in 0..<f {
                                // Where this output stands: k + q · before. Its inputs turn by that much each.
                                let place = k + q * before, turn = place * after
                                for m in 0..<after {
                                    let from = k * f * after + m
                                    var r = ar[from], i = ai[from]  // j = 0: not turned
                                    var angle = 0
                                    for j in 1..<f {
                                        angle += turn
                                        if angle >= n { angle -= n }
                                        let x = ar[from + j * after], y = ai[from + j * after]
                                        let c = cosine[angle], s = way * sine[angle]
                                        r += x * c - y * s
                                        i += x * s + y * c
                                    }
                                    br[place * after + m] = r
                                    bi[place * after + m] = i
                                }
                            }
                        }
                    } }
                } }
                swap(&work.re, &work.re2)
                swap(&work.im, &work.im2)
                before *= f
            }
        } }
    }

    /// The spectrum around window `number`. Beyond its ends, a signal goes on as its mirror image.
    func forward(_ signal: [Float], _ number: Int, _ work: inout Work) -> Bins {
        let start = number * hop - size / 2, last = signal.count - 1
        for i in 0..<size {
            let at = abs(start + i)
            work.re[i] = signal[max(0, min(at, 2 * last - at))] * window[i]
            work.im[i] = 0
        }
        transform(&work, -1)
        return Bins(re: Array(work.re[..<bins]), im: Array(work.im[..<bins]))
    }

    fileprivate func back(_ re: [Float], _ im: [Float], _ number: Int, _ to: inout Overlap, _ work: inout Work) {
        for i in 0..<bins {
            work.re[i] = re[i]
            work.im[i] = i == 0 || i == bins - 1 ? 0 : im[i]
        }
        for i in bins..<size { work.re[i] = re[size - i]; work.im[i] = -im[size - i] }
        transform(&work, 1)
        let start = number * hop - size / 2, scale = 1 / Float(size)
        for i in max(0, -start)..<min(size, to.sum.count - start) {
            to.sum[start + i] += work.re[i] * window[i] * scale
            to.weight[start + i] += window[i] * window[i]
        }
    }
}

/// Windows on their way to becoming a signal again.
private struct Overlap {
    var sum: [Float], weight: [Float]
    init(_ samples: Int) { sum = [Float](repeating: 0, count: samples); weight = sum }
    func finish() -> [Float] { zip(sum, weight).map { $1 > 0 ? $0 / $1 : 0 } }
}
