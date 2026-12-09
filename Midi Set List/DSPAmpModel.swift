//
//  DSPAmpModel.swift
//  Midi Set List
//
//  Amp + cabinet emulation kernel. Signal chain per sample:
//    input HPF → tone stack (bass/mid/treble) → preamp clip → power amp → presence → cabinet
//
//  Cabinet is 5 biquads (IIR) per cab type. Auto-gain matches output RMS to input over 2 s.
//  Zero latency. Zero allocations in process().
//

import AVFoundation
import Synchronization

nonisolated final class AmpModelKernel: @unchecked Sendable {

    // MARK: - Parameters (main → audio thread, lock-free)

    private let ampIdx       = Atomic<UInt32>(0)
    private let cabIdx       = Atomic<UInt32>(0)
    private let gainBits     = Atomic<UInt32>(Float(40).bitPattern)
    private let bassBits     = Atomic<UInt32>(Float(50).bitPattern)
    private let midBits      = Atomic<UInt32>(Float(50).bitPattern)
    private let trebleBits   = Atomic<UInt32>(Float(50).bitPattern)
    private let presenceBits = Atomic<UInt32>(Float(50).bitPattern)
    private let volumeBits   = Atomic<UInt32>(Float(75).bitPattern)
    private let autoGainBits = Atomic<Bool>(false)

    // MARK: - Audio-thread state

    private static let maxCh = 2
    // Per-channel (24 doubles, stride 24):
    //  s+0,1  tone bass biquad w1,w2
    //  s+2,3  tone mid biquad
    //  s+4,5  tone treble biquad
    //  s+6,7  presence biquad
    //  s+8..17  cabinet biquads 0..4 (2 states each)
    //  s+18  input HPF y    s+19 input HPF xprev
    private let z = UnsafeMutablePointer<Double>.allocate(capacity: maxCh * 24)

    private var sr: Double = 48_000
    private var hpAlpha: Double = 0.995   // gentle 30 Hz rumble cut
    private var rmsCoeff: Double = 0
    private var agSmooth: Double = 0

    // Biquad cache (rebuilt in rebuildFilters, audio thread only)
    private var toneBass   = Biquad.unity
    private var toneMid    = Biquad.unity
    private var toneTreble = Biquad.unity
    private var presenceBQ = Biquad.unity
    private var cab        = (Biquad.unity, Biquad.unity, Biquad.unity, Biquad.unity, Biquad.unity)
    private var driveGain: Double = 5
    private var powerGain: Double = 2
    private var powerNorm: Double = 0.5

    // Change detection
    private var lastAmpIdx: UInt32 = 99, lastCabIdx: UInt32 = 99
    private var lastBass = -1.0, lastMid = -1.0, lastTreble = -1.0
    private var lastPres = -1.0, lastGain = -1.0

    // Auto-gain
    private var inRMS:  Double = 0
    private var outRMS: Double = 0
    private var autoGainLinear: Double = 1.0

    init() { z.initialize(repeating: 0, count: Self.maxCh * 24) }
    deinit { z.deallocate() }

    // MARK: - Setup

    func setSampleRate(_ newSR: Double) {
        guard newSR > 0 else { return }
        sr = newSR
        lastAmpIdx = 99; lastCabIdx = 99
        lastBass = -1; lastMid = -1; lastTreble = -1; lastPres = -1; lastGain = -1
        z.update(repeating: 0, count: Self.maxCh * 24)
        inRMS = 0; outRMS = 0; autoGainLinear = 1
        hpAlpha  = exp(-2 * .pi * 30 / newSR)
        rmsCoeff = 1 - exp(-1 / (newSR * 0.200))
        agSmooth = 1 - exp(-1 / (newSR * 2.0))
    }

    // MARK: - Param apply (main thread)

    @MainActor func applyParams(_ p: AmpModelParams) {
        ampIdx.store(UInt32(AmpType.allCases.firstIndex(of: p.amp) ?? 0),       ordering: .relaxed)
        cabIdx.store(UInt32(CabinetType.allCases.firstIndex(of: p.cabinet) ?? 0), ordering: .relaxed)
        gainBits.store(Float(p.gain).bitPattern,     ordering: .relaxed)
        bassBits.store(Float(p.bass).bitPattern,     ordering: .relaxed)
        midBits.store(Float(p.mid).bitPattern,       ordering: .relaxed)
        trebleBits.store(Float(p.treble).bitPattern, ordering: .relaxed)
        presenceBits.store(Float(p.presence).bitPattern, ordering: .relaxed)
        volumeBits.store(Float(p.volume).bitPattern, ordering: .relaxed)
        autoGainBits.store(p.autoGain, ordering: .relaxed)
    }

    // MARK: - Render (audio thread)

    func process(_ ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let ptr = UnsafeMutableAudioBufferListPointer(ioData)
        guard !ptr.isEmpty else { return }
        let channels = min(Self.maxCh, ptr.count)

        let ai   = ampIdx.load(ordering: .relaxed)
        let ci   = cabIdx.load(ordering: .relaxed)
        let gain = Double(Float(bitPattern: gainBits.load(ordering: .relaxed)))
        let bass = Double(Float(bitPattern: bassBits.load(ordering: .relaxed)))
        let mid  = Double(Float(bitPattern: midBits.load(ordering: .relaxed)))
        let tre  = Double(Float(bitPattern: trebleBits.load(ordering: .relaxed)))
        let pres = Double(Float(bitPattern: presenceBits.load(ordering: .relaxed)))
        let vol  = Double(Float(bitPattern: volumeBits.load(ordering: .relaxed)))
        let useAG = autoGainBits.load(ordering: .relaxed)

        if ai != lastAmpIdx || ci != lastCabIdx || abs(gain - lastGain) > 0.1 ||
           abs(bass - lastBass) > 0.1 || abs(mid - lastMid) > 0.1 ||
           abs(tre - lastTreble) > 0.1 || abs(pres - lastPres) > 0.1 {
            rebuildFilters(ai: ai, ci: ci, gain: gain,
                           bass: bass, mid: mid, treble: tre, pres: pres)
            lastAmpIdx = ai; lastCabIdx = ci; lastGain = gain
            lastBass = bass; lastMid = mid; lastTreble = tre; lastPres = pres
        }

        let lv = vol / 100, ag = useAG ? autoGainLinear : 1.0
        let ha = hpAlpha, rc = rmsCoeff, dg = driveGain, pg = powerGain, pn = powerNorm
        let tb = toneBass, tm = toneMid, tt = toneTreble, pr = presenceBQ
        let c0 = cab.0, c1 = cab.1, c2 = cab.2, c3 = cab.3, c4 = cab.4
        var inP = inRMS, outP = outRMS

        for c in 0..<channels {
            guard let buf = ptr[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let s = c * 24
            var tw1 = z[s],    tw2 = z[s+1]
            var mw1 = z[s+2],  mw2 = z[s+3]
            var rw1 = z[s+4],  rw2 = z[s+5]
            var pw1 = z[s+6],  pw2 = z[s+7]
            var c0w1 = z[s+8], c0w2 = z[s+9]
            var c1w1 = z[s+10],c1w2 = z[s+11]
            var c2w1 = z[s+12],c2w2 = z[s+13]
            var c3w1 = z[s+14],c3w2 = z[s+15]
            var c4w1 = z[s+16],c4w2 = z[s+17]
            var hpY  = z[s+18],hpXp = z[s+19]

            for i in 0..<frameCount {
                let x = Double(buf[i])
                if useAG { inP += rc * (x * x - inP) }

                // Input HPF (1-pole, removes rumble)
                hpY = ha * (hpY + x - hpXp); hpXp = x

                // Tone stack
                var sig = tb.process(hpY, w1: &tw1, w2: &tw2)
                sig = tm.process(sig, w1: &mw1, w2: &mw2)
                sig = tt.process(sig, w1: &rw1, w2: &rw2)

                // Preamp saturation (ai is constant per block; branch predicts perfectly)
                switch ai {
                case 1: // Marshall: asymmetric even-harmonic crunch
                    sig = AmpModelKernel.fastTanh(dg * max(0, sig))
                        + AmpModelKernel.fastTanh(dg * 0.92 * min(0, sig))
                case 3: // Mesa: tight rectifier wall
                    sig = max(-0.9, min(0.9, AmpModelKernel.fastTanh(dg * sig)))
                default: // Fender + Ampeg: symmetric soft clip
                    sig = AmpModelKernel.fastTanh(dg * sig)
                }

                // Power amp: gentle saturation + compression
                sig = AmpModelKernel.fastTanh(pg * sig) * pn

                // Presence shelf + cabinet
                sig = pr.process(sig, w1: &pw1, w2: &pw2)
                sig = c0.process(sig, w1: &c0w1, w2: &c0w2)
                sig = c1.process(sig, w1: &c1w1, w2: &c1w2)
                sig = c2.process(sig, w1: &c2w1, w2: &c2w2)
                sig = c3.process(sig, w1: &c3w1, w2: &c3w2)
                sig = c4.process(sig, w1: &c4w1, w2: &c4w2)

                if useAG { outP += rc * (sig * sig - outP) }
                buf[i] = Float(sig * ag * lv)
            }

            z[s]    = tw1;  z[s+1]  = tw2;  z[s+2]  = mw1;  z[s+3]  = mw2
            z[s+4]  = rw1;  z[s+5]  = rw2;  z[s+6]  = pw1;  z[s+7]  = pw2
            z[s+8]  = c0w1; z[s+9]  = c0w2; z[s+10] = c1w1; z[s+11] = c1w2
            z[s+12] = c2w1; z[s+13] = c2w2; z[s+14] = c3w1; z[s+15] = c3w2
            z[s+16] = c4w1; z[s+17] = c4w2; z[s+18] = hpY;  z[s+19] = hpXp
        }

        inRMS = inP; outRMS = outP
        if useAG {
            let target = outP > 1e-9 ? sqrt(inP / outP) : 1.0
            autoGainLinear += agSmooth * (max(0.1, min(10, target)) - autoGainLinear)
        }
    }

    // MARK: - Filter rebuild (audio thread)

    private func rebuildFilters(ai: UInt32, ci: UInt32,
                                 gain: Double, bass: Double, mid: Double,
                                 treble: Double, pres: Double) {
        // Per-amp tone centre frequencies, EQ ranges, and drive/power config
        let bassHz, midHz, trebleHz: Double
        let bassRange, midRange, trebleRange: Double
        let driveMax, pwrGain, pwrNorm: Double
        switch ai {
        case 0:  // Fender Clean — Deluxe/Twin character
            (bassHz, midHz, trebleHz) = (200, 700, 3_500)
            (bassRange, midRange, trebleRange) = (8, 6, 10)
            (driveMax, pwrGain, pwrNorm) = (15, 1.5, 0.67)
        case 1:  // Marshall Crunch — JCM800 character
            (bassHz, midHz, trebleHz) = (250, 1_000, 3_000)
            (bassRange, midRange, trebleRange) = (10, 8, 10)
            (driveMax, pwrGain, pwrNorm) = (50, 2.5, 0.50)
        case 2:  // Ampeg Bass — SVT character
            (bassHz, midHz, trebleHz) = (120, 400, 2_500)
            (bassRange, midRange, trebleRange) = (10, 8, 8)
            (driveMax, pwrGain, pwrNorm) = (25, 1.5, 0.67)
        default: // Mesa High Gain — Rectifier character
            (bassHz, midHz, trebleHz) = (100, 750, 3_000)
            (bassRange, midRange, trebleRange) = (8, 6, 10)
            (driveMax, pwrGain, pwrNorm) = (200, 3.0, 0.40)
        }

        let bassDB   = (bass   - 50) / 50 * bassRange
        let midDB    = (mid    - 50) / 50 * midRange
        let trebleDB = (treble - 50) / 50 * trebleRange
        let presDB   = (pres   - 50) / 50 * 8.0   // ±8 dB at 3 kHz

        toneBass   = .lowShelf(fc: bassHz,   gainDB: bassDB,   sr: sr)
        toneMid    = .peaking(fc: midHz,     gainDB: midDB,    Q: 1.0, sr: sr)
        toneTreble = .highShelf(fc: trebleHz,gainDB: trebleDB, sr: sr)
        presenceBQ = .highShelf(fc: 3_000,   gainDB: presDB,   sr: sr)

        driveGain = 1 + (driveMax - 1) * pow(gain / 100, 2.0)
        powerGain = pwrGain
        powerNorm = pwrNorm

        let cabs = Self.cabinetBiquads(ci, sr: sr)
        cab = (cabs[0], cabs[1], cabs[2], cabs[3], cabs[4])
    }

    // MARK: - Cabinet library

    private static func cabinetBiquads(_ idx: UInt32, sr: Double) -> [Biquad] {
        switch idx {
        case 0:  // Jensen 1×12 — Fender combo character
            return [.hpf2(fc: 80,   Q: 0.707, sr: sr),
                    .peaking(fc: 150,  gainDB:  2.0, Q: 1.5, sr: sr),
                    .peaking(fc: 350,  gainDB: -2.5, Q: 1.0, sr: sr),
                    .peaking(fc: 3000, gainDB:  2.5, Q: 1.5, sr: sr),
                    .highShelf(fc: 6000, gainDB: -8.0, sr: sr)]
        case 1:  // Celestion Greenback 2×12 — Marshall character
            return [.hpf2(fc: 100,  Q: 0.8,   sr: sr),
                    .peaking(fc: 200,  gainDB:  1.5, Q: 1.2, sr: sr),
                    .peaking(fc: 900,  gainDB:  1.5, Q: 0.8, sr: sr),
                    .peaking(fc: 4000, gainDB:  3.5, Q: 1.5, sr: sr),
                    .highShelf(fc: 6500, gainDB: -10.0, sr: sr)]
        case 2:  // Celestion Vintage 30 4×12 — Mesa / high-gain character
            return [.hpf2(fc: 120,  Q: 0.9,   sr: sr),
                    .peaking(fc: 800,  gainDB: -2.0, Q: 1.0, sr: sr),
                    .peaking(fc: 1200, gainDB:  2.0, Q: 1.5, sr: sr),
                    .peaking(fc: 4500, gainDB:  4.0, Q: 1.5, sr: sr),
                    .highShelf(fc: 7000, gainDB: -12.0, sr: sr)]
        case 3:  // Ampeg 8×10 — bass character
            return [.hpf2(fc: 50,   Q: 0.707, sr: sr),
                    .peaking(fc: 80,   gainDB:  3.0, Q: 1.5, sr: sr),
                    .peaking(fc: 400,  gainDB:  1.5, Q: 0.8, sr: sr),
                    .peaking(fc: 2500, gainDB:  2.0, Q: 1.5, sr: sr),
                    .highShelf(fc: 5000, gainDB: -12.0, sr: sr)]
        default: // Flat — no cabinet
            return Array(repeating: .unity, count: 5)
        }
    }

    // MARK: - Biquad (Direct Form II, Audio EQ Cookbook coefficients)

    private struct Biquad {
        let b0, b1, b2, a1, a2: Double
        static let unity = Biquad(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

        @inline(__always)
        func process(_ x: Double, w1: inout Double, w2: inout Double) -> Double {
            let w = x - a1 * w1 - a2 * w2
            let y = b0 * w + b1 * w1 + b2 * w2
            w2 = w1; w1 = w; return y
        }

        static func peaking(fc: Double, gainDB g: Double, Q: Double, sr: Double) -> Biquad {
            let A = pow(10, g / 40), w0 = 2 * .pi * fc / sr
            let alpha = sin(w0) / (2 * Q)
            let b0 = 1 + alpha * A, b1 = -2 * cos(w0), b2 = 1 - alpha * A
            let a0 = 1 + alpha / A, a1 = -2 * cos(w0), a2 = 1 - alpha / A
            return Biquad(b0: b0/a0, b1: b1/a0, b2: b2/a0, a1: a1/a0, a2: a2/a0)
        }

        static func lowShelf(fc: Double, gainDB g: Double, sr: Double) -> Biquad {
            let A = pow(10, g / 40), w0 = 2 * .pi * fc / sr, cosw = cos(w0)
            let alpha = sin(w0) / 2 * (sqrt(A) + 1 / sqrt(A))
            let b0 =    A * ((A+1) - (A-1)*cosw + 2*sqrt(A)*alpha)
            let b1 =  2*A * ((A-1) - (A+1)*cosw)
            let b2 =    A * ((A+1) - (A-1)*cosw - 2*sqrt(A)*alpha)
            let a0 =        (A+1) + (A-1)*cosw + 2*sqrt(A)*alpha
            let a1 =   -2 * ((A-1) + (A+1)*cosw)
            let a2 =        (A+1) + (A-1)*cosw - 2*sqrt(A)*alpha
            return Biquad(b0: b0/a0, b1: b1/a0, b2: b2/a0, a1: a1/a0, a2: a2/a0)
        }

        static func highShelf(fc: Double, gainDB g: Double, sr: Double) -> Biquad {
            let A = pow(10, g / 40), w0 = 2 * .pi * fc / sr, cosw = cos(w0)
            let alpha = sin(w0) / 2 * (sqrt(A) + 1 / sqrt(A))
            let b0 =    A * ((A+1) + (A-1)*cosw + 2*sqrt(A)*alpha)
            let b1 = -2*A * ((A-1) + (A+1)*cosw)
            let b2 =    A * ((A+1) + (A-1)*cosw - 2*sqrt(A)*alpha)
            let a0 =        (A+1) - (A-1)*cosw + 2*sqrt(A)*alpha
            let a1 =    2 * ((A-1) - (A+1)*cosw)
            let a2 =        (A+1) - (A-1)*cosw - 2*sqrt(A)*alpha
            return Biquad(b0: b0/a0, b1: b1/a0, b2: b2/a0, a1: a1/a0, a2: a2/a0)
        }

        static func hpf2(fc: Double, Q: Double, sr: Double) -> Biquad {
            let w0 = 2 * .pi * fc / sr, cosw = cos(w0), alpha = sin(w0) / (2 * Q)
            let b0 = (1 + cosw) / 2, b1 = -(1 + cosw), b2 = (1 + cosw) / 2
            let a0 = 1 + alpha, a1 = -2 * cosw, a2 = 1 - alpha
            return Biquad(b0: b0/a0, b1: b1/a0, b2: b2/a0, a1: a1/a0, a2: a2/a0)
        }
    }

    @inline(__always)
    private static func fastTanh(_ x: Double) -> Double {
        let x2 = x * x; return x * (27 + x2) / (27 + 9 * x2)
    }
}
