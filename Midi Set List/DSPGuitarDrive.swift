//
//  DSPGuitarDrive.swift
//  Midi Set List
//
//  Guitar drive pedal DSP kernel — four modes:
//    screamer    Tube Screamer style: soft mid-rich saturation, sweepable high cut
//    bossDistOne DS-1 style: asymmetric hard clip, full-range tone sweep
//    vermin      RAT style: extreme gain into a hard wall, inverted filter
//    horseman    Klon style: clean/drive blend with treble sparkle
//
//  Auto-gain tracks output RMS vs. input RMS and smooths a gain correction over
//  2 s so the bypass level-matches without audible pumping.
//
//  Zero latency, zero allocations, zero Swift runtime calls in process().
//

import AVFoundation
import Synchronization

nonisolated enum GuitarDriveMode { case screamer, bossDistOne, vermin, horseman }

nonisolated final class GuitarDriveKernel: @unchecked Sendable {

    let mode: GuitarDriveMode

    // MARK: - Parameters (main thread → audio thread, lock-free)

    private let driveBits    = Atomic<UInt32>(Float(50).bitPattern)
    private let toneBits     = Atomic<UInt32>(Float(50).bitPattern)
    private let levelBits    = Atomic<UInt32>(Float(75).bitPattern)
    private let autoGainBits = Atomic<Bool>(false)

    // MARK: - Audio-thread state

    private static let maxCh = 2
    // Per-channel layout (8 doubles, stride = 8):
    //  s+0 toneLP   s+1 hpf   s+2 xprev   s+3 hp2
    //  s+4 inPow    s+5 outPow
    private let z = UnsafeMutablePointer<Double>.allocate(capacity: maxCh * 8)

    private var sr: Double = 48_000
    private var hpAlpha:  Double = 0.91   // 1-pole HPF: y = α*(y + x − xprev)
    private var hp2Coeff: Double = 0      // Horseman treble-split LPF (~3 kHz)
    private var rmsCoeff: Double = 0      // 200 ms power-tracking IIR
    private var agSmooth: Double = 0      // 2 s auto-gain tracking IIR

    // Param-derived coefficients (refreshed when drive/tone move)
    private var lastDrive:  Double = -1
    private var lastTone:   Double = -1
    private var driveGain:  Double = 1     // gain into the clipper
    private var toneCoeff:  Double = 0.5   // 1-pole LPF coefficient
    private var horseBlend: Double = 0     // Horseman: 0 = clean, 1 = full blend

    // Auto-gain running state (updated once per block)
    private var inRMS:         Double = 0
    private var outRMS:        Double = 0
    private var autoGainLinear: Double = 1.0

    init(mode: GuitarDriveMode) {
        self.mode = mode
        z.initialize(repeating: 0, count: Self.maxCh * 8)
    }

    deinit { z.deallocate() }

    // MARK: - Sample-rate setup

    func setSampleRate(_ newSR: Double) {
        guard newSR > 0 else { return }
        sr = newSR
        lastDrive = -1; lastTone = -1
        z.update(repeating: 0, count: Self.maxCh * 8)
        inRMS = 0; outRMS = 0; autoGainLinear = 1

        let hpHz: Double
        switch mode {
        case .screamer:    hpHz = 720
        case .bossDistOne: hpHz = 200
        case .vermin:      hpHz = 100
        case .horseman:    hpHz = 30
        }
        hpAlpha  = exp(-2 * .pi * hpHz / newSR)
        hp2Coeff = 1 - exp(-2 * .pi * 3_000 / newSR)
        rmsCoeff = 1 - exp(-1 / (newSR * 0.200))
        agSmooth = 1 - exp(-1 / (newSR * 2.0))
    }

    // MARK: - Param apply (main thread)

    @MainActor func applyParams(_ p: ScreamerParams) {
        driveBits.store(Float(p.drive).bitPattern, ordering: .relaxed)
        toneBits.store(Float(p.tone).bitPattern, ordering: .relaxed)
        levelBits.store(Float(p.level).bitPattern, ordering: .relaxed)
        autoGainBits.store(p.autoGain, ordering: .relaxed)
    }

    @MainActor func applyParams(_ p: BossDistOneParams) {
        driveBits.store(Float(p.dist).bitPattern, ordering: .relaxed)
        toneBits.store(Float(p.tone).bitPattern, ordering: .relaxed)
        levelBits.store(Float(p.level).bitPattern, ordering: .relaxed)
        autoGainBits.store(p.autoGain, ordering: .relaxed)
    }

    @MainActor func applyParams(_ p: VerminParams) {
        driveBits.store(Float(p.distortion).bitPattern, ordering: .relaxed)
        toneBits.store(Float(p.filter).bitPattern, ordering: .relaxed)
        levelBits.store(Float(p.volume).bitPattern, ordering: .relaxed)
        autoGainBits.store(p.autoGain, ordering: .relaxed)
    }

    @MainActor func applyParams(_ p: HorsemanParams) {
        driveBits.store(Float(p.gain).bitPattern, ordering: .relaxed)
        toneBits.store(Float(p.treble).bitPattern, ordering: .relaxed)
        levelBits.store(Float(p.output).bitPattern, ordering: .relaxed)
        autoGainBits.store(p.autoGain, ordering: .relaxed)
    }

    // MARK: - Render (audio thread — no allocations, no Swift runtime calls)

    func process(_ ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let ptr = UnsafeMutableAudioBufferListPointer(ioData)
        guard !ptr.isEmpty else { return }
        let channels = min(Self.maxCh, ptr.count)

        let drive       = Double(Float(bitPattern: driveBits.load(ordering: .relaxed)))
        let tone        = Double(Float(bitPattern: toneBits.load(ordering: .relaxed)))
        let level       = Double(Float(bitPattern: levelBits.load(ordering: .relaxed)))
        let useAutoGain = autoGainBits.load(ordering: .relaxed)

        if abs(drive - lastDrive) > 0.05 || abs(tone - lastTone) > 0.05 {
            recomputeCoeffs(drive: drive / 100, tone: tone / 100)
            lastDrive = drive; lastTone = tone
        }

        let levelLin = level / 100.0
        let ag = useAutoGain ? autoGainLinear : 1.0

        switch mode {
        case .screamer:    processScreamer(ptr, ch: channels, n: frameCount,
                                           lv: levelLin, ag: ag, rms: useAutoGain)
        case .bossDistOne: processBoss(ptr, ch: channels, n: frameCount,
                                       lv: levelLin, ag: ag, rms: useAutoGain)
        case .vermin:      processVermin(ptr, ch: channels, n: frameCount,
                                         lv: levelLin, ag: ag, rms: useAutoGain)
        case .horseman:    processHorseman(ptr, ch: channels, n: frameCount,
                                           lv: levelLin, ag: ag, rms: useAutoGain,
                                           trebleBoost: (tone / 100) * 0.6)
        }

        if useAutoGain {
            let target = outRMS > 1e-9 ? sqrt(inRMS / outRMS) : 1.0
            autoGainLinear += agSmooth * (max(0.1, min(10, target)) - autoGainLinear)
        }
    }

    // MARK: - Screamer (Tube Screamer style)

    private func processScreamer(_ ptr: UnsafeMutableAudioBufferListPointer,
                                   ch: Int, n: Int, lv: Double, ag: Double, rms: Bool) {
        let g = driveGain, tc = toneCoeff, ha = hpAlpha, rc = rmsCoeff
        var inP = inRMS, outP = outRMS

        for c in 0..<ch {
            guard let buf = ptr[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let s = c * 8
            var lp = z[s], hpf = z[s+1], xp = z[s+2]

            for i in 0..<n {
                let x = Double(buf[i])
                if rms { inP += rc * (x * x - inP) }
                hpf = ha * (hpf + x - xp); xp = x
                let clipped = GuitarDriveKernel.fastTanh(g * hpf)
                lp += tc * (clipped - lp)
                if rms { outP += rc * (lp * lp - outP) }
                buf[i] = Float(lp * ag * lv)
            }
            z[s] = lp; z[s+1] = hpf; z[s+2] = xp
        }
        inRMS = inP; outRMS = outP
    }

    // MARK: - Boss Dist-One (DS-1 style)

    private func processBoss(_ ptr: UnsafeMutableAudioBufferListPointer,
                               ch: Int, n: Int, lv: Double, ag: Double, rms: Bool) {
        let g = driveGain, tc = toneCoeff, ha = hpAlpha, rc = rmsCoeff
        var inP = inRMS, outP = outRMS

        for c in 0..<ch {
            guard let buf = ptr[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let s = c * 8
            var lp = z[s], hpf = z[s+1], xp = z[s+2]

            for i in 0..<n {
                let x = Double(buf[i])
                if rms { inP += rc * (x * x - inP) }
                hpf = ha * (hpf + x - xp); xp = x
                // Asymmetric: positive half clips harder than negative (DS-1 even harmonics)
                let pos = GuitarDriveKernel.fastTanh(g * max(0, hpf))
                let neg = GuitarDriveKernel.fastTanh(g * min(0, hpf) * 0.9)
                let clipped = pos + neg
                lp += tc * (clipped - lp)
                if rms { outP += rc * (lp * lp - outP) }
                buf[i] = Float(lp * ag * lv)
            }
            z[s] = lp; z[s+1] = hpf; z[s+2] = xp
        }
        inRMS = inP; outRMS = outP
    }

    // MARK: - Vermin (RAT style)

    private func processVermin(_ ptr: UnsafeMutableAudioBufferListPointer,
                                 ch: Int, n: Int, lv: Double, ag: Double, rms: Bool) {
        let g = driveGain, tc = toneCoeff, ha = hpAlpha, rc = rmsCoeff
        var inP = inRMS, outP = outRMS

        for c in 0..<ch {
            guard let buf = ptr[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let s = c * 8
            var lp = z[s], hpf = z[s+1], xp = z[s+2]

            for i in 0..<n {
                let x = Double(buf[i])
                if rms { inP += rc * (x * x - inP) }
                hpf = ha * (hpf + x - xp); xp = x
                let y = GuitarDriveKernel.fastTanh(g * hpf)
                // Hard wall adds the bite the RAT is known for
                let clipped = max(-0.95, min(0.95, y))
                lp += tc * (clipped - lp)
                if rms { outP += rc * (lp * lp - outP) }
                buf[i] = Float(lp * ag * lv)
            }
            z[s] = lp; z[s+1] = hpf; z[s+2] = xp
        }
        inRMS = inP; outRMS = outP
    }

    // MARK: - Horseman (Klon style)

    private func processHorseman(_ ptr: UnsafeMutableAudioBufferListPointer,
                                   ch: Int, n: Int, lv: Double, ag: Double, rms: Bool,
                                   trebleBoost: Double) {
        let g = driveGain, blend = horseBlend
        let ha = hpAlpha, h2c = hp2Coeff, rc = rmsCoeff
        var inP = inRMS, outP = outRMS

        for c in 0..<ch {
            guard let buf = ptr[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
            let s = c * 8
            var hpf = z[s+1], xp = z[s+2], hp2 = z[s+3]

            for i in 0..<n {
                let x = Double(buf[i])
                if rms { inP += rc * (x * x - inP) }
                hpf = ha * (hpf + x - xp); xp = x

                // Treble-split: hp2 is the low band, highBand is the sparkle above 3 kHz
                hp2 += h2c * (hpf - hp2)
                let highBand = hpf - hp2

                let clean   = hpf + trebleBoost * highBand
                let clipped = GuitarDriveKernel.fastTanh(g * hpf)
                let out     = clean + blend * (clipped - hpf)

                if rms { outP += rc * (out * out - outP) }
                buf[i] = Float(out * ag * lv)
            }
            z[s+1] = hpf; z[s+2] = xp; z[s+3] = hp2
        }
        inRMS = inP; outRMS = outP
    }

    // MARK: - Coefficient computation

    private func recomputeCoeffs(drive d: Double, tone t: Double) {
        switch mode {
        case .screamer:
            driveGain = 1 + 99 * d * d                        // 1 → 100
            let fc = 700 * pow(10, t)                          // 700 Hz → 7 kHz
            toneCoeff = 1 - exp(-2 * .pi * min(fc, sr * 0.45) / sr)

        case .bossDistOne:
            driveGain = 1 + 399 * d * d                        // 1 → 400
            let fc = 800 * pow(10, t)                          // 800 Hz → 8 kHz
            toneCoeff = 1 - exp(-2 * .pi * min(fc, sr * 0.45) / sr)

        case .vermin:
            driveGain = 1 + 1999 * d * d                       // 1 → 2000
            let fc = 5_000 * pow(0.02, t)                      // 5 kHz → 100 Hz (inverted)
            toneCoeff = 1 - exp(-2 * .pi * min(fc, sr * 0.45) / sr)

        case .horseman:
            horseBlend = d * d                                  // 0 = clean, 1 = blend
            driveGain  = 1 + 7 * d                             // 1 → 8 (mild Klon drive)
            toneCoeff  = 1                                      // not used
        }
    }

    // MARK: - DSP helper

    @inline(__always)
    private static func fastTanh(_ x: Double) -> Double {
        let x2 = x * x
        return x * (27 + x2) / (27 + 9 * x2)
    }
}
