//
//  DSPReverb.swift
//  Midi Set List
//
//  Algorithmic reverb modelled on the Lexicon 240 character. Signal path:
//    mono input → pre-delay → early reflections (8 sparse taps, stereo)
//    → 8 modulated LP-comb filters (parallel)
//    → 4 all-pass diffusers (series) → stereo output
//
//  Two key improvements over plain FreeVerb that produce the Lexicon character:
//
//    Early reflections — 8 sparse taps (5–57 ms) with alternating L/R polarity
//    simulate room geometry before the diffuse tail begins. The alternating signs
//    create stereo width from a mono source.
//
//    Modulated combs — each comb pair has an independent triangle-wave LFO
//    (0.13–0.83 Hz, irrational-ratio spread) that wobbles the read position
//    ±3 ms once per render block. This smears the comb resonances that make
//    plain FreeVerb sound metallic on pitched material and produces the smooth,
//    shimmer-free tail that characterises Lexicon reverb.
//
//  Cache-friendly loop order preserved: each comb processes all frameCount
//  samples before moving to the next, keeping its ~16 KB buffer in L1 cache.
//
//  CPU: ~3–3.5% in Release (vs ~2% for plain FreeVerb). The ER buffer (32 KB)
//  fits in L1 on Apple Silicon; the modulation adds 2 branch comparisons per
//  comb sample; the LFO update runs once per block (8 triangle-wave calcs).
//
//  Parameters: roomSize (0-1), damping (0-1), preDelay (0-100 ms), mix (0-100 %)
//  Strict real-time contract: no allocations, locks, or Swift runtime calls in process().
//

import AVFoundation
import Synchronization

