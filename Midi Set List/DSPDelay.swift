//
//  DSPDelay.swift
//  Midi Set List
//
//  Tape-style stereo delay: LP-filtered feedback for HF roll-off (like magnetic
//  tape playback), ping-pong option that cross-feeds the L/R feedback paths, and
//  continuous wet/dry mix. The delay time is readable from an Atomic each block,
//  so live parameter changes take effect within one buffer.
//
//  Strict real-time contract: no allocations, locks, or Swift runtime calls in process().
//

import AVFoundation
import Synchronization

nonisolated final class DelayKernel: @unchecked Sendable {

    // MARK: - Parameters (main thread → audio thread)
    private let delayMsBits  = Atomic<UInt32>(Float(250).bitPattern)
    private let feedbackBits = Atomic<UInt32>(Float(35).bitPattern)   // %, 0 – 95
    private let highDampBits = Atomic<UInt32>(Float(30).bitPattern)   // %, 0 – 100
    private let mixBits      = Atomic<UInt32>(Float(30).bitPattern)   // %, 0 – 100
    private let pingPongBit  = Atomic<UInt32>(0)
    /// The channel's output is mono (set by the engine from the route)
    let monoOutput = Atomic<Bool>(false)
    private let duckingBit   = Atomic<UInt32>(0)

    // MARK: - Audio-thread state
    private static let maxCap = 192_001   // 2 s at 96 kHz, plus one sample headroom

    // Flat buffer: [L: 0 ..< maxCap] [R: maxCap ..< 2*maxCap]
    private let flatBuf: UnsafeMutablePointer<Float>
    // [0] write position,  [1] current delay in frames (recomputed each block)
    private let iState: UnsafeMutablePointer<Int>
    // [0] LP envelope L,  [1] LP envelope R,  [2] LP alpha,  [3] last highDamp value
    private let fState: UnsafeMutablePointer<Float>

    private var sampleRate: Double = 48_000

    init() {
        flatBuf = .allocate(capacity: Self.maxCap * 2)
        iState  = .allocate(capacity: 2)
        fState  = .allocate(capacity: 7)    // [0-1] LP env, [2] LP alpha, [3] last damp, [4] duck env, [5-6] duck coeffs
        flatBuf.initialize(repeating: 0, count: Self.maxCap * 2)
        iState.initialize(repeating: 0, count: 2)
        fState.initialize(repeating: 0, count: 7)
        fState[2] = 1.0            // LP alpha = 1 -> transparent until first block
        fState[3] = .nan           // sentinel: triggers LP recalc on first block
        fState[5] = Float(1.0 - exp(-1.0 / (0.005 * 48_000)))  // duck attack  ~5 ms at 48 kHz default
        fState[6] = Float(1.0 - exp(-1.0 / (0.3  * 48_000)))   // duck release ~300 ms at 48 kHz default
    }

    deinit {
        flatBuf.deallocate()
        iState.deallocate()
        fState.deallocate()
    }

    // MARK: - Main thread

    func setSampleRate(_ sr: Double) {
        sampleRate = max(1, sr)
        flatBuf.initialize(repeating: 0, count: Self.maxCap * 2)
        iState[0] = 0
        iState[1] = max(1, Int(sr * 0.25 + 0.5))                        // 250 ms default
        fState[0] = 0; fState[1] = 0
        fState[3] = .nan                                                  // force LP recalc
        fState[4] = 0                                                     // duck envelope
        fState[5] = Float(1.0 - exp(-1.0 / (0.005 * max(1, sr))))        // duck attack  ~5 ms
        fState[6] = Float(1.0 - exp(-1.0 / (0.3  * max(1, sr))))         // duck release ~300 ms
    }

    @MainActor func applyParams(_ p: DelayParams) {
        delayMsBits.store(p.delayTimeMs.bitPattern,  ordering: .relaxed)
        feedbackBits.store(p.feedback.bitPattern,    ordering: .relaxed)
        highDampBits.store(p.highDamp.bitPattern,    ordering: .relaxed)
        mixBits.store(p.mix.bitPattern,              ordering: .relaxed)
        pingPongBit.store(p.pingPong ? 1 : 0,        ordering: .relaxed)
        duckingBit.store(p.ducking ? 1 : 0,          ordering: .relaxed)
    }

    // MARK: - Render (audio thread only -- no allocations, no runtime)

    func process(_ ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let ptr = UnsafeMutableAudioBufferListPointer(ioData)
        guard !ptr.isEmpty,
              let ch0 = ptr[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        let ch1       = ptr.count > 1 ? ptr[1].mData?.assumingMemoryBound(to: Float.self) : nil
        let hasStereo = ch1 != nil

        // Load params atomically
        let delayMs  = Float(bitPattern: delayMsBits.load(ordering: .relaxed))
        let fbPct    = Float(bitPattern: feedbackBits.load(ordering: .relaxed))
        let dampPct  = Float(bitPattern: highDampBits.load(ordering: .relaxed))
        let mixPct   = Float(bitPattern: mixBits.load(ordering: .relaxed))
        // On a mono output ping-pong would only halve every repeat in the L+R fold-down
        let pingPong = pingPongBit.load(ordering: .relaxed) != 0 && !monoOutput.load(ordering: .relaxed)
        let ducking  = duckingBit.load(ordering: .relaxed)  != 0

        let fbGain = max(0, min(0.95, fbPct / 100.0))
        let wet    = max(0, min(1, mixPct / 100.0))
        let dry    = 1.0 - wet

        // Delay in frames: recomputed each block (live-safe)
        let df = max(1, min(Self.maxCap - 1, Int(delayMs / 1000.0 * Float(sampleRate) + 0.5)))

        // LP alpha: logarithmic curve 0% damp -> 20 kHz, 100% damp -> 200 Hz
        if dampPct != fState[3] {
            let d      = max(0.0, min(1.0, Double(dampPct) / 100.0))
            let cutoff = max(10.0, 20_000.0 * exp(-d * log(100.0)))
            fState[2]  = Float(1.0 - exp(-2.0 * .pi * cutoff / sampleRate))
            fState[3]  = dampPct
        }
        let alpha = fState[2]

        let cap  = Self.maxCap
        let bufL = flatBuf
        let bufR = flatBuf.advanced(by: cap)
        var wp      = iState[0]
        var lpL     = fState[0]
        var lpR     = fState[1]
        var duckEnv = fState[4]
        let duckAtk = fState[5]
        let duckRel = fState[6]

        for i in 0..<frameCount {
            var rp = wp - df
            if rp < 0 { rp += cap }

            let dL  = bufL[rp]
            let dR  = bufR[rp]
            let inL = ch0[i]
            let inR = hasStereo ? ch1![i] : inL

            // 1-pole LP in feedback path damps HF like tape head gap
            lpL += alpha * (dL * fbGain - lpL)
            lpR += alpha * (dR * fbGain - lpR)

            if pingPong {
                bufL[wp] = inL + lpR   // L delay fed by R's attenuated echo
                bufR[wp] = inR + lpL   // R delay fed by L's attenuated echo
            } else {
                bufL[wp] = inL + lpL
                bufR[wp] = inR + lpR
            }

            wp += 1
            if wp >= cap { wp = 0 }

            // Envelope follower for ducking (always runs so toggling is glitch-free)
            let inputAbs = (abs(inL) + (hasStereo ? abs(inR) : abs(inL))) * (hasStereo ? 0.5 : 1.0)
            duckEnv += (inputAbs > duckEnv ? duckAtk : duckRel) * (inputAbs - duckEnv)

            // Duck: attenuate wet when input is loud; tails open fully in silence
            let wetGain = ducking ? max(0.15, 1.0 - duckEnv * 5.0) : 1.0

            ch0[i] = inL * dry + dL * wet * wetGain
            if hasStereo { ch1![i] = inR * dry + dR * wet * wetGain }
        }

        iState[0] = wp
        fState[0] = lpL
        fState[1] = lpR
        fState[4] = duckEnv
    }
}