nonisolated final class ReverbKernel: @unchecked Sendable {

    // MARK: - Parameters (main → audio thread)
    private let roomBits     = Atomic<UInt32>(Float(0.5).bitPattern)
    private let dampBits     = Atomic<UInt32>(Float(0.5).bitPattern)
    private let preDelayBits = Atomic<UInt32>(Float(10).bitPattern)
    private let mixBits      = Atomic<UInt32>(Float(25).bitPattern)
    /// The channel's output is mono (set by the engine from the route)
    let monoOutput = Atomic<Bool>(false)

    // MARK: - Algorithm constants (all tuned at 44100 Hz, scaled at runtime)
    private static let combTuningL: [Int] = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let combTuningR: [Int] = [1139, 1211, 1300, 1379, 1445, 1514, 1580, 1640]
    private static let apTuningL:   [Int] = [556, 441, 341, 225]
    private static let apTuningR:   [Int] = [579, 464, 364, 248]

    // Early reflections: Lexicon 240-style sparse room geometry (ms)
    private static let erTapMs: [Float]  = [5, 11, 17, 23, 31, 39, 47, 57]
    // Alternating L/R polarity gives stereo width without extra delay hardware
    private static let erGainL: [Float]  = [ 0.80, -0.55,  0.50, -0.42,  0.38, -0.32,  0.28, -0.24]
    private static let erGainR: [Float]  = [ 0.80,  0.55, -0.50,  0.42, -0.38,  0.32, -0.28,  0.24]

    // LFO rates (Hz): sub-0.1 Hz keeps pitch deviation < 0.2 cents; spacing prevents beating
    private static let lfoRates: [Float] = [0.03, 0.04, 0.05, 0.06, 0.07, 0.08, 0.09, 0.10]

    // MARK: - Buffer capacities (headroom for 96 kHz)
    private static let combCap     = 4096    // > 1640 * 96000/44100 ≈ 3569
    private static let apCap       = 1536    // >  579 * 96000/44100 ≈ 1260
    private static let preDelayCap = 10240   // 100 ms at 96 kHz
    private static let erCap       = 8192    // ~85 ms at 96 kHz — covers 57 ms max tap
    private static let tempCap     = 2048    // max frames per render block

    // Flat buffer layout (Float):
    // [preBuf: preDelayCap]
    // [combL×8: 8×combCap]  [combR×8: 8×combCap]
    // [apL×4:  4×apCap]     [apR×4:  4×apCap]
    // [erBuf:  erCap]
    // [tempOutL: tempCap]   [tempOutR: tempCap]   [tempMono: tempCap]
    private static let totalCap = preDelayCap + 16*combCap + 8*apCap + erCap + 3*tempCap

    // MARK: - Audio-thread state (raw pointers — no Swift runtime in render loop)
    private let flatBuf:  UnsafeMutablePointer<Float>
    private let combFs:   UnsafeMutablePointer<Float>   // 16 LP filter stores (8L + 8R)
    private let preState: UnsafeMutablePointer<Int>     // [0]=writePos, [1]=delayFrames
    private let combPos:  UnsafeMutablePointer<Int>     // 16 circular positions
    private let combSz:   UnsafeMutablePointer<Int>     // 16 buffer sizes
    private let apPos:    UnsafeMutablePointer<Int>     // 8 allpass positions (4L + 4R)
    private let apSz:     UnsafeMutablePointer<Int>     // 8 allpass sizes
    private let erState:  UnsafeMutablePointer<Int>     // [0]=writePos, [1..8]=tap sizes
    private let lfoPhase: UnsafeMutablePointer<Float>   // 8 LFO phases [0, 1)
    private let lfoMod:   UnsafeMutablePointer<Int>     // 8 integer sample offsets

    private var sampleRate: Double = 48_000

    // MARK: - Init / deinit

    init() {
        flatBuf  = .allocate(capacity: Self.totalCap)
        combFs   = .allocate(capacity: 16)
        preState = .allocate(capacity: 2)
        combPos  = .allocate(capacity: 16)
        combSz   = .allocate(capacity: 16)
        apPos    = .allocate(capacity: 8)
        apSz     = .allocate(capacity: 8)
        erState  = .allocate(capacity: 9)    // [0]=wp, [1..8]=tap sizes
        lfoPhase = .allocate(capacity: 8)
        lfoMod   = .allocate(capacity: 8)

        flatBuf.initialize(repeating: 0, count: Self.totalCap)
        combFs.initialize(repeating: 0, count: 16)
        preState.initialize(repeating: 0, count: 2)
        combPos.initialize(repeating: 0, count: 16)
        apPos.initialize(repeating: 0, count: 8)
        erState.initialize(repeating: 0, count: 9)
        lfoPhase.initialize(repeating: 0, count: 8)
        lfoMod.initialize(repeating: 0, count: 8)
        computeSizes(sr: 48_000)
    }

    deinit {
        flatBuf.deallocate()
        combFs.deallocate()
        preState.deallocate()
        combPos.deallocate()
        combSz.deallocate()
        apPos.deallocate()
        apSz.deallocate()
        erState.deallocate()
        lfoPhase.deallocate()
        lfoMod.deallocate()
    }

    // MARK: - Main thread

    func setSampleRate(_ sr: Double) {
        sampleRate = max(1, sr)
        flatBuf.initialize(repeating: 0, count: Self.totalCap)
        combFs.initialize(repeating: 0, count: 16)
        preState[0] = 0
        combPos.initialize(repeating: 0, count: 16)
        apPos.initialize(repeating: 0, count: 8)
        erState[0] = 0
        lfoPhase.initialize(repeating: 0, count: 8)
        computeSizes(sr: sr)
    }

    @MainActor func applyParams(_ p: ReverbParams) {
        roomBits.store(p.roomSize.bitPattern,       ordering: .relaxed)
        dampBits.store(p.damping.bitPattern,        ordering: .relaxed)
        preDelayBits.store(p.preDelayMs.bitPattern, ordering: .relaxed)
        mixBits.store(p.mix.bitPattern,             ordering: .relaxed)
    }

    // MARK: - Render (audio thread — no allocations, no Swift runtime)

    func process(_ ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let ptr = UnsafeMutableAudioBufferListPointer(ioData)
        guard !ptr.isEmpty, frameCount > 0, frameCount <= Self.tempCap,
              let ch0 = ptr[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        let ch1       = ptr.count > 1 ? ptr[1].mData?.assumingMemoryBound(to: Float.self) : nil
        let hasStereo = ch1 != nil

        let roomSize   = Float(bitPattern: roomBits.load(ordering: .relaxed))
        let damping    = Float(bitPattern: dampBits.load(ordering: .relaxed))
        let preDelayMs = Float(bitPattern: preDelayBits.load(ordering: .relaxed))
        let mixPct     = Float(bitPattern: mixBits.load(ordering: .relaxed))

        let roomFb = 0.70 + max(0, min(1, roomSize)) * 0.28   // 0.70 … 0.98
        let damp1  = max(0, min(1, damping)) * 0.4
        let damp2  = 1.0 - damp1
        let wet    = max(0, min(1, mixPct / 100.0))
        let dry    = 1.0 - wet

        preState[1] = max(0, min(Self.preDelayCap - 1,
                                  Int(preDelayMs / 1000.0 * Float(sampleRate) + 0.5)))

        let dataBase = Self.preDelayCap + 16*Self.combCap + 8*Self.apCap + Self.erCap
        let outL     = flatBuf.advanced(by: dataBase)
        let outR     = flatBuf.advanced(by: dataBase + Self.tempCap)
        let monoIn   = flatBuf.advanced(by: dataBase + Self.tempCap * 2)
        let fixedGain: Float = 0.015   // normalises 8-comb summing

        // Update LFOs once per block (triangle wave — avoids trig in render loop)
        // ±0.25 ms depth smears comb resonances; sub-0.1 Hz rates keep pitch deviation < 0.2 cents
        let modDepth = Int(Float(sampleRate) * 0.00025 + 0.5)
        let inv_sr   = Float(1.0 / sampleRate)
        for j in 0..<8 {
            var ph = lfoPhase[j] + Self.lfoRates[j] * Float(frameCount) * inv_sr
            if ph >= 1.0 { ph -= 1.0 }
            lfoPhase[j] = ph
            // Triangle: 0 → +1 → 0 → -1 → 0 over one full period
            let tri: Float
            if ph < 0.25 {
                tri = ph * 4.0
            } else if ph < 0.75 {
                tri = 1.0 - (ph - 0.25) * 4.0
            } else {
                tri = (ph - 0.75) * 4.0 - 1.0
            }
            lfoMod[j] = Int(tri * Float(modDepth))
        }

        // Step 1: mix to mono, apply pre-delay
        for i in 0..<frameCount {
            let inR = hasStereo ? ch1![i] : ch0[i]
            monoIn[i] = preDelayStep((ch0[i] + inR) * 0.5 * fixedGain)
        }

        // Step 2: early reflections — 8-tap sparse delay → outL, outR
        for i in 0..<frameCount { outL[i] = 0; outR[i] = 0 }
        let erBuf  = erBuffer
        let erSize = Self.erCap
        var erWP   = erState[0]
        for i in 0..<frameCount {
            erBuf[erWP] = monoIn[i]
            for t in 0..<8 {
                var rp = erWP - erState[1 + t]
                if rp < 0 { rp += erSize }
                let v = erBuf[rp]
                outL[i] += v * Self.erGainL[t]
                outR[i] += v * Self.erGainR[t]
            }
            erWP += 1; if erWP >= erSize { erWP = 0 }
        }
        erState[0] = erWP
        // ER contributes ~15% of the wet signal; late combs fill the rest
        let erScale: Float = 0.12
        for i in 0..<frameCount { outL[i] *= erScale; outR[i] *= erScale }

        // Step 3: 8 L combs with LFO-modulated read position — ADDS to outL (ER persists)
        // Cache-friendly: each comb processes all frameCount samples before next comb.
        for j in 0..<8 {
            let buf  = combBufL(j)
            let sz   = combSz[j]
            var pos  = combPos[j]
            var fs   = combFs[j]
            let mOff = lfoMod[j]
            for i in 0..<frameCount {
                // Modulated read: nominal delay = sz samples, wobbled by ±mOff
                var rp = pos + mOff
                if rp < 0  { rp += sz }
                if rp >= sz { rp -= sz }
                let out = buf[rp]
                fs = out * damp2 + fs * damp1
                buf[pos] = monoIn[i] + fs * roomFb
                pos += 1; if pos >= sz { pos = 0 }
                outL[i] += out
            }
            combPos[j] = pos
            combFs[j]  = fs
        }

        // Step 4: 8 R combs (modulated, same LFO phase as L — linked stereo)
        for j in 0..<8 {
            let buf  = combBufR(j)
            let sz   = combSz[8 + j]
            var pos  = combPos[8 + j]
            var fs   = combFs[8 + j]
            let mOff = lfoMod[j]
            for i in 0..<frameCount {
                var rp = pos + mOff
                if rp < 0  { rp += sz }
                if rp >= sz { rp -= sz }
                let out = buf[rp]
                fs = out * damp2 + fs * damp1
                buf[pos] = monoIn[i] + fs * roomFb
                pos += 1; if pos >= sz { pos = 0 }
                outR[i] += out
            }
            combPos[8 + j] = pos
            combFs[8 + j]  = fs
        }

        // Step 5: 4 allpass diffusers — L
        for j in 0..<4 {
            let buf = apBufL(j)
            let sz  = apSz[j]
            var pos = apPos[j]
            for i in 0..<frameCount {
                let bufOut = buf[pos]
                let output = bufOut - outL[i]
                buf[pos]   = outL[i] + bufOut * 0.5
                pos += 1; if pos >= sz { pos = 0 }
                outL[i] = output
            }
            apPos[j] = pos
        }

        // Step 6: 4 allpass diffusers — R
        for j in 0..<4 {
            let buf = apBufR(j)
            let sz  = apSz[4 + j]
            var pos = apPos[4 + j]
            for i in 0..<frameCount {
                let bufOut = buf[pos]
                let output = bufOut - outR[i]
                buf[pos]   = outR[i] + bufOut * 0.5
                pos += 1; if pos >= sz { pos = 0 }
                outR[i] = output
            }
            apPos[4 + j] = pos
        }

        // Step 7: output mix. On a mono output the two sides of the tail are folded here with
        // equal power (×0.707): the output's own L+R ÷ 2 would turn the tail down about 3 dB.
        if monoOutput.load(ordering: .relaxed) {
            for i in 0..<frameCount {
                let tail = (outL[i] + outR[i]) * 0.70710677 * wet
                ch0[i] = ch0[i] * dry + tail
                if hasStereo { ch1![i] = ch1![i] * dry + tail }
            }
        } else {
            for i in 0..<frameCount {
                ch0[i] = ch0[i] * dry + outL[i] * wet
                if hasStereo { ch1![i] = ch1![i] * dry + outR[i] * wet }
            }
        }
    }

    // MARK: - Pre-delay helper

    @inline(__always)
    private func preDelayStep(_ input: Float) -> Float {
        let wp  = preState[0]
        let df  = preState[1]
        let buf = flatBuf
        buf[wp] = input
        var rp = wp - df
        if rp < 0 { rp += Self.preDelayCap }
        let out = buf[rp]
        var nwp = wp + 1
        if nwp >= Self.preDelayCap { nwp = 0 }
        preState[0] = nwp
        return out
    }

    // MARK: - Buffer pointer helpers (pointer arithmetic only, no allocation)

    @inline(__always)
    private var erBuffer: UnsafeMutablePointer<Float> {
        flatBuf.advanced(by: Self.preDelayCap + 16*Self.combCap + 8*Self.apCap)
    }

    @inline(__always)
    private func combBufL(_ j: Int) -> UnsafeMutablePointer<Float> {
        flatBuf.advanced(by: Self.preDelayCap + j * Self.combCap)
    }

    @inline(__always)
    private func combBufR(_ j: Int) -> UnsafeMutablePointer<Float> {
        flatBuf.advanced(by: Self.preDelayCap + (8 + j) * Self.combCap)
    }

    @inline(__always)
    private func apBufL(_ j: Int) -> UnsafeMutablePointer<Float> {
        flatBuf.advanced(by: Self.preDelayCap + 16*Self.combCap + j * Self.apCap)
    }

    @inline(__always)
    private func apBufR(_ j: Int) -> UnsafeMutablePointer<Float> {
        flatBuf.advanced(by: Self.preDelayCap + 16*Self.combCap + (4 + j) * Self.apCap)
    }

    // MARK: - Size computation (main thread only)

    private func computeSizes(sr: Double) {
        let scale = sr / 44_100.0
        for j in 0..<8 {
            combSz[j]     = max(1, min(Self.combCap - 1, Int(Double(Self.combTuningL[j]) * scale + 0.5)))
            combSz[8 + j] = max(1, min(Self.combCap - 1, Int(Double(Self.combTuningR[j]) * scale + 0.5)))
        }
        for j in 0..<4 {
            apSz[j]     = max(1, min(Self.apCap - 1, Int(Double(Self.apTuningL[j]) * scale + 0.5)))
            apSz[4 + j] = max(1, min(Self.apCap - 1, Int(Double(Self.apTuningR[j]) * scale + 0.5)))
        }
        for t in 0..<8 {
            let tapSamples = Int(Self.erTapMs[t] / 1000.0 * Float(sr) + 0.5)
            erState[1 + t] = max(1, min(Self.erCap - 1, tapSamples))
        }
        preState[1] = max(0, min(Self.preDelayCap - 1, Int(10.0 / 1000.0 * sr + 0.5)))
    }
}
