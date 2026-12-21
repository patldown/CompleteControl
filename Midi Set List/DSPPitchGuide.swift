//
//  DSPPitchGuide.swift
//  Midi Set List
//
//  Real-time DSP kernel for Pitch Guide: mono pitch correction.
//
//  Detection — YIN every 256 samples on the dry input. The autocorrelation runs through
//  vDSP_conv (vectorised, no allocation). A frame only counts as a sung note when it is
//  above the gate, inside the voice range, clearly periodic (YIN aperiodicity under a
//  threshold set by Pickiness), and has held the same pitch for a few frames. Anything
//  else — bleed, breaths, consonants, chords — is left untouched.
//
//  Decision — the nearest note in the key/scale is the target. Within ±Tolerance cents
//  nothing happens; past it, correction engages and pulls Amount% of the way to the note,
//  gliding at Retune Speed. It lets go when the singer comes back within half the
//  tolerance, changes note, or stops singing. Humanize slows the retune on held notes.
//  The target only moves to a neighbouring note once the voice is clearly past the halfway
//  point (Note Hysteresis), so wide vibrato between two notes doesn't flip the target, and a
//  few unpitched frames mid-note (a breath, a rough patch) hold the correction instead of
//  dropping it.
//
//  Note centre — when Flex lets the voice move (Tolerance above 0, so not Locked), the note,
//  the tolerance check and the amount all use the note's centre: a ~190 ms average of the
//  pitch, smoothed again at 2 Hz, which steps over vibrato. Vibrato then rides on top of a
//  steady correction instead of switching it on and off every swing, and in-tune vibrato
//  passes untouched. A move of more than 90 cents held for ~40 ms is a new note: the voice
//  itself is followed until then, and the centre restarts there. Locked (Hard, Exact) keeps
//  following the pitch moment to moment, for the stepped tuned sound.
//
//  Transpose adds a fixed shift on top of the correction, through the same shifter, so
//  tuning + transposing costs no extra latency. The Formant knob moves the voice's
//  resonances up (smaller/brighter) or down (bigger/darker) on top of that.
//
//  Bleed — "singing" means a voiced, in-range note above the gate within the last 300 ms.
//  With Only While Singing, Transpose and the Formant knob glide off between phrases so
//  bleed in the gaps passes unshifted; Bleed Duck turns the gaps down by a set amount.
//
//  Shifting, two modes:
//    • Preserve Formants (PSOLA) — one-period-wide grains cut from the input every
//      period and laid back down every period ÷ ratio. Each grain keeps its own waveform,
//      so the voice's resonances (formants) stay put and only the pitch moves. Latency is
//      two pitch periods (~8–17 ms for most voices). With no shift at all the grains are cut
//      exactly where they're laid down, a whole number of samples back, so the voice comes
//      through as a clean, unaltered delay.
//    • Off — two crossfading delay-line taps kept one detected period apart. This
//      resamples, so formants move with the pitch (fine for small fixes). Latency is one
//      pitch period.
//
//  Strict real-time contract: no allocations, locks, or Swift runtime calls in process().
//

import Accelerate
import AVFoundation
import Synchronization

nonisolated final class PitchGuideKernel: @unchecked Sendable {

    // MARK: - Parameters (main thread → audio thread)
    private let scaleMaskBits  = Atomic<UInt32>(0xFFF)               // bit n = pitch class n allowed
    private let retuneMsBits   = Atomic<UInt32>(Float(50).bitPattern)
    private let toleranceBits  = Atomic<UInt32>(Float(10).bitPattern) // cents
    private let amountBits     = Atomic<UInt32>(Float(1).bitPattern)  // 0…1
    private let humanizeBits   = Atomic<UInt32>(Float(0).bitPattern)  // 0…1
    private let pickinessBits  = Atomic<UInt32>(Float(0.5).bitPattern) // 0…1
    private let gateDBBits     = Atomic<UInt32>(Float(-45).bitPattern)
    private let minHzBits      = Atomic<UInt32>(Float(120).bitPattern)
    private let maxHzBits      = Atomic<UInt32>(Float(800).bitPattern)
    private let formantsBits   = Atomic<Bool>(true)                  // automatic formant preservation
    private let transposeBits  = Atomic<UInt32>(Float(0).bitPattern)  // semitones
    private let formantBits    = Atomic<UInt32>(Float(0).bitPattern)  // semitones, manual offset
    private let onlySingingBits = Atomic<Bool>(true)
    private let duckDBBits     = Atomic<UInt32>(Float(0).bitPattern)  // ≤ 0; 0 = off
    private let wetMixBits     = Atomic<UInt32>(Float(1).bitPattern)  // 0…1; 1 = 100% wet

    // MARK: - Meters (audio thread → main thread)
    /// Detected input note as fractional MIDI number; < 0 when nothing is being tracked
    let detectedMidiBits   = Atomic<UInt32>(Float(-1).bitPattern)
    /// Target note (integer MIDI); < 0 when not correcting
    let targetMidiBits     = Atomic<UInt32>(Float(-1).bitPattern)
    /// Correction being applied right now, in cents
    let correctionBits     = Atomic<UInt32>(Float(0).bitPattern)
    /// Input level of the latest analysis window, dBFS RMS (Learn Voice reads this)
    let inputLevelBits     = Atomic<UInt32>(Float(-120).bitPattern)
    /// Whether the singer counts as singing right now (opens the shift and the duck)
    let singingFlag        = Atomic<Bool>(false)
    /// Effect latency right now, in ms (depends on the singer's pitch and the mode)
    let latencyMsBits      = Atomic<UInt32>(Float(0).bitPattern)

    // MARK: - Buffers (allocated once)
    private static let ringSize = 8_192                 // power of two; > 2 × max period at 96 kHz
    private static let maxLag = 2_048                   // 96 kHz / 50 Hz, rounded up
    private static let hop = 256
    /// Cents past the halfway point between two notes before the target moves to the new one
    private static let noteHysteresisCents: Float = 20
    /// The same when judging on the note centre (not Locked). The centre already averages
    /// vibrato out, so a wide margin only holds a note a singer has really left: a step sung
    /// 25 cents flat would stay on the old note and be pulled the wrong way
    private static let centreHysteresisCents: Float = 5
    /// Unpitched analysis hops (~5 ms each) held through before letting go of the correction
    private static let dropoutHoldHops = 8
    /// Note centre: moving-average length (s), the smoothing after it (Hz), and what counts
    /// as a new note (semitones away, for how many hops)
    private static let centerAverageSeconds: Float = 0.19
    private static let centerSmoothHz: Float = 2
    private static let centerClampSemitones: Float = 0.8
    private static let newNoteSemitones: Float = 0.9
    private static let newNoteHops = 8
    private static let centerMaxLength = 64
    private let ring = UnsafeMutablePointer<Float>.allocate(capacity: ringSize)
    private let frame = UnsafeMutablePointer<Float>.allocate(capacity: maxLag * 2 + 4)
    private let squares = UnsafeMutablePointer<Float>.allocate(capacity: maxLag * 2 + 4)
    private let corr = UnsafeMutablePointer<Float>.allocate(capacity: maxLag + 4)
    private let cmnd = UnsafeMutablePointer<Float>.allocate(capacity: maxLag + 4)
    // PSOLA grains being played, each worked out sample by sample as its output time comes
    // (see startGrains). Fixed capacity: no allocation on the audio thread.
    private static let maxGrains = 32
    private let gMark = UnsafeMutablePointer<Int>.allocate(capacity: maxGrains)       // output centre (whole sample)
    private let gHalf = UnsafeMutablePointer<Int>.allocate(capacity: maxGrains)       // half-length, samples
    private let gCenter = UnsafeMutablePointer<Double>.allocate(capacity: maxGrains)  // input centre
    private let gFrac = UnsafeMutablePointer<Double>.allocate(capacity: maxGrains)    // mark − true centre
    private let gPhi = UnsafeMutablePointer<Double>.allocate(capacity: maxGrains)     // input read rate
    private let gTwoCos = UnsafeMutablePointer<Double>.allocate(capacity: maxGrains)  // window recurrence
    private let gCPrev = UnsafeMutablePointer<Double>.allocate(capacity: maxGrains)
    private let gCCurr = UnsafeMutablePointer<Double>.allocate(capacity: maxGrains)
    private var grainCount = 0
    private let centerHistory = UnsafeMutablePointer<Float>.allocate(capacity: centerMaxLength)

    // MARK: - Audio thread state
    private(set) var sampleRate: Double = 48_000
    private var writeIndex = 0
    private var hopCounter = 0

    // Detection / decision
    private var lastMidi: Float = -1
    private var stableHops = 0
    private var engaged = false
    private var targetNote = -1
    private var noteHops = 0
    private var desiredCents: Float = 0
    private var smoothCoeff: Float = 1
    // Note-change debounce: require 2 consecutive hops on a new note before committing,
    // so a single stray frame can't flip the correction target and cause warble.
    private var pendingNote = -1
    private var pendingNoteHops = 0
    // Rolling 3-point tau history for median filter; suppresses single-hop YIN outliers
    // that would otherwise jitter PSOLA grain spacing and sound like warbling.
    private var prevTau: (Float, Float) = (200, 200)
    // Unpitched hops in a row while a note is being corrected (see dropoutHoldHops)
    private var unvoicedHops = 0
    // Note centre (see header): moving average over centerHistory, then a one-pole
    private var centerCount = 0             // 0 = restart on the next pitched hop
    private var centerPos = 0
    private var centerSum: Float = 0
    private var centerMidi: Float = 0
    private var awayHops = 0                // hops in a row far from the centre (a new note?)

    // Shifter
    private var period: Double = 300        // samples; last estimated (octave-guarded)
    private var correction: Float = 0       // cents, smoothed
    private var ratio: Double = 1
    private var dA: Double = 300, wA: Double = 600
    private var dB: Double = 0,   wB: Double = 600

    // PSOLA
    private var formantMode = true
    private var psolaPrimed = false
    private var nextMark: Double = 0        // output time of the next grain's centre
    private var lastCenter: Double = 0      // input time the previous grain was cut around
    private var lastHopPeriod: Double = 0   // period the last output hop was spaced by (0 = none yet)
    private var grainLatency: Double = 0    // samples, of the last grain laid down
    private var formantFactor: Double = 1   // input samples read per output sample within a grain

    // Bleed handling
    private var lastVoicedIndex = Int.min / 2
    private var shiftEnv: Double = 0        // 0 = Transpose/Formant off, 1 = fully on
    private var duckGain: Double = 1

    init() {
        ring.initialize(repeating: 0, count: Self.ringSize)
        frame.initialize(repeating: 0, count: Self.maxLag * 2 + 4)
        squares.initialize(repeating: 0, count: Self.maxLag * 2 + 4)
        corr.initialize(repeating: 0, count: Self.maxLag + 4)
        cmnd.initialize(repeating: 0, count: Self.maxLag + 4)
        for g in [gMark, gHalf] { g.initialize(repeating: 0, count: Self.maxGrains) }
        for g in [gCenter, gFrac, gPhi, gTwoCos, gCPrev, gCCurr] { g.initialize(repeating: 0, count: Self.maxGrains) }
        centerHistory.initialize(repeating: 0, count: Self.centerMaxLength)
    }

    deinit {
        ring.deallocate(); frame.deallocate(); squares.deallocate()
        corr.deallocate(); cmnd.deallocate()
        gMark.deallocate(); gHalf.deallocate(); gCenter.deallocate(); gFrac.deallocate()
        gPhi.deallocate(); gTwoCos.deallocate(); gCPrev.deallocate(); gCCurr.deallocate()
        centerHistory.deallocate()
    }

    // MARK: - Main thread API

    func setSampleRate(_ sr: Double) {
        guard sr > 0 else { return }
        sampleRate = sr
        period = sr / 250
        wA = 2 * period; wB = wA
        let defaultTau = Float(sr / 250)
        prevTau = (defaultTau, defaultTau)
        dA = period; dB = 0
        psolaPrimed = false
    }

    @MainActor func applyParams(_ p: PitchGuideParams) {
        scaleMaskBits.store(p.allowedPitchClassMask, ordering: .relaxed)
        retuneMsBits.store(p.retuneSpeed.bitPattern, ordering: .relaxed)
        toleranceBits.store(p.tolerance.bitPattern, ordering: .relaxed)
        amountBits.store((p.amount / 100).bitPattern, ordering: .relaxed)
        humanizeBits.store((p.humanize / 100).bitPattern, ordering: .relaxed)
        pickinessBits.store((p.pickiness / 100).bitPattern, ordering: .relaxed)
        gateDBBits.store(p.gateThreshold.bitPattern, ordering: .relaxed)
        minHzBits.store(p.voiceRange.minHz.bitPattern, ordering: .relaxed)
        maxHzBits.store(p.voiceRange.maxHz.bitPattern, ordering: .relaxed)
        formantsBits.store(p.preserveFormants, ordering: .relaxed)
        transposeBits.store(Float(p.transpose).bitPattern, ordering: .relaxed)
        formantBits.store(p.formantShift.bitPattern, ordering: .relaxed)
        onlySingingBits.store(p.shiftOnlyWhileSinging, ordering: .relaxed)
        duckDBBits.store(min(0, p.bleedDuck).bitPattern, ordering: .relaxed)
        wetMixBits.store(max(0, min(1, p.wetMix / 100)).bitPattern, ordering: .relaxed)
    }

    // MARK: - Render (audio thread only — no allocations, no runtime)

    func process(_ ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let ptr = UnsafeMutableAudioBufferListPointer(ioData)
        guard !ptr.isEmpty, let d0 = ptr[0].mData else { return }
        let io = d0.assumingMemoryBound(to: Float.self)
        // Hear both sides: a stereo-linked input is corrected as its mono mix. A mono input
        // has the same voice on both, so this is the voice exactly.
        let right = ptr.count > 1 ? ptr[1].mData?.assumingMemoryBound(to: Float.self) : nil
        let mask = Self.ringSize - 1

        let autoFormants = formantsBits.load(ordering: .relaxed)
        let formantSemis = Double(Float(bitPattern: formantBits.load(ordering: .relaxed)))
        let transposeCents = Double(Float(bitPattern: transposeBits.load(ordering: .relaxed))) * 100
        let clampedFormant = max(-12, min(12, formantSemis))
        // Grains are needed whenever formants are controlled; plain auto-off with no offset
        // uses the lower-latency taps (formants then follow the pitch, like tape)
        let formants = autoFormants || abs(formantSemis) > 0.01
        let onlyWhileSinging = onlySingingBits.load(ordering: .relaxed)
        let duckFloor = pow(10, Double(Float(bitPattern: duckDBBits.load(ordering: .relaxed))) / 20)
        let holdSamples = Int(sampleRate * 0.3)
        // Open fast so a phrase's first syllable isn't missed; close gently after the hold
        let openCoeff = 1 - exp(-1 / (sampleRate * 0.005))
        let shiftCloseCoeff = 1 - exp(-1 / (sampleRate * 0.06))
        let duckCloseCoeff = 1 - exp(-1 / (sampleRate * 0.15))
        if formants != formantMode {
            // Switching modes: start the new shifter clean (a brief glitch is expected)
            formantMode = formants
            psolaPrimed = false
            wA = 2 * period; wB = wA; dA = period; dB = 0
        }

        let wetFactor = Float(bitPattern: wetMixBits.load(ordering: .relaxed))
        let dryFactor = 1 - wetFactor

        for i in 0..<frameCount {
            let dry = right.map { 0.5 * (io[i] + $0[i]) } ?? io[i]
            ring[writeIndex & mask] = dry
            writeIndex += 1

            hopCounter += 1
            if hopCounter >= Self.hop {
                hopCounter = 0
                analyze()
            }

            // Bleed handling: is the singer singing (or within the hold after a phrase)?
            let singing = writeIndex - lastVoicedIndex < holdSamples
            let shiftTarget: Double = onlyWhileSinging ? (singing ? 1 : 0) : 1
            shiftEnv += (shiftTarget > shiftEnv ? openCoeff : shiftCloseCoeff) * (shiftTarget - shiftEnv)
            // Land exactly on "off" once closed, so the shifter can pass the voice through untouched
            if shiftTarget == 0 && shiftEnv < 1e-4 { shiftEnv = 0 }
            let duckTarget = singing ? 1 : duckFloor
            duckGain += (duckTarget > duckGain ? openCoeff : duckCloseCoeff) * (duckTarget - duckGain)

            // Glide toward the desired correction (Retune Speed)
            correction += smoothCoeff * (desiredCents - correction)
            // The glide back to zero never quite arrives; snap the last fraction of a cent so the
            // ratio is exactly 1 and the grains copy the input instead of resampling it
            if desiredCents == 0 && abs(correction) < 0.05 { correction = 0 }
            if (i & 15) == 0 {
                ratio = exp2((Double(correction) + transposeCents * shiftEnv) / 1200)
                // Auto on: formants stay put, then the knob moves them. Auto off: they follow
                // the pitch shift, then the knob moves them from there.
                let knob = exp2(clampedFormant * shiftEnv / 12)
                formantFactor = (autoFormants ? 1 : ratio) * knob
            }

            if formantMode {
                let t = writeIndex - 1
                if !psolaPrimed { primePSOLA(at: t) }
                startGrains(upTo: t)
                var y = renderGrains(at: t)
                if y.isNaN || y.isInfinite { y = 0 }
                let wet = y * Float(duckGain)
                if wetFactor < 0.999 {
                    // Blend the dry voice from the same moment the grains came from. Undelayed,
                    // it sits 8–17 ms ahead of the wet one and the two partly cancel (quieter).
                    let alignedDry = Float(readAbsolute(Double(t) - max(3, grainLatency)))
                    io[i] = wet * wetFactor + alignedDry * dryFactor
                } else {
                    io[i] = wet
                }
                continue
            }

            var r = ratio
            if desiredCents == 0 && abs(correction) < 0.1 && abs(transposeCents * shiftEnv) < 0.1 {
                // Idle: drift (≤ ~2 cents, inaudible) until one tap sits mid-span at full gain
                let leadIsA = gain(dA, wA) >= gain(dB, wB)
                let d = leadIsA ? dA : dB, w = leadIsA ? wA : wB
                r = 1 - max(-0.001, min(0.001, 0.004 * (w / 2 - d) / w))
            }

            // Both taps move at (1 - r) samples per sample: r > 1 shrinks the delay = higher pitch
            let step = 1 - r
            dA += step; dB += step
            // A tap that runs off its span is silent there; re-seat it one period from the other
            if dA < 0 || dA > wA { wA = 2 * period; dA = clampDelay(dA < 0 ? dB + period : dB - period, wA) }
            if dB < 0 || dB > wB { wB = 2 * period; dB = clampDelay(dB < 0 ? dA + period : dA - period, wB) }

            let gA = gain(dA, wA), gB = gain(dB, wB)
            let norm = 1 / max(1e-6, gA + gB)
            var y = Float((gA * read(dA) + gB * read(dB)) * norm * duckGain)
            if y.isNaN || y.isInfinite { y = 0 }
            if wetFactor < 0.999 {
                // Dry one period behind: where the lead tap sits when nothing is shifted, and
                // in step with the voice's cycle while it is, so the blend lines up (see above)
                let alignedDry = Float(read(period))
                io[i] = y * wetFactor + alignedDry * dryFactor
            } else {
                io[i] = y
            }
        }

        // Mono effect: every output channel gets the corrected signal
        for ch in 1..<max(1, ptr.count) {
            guard let d = ptr[ch].mData else { continue }
            d.assumingMemoryBound(to: Float.self).update(from: io, count: frameCount)
        }

        correctionBits.store(correction.bitPattern, ordering: .relaxed)
        singingFlag.store(writeIndex - lastVoicedIndex < holdSamples, ordering: .relaxed)
        let latencySamples = formantMode ? grainLatency : period
        latencyMsBits.store(Float(latencySamples / sampleRate * 1000).bitPattern, ordering: .relaxed)
    }

    // MARK: - PSOLA (formant-preserving) helpers

    private func primePSOLA(at t: Int) {
        grainCount = 0
        let h = Double(grainHalf())
        nextMark = Double(t) + h
        lastCenter = nextMark - Self.grainMargin - 0.6 * period
        grainLatency = nextMark - lastCenter
        lastHopPeriod = 0
        psolaPrimed = true
    }

    /// Samples kept between the newest input a grain reads and its output time: the 4-point
    /// read needs 2 ahead, plus room for the whole-sample rounding of an unshifted grain
    private static let grainMargin: Double = 3

    /// Grain half-length: one detected period, so each grain spans two periods.
    @inline(__always) private func grainHalf() -> Int {
        max(16, min(Self.maxLag, Int(period.rounded())))
    }

    /// Starts every grain whose span starts at or before output time `t`. A grain isn't laid
    /// down in one go: renderGrains works out each of its samples when that sample is due, so
    /// a grain only needs the input up to the moment it plays. Laying it down whole at its
    /// start needed its whole input span first, which held the voice back two extra periods.
    private func startGrains(upTo t: Int) {
        while true {
            let r = max(0.5, min(2, ratio))
            let phi = max(0.25, min(4, formantFactor))
            let hop = period / r
            // Grain must span at least 75% of the hop so there's always overlap.
            let h = max(16, min(Self.maxLag, Int(max(period / phi, 0.75 * hop).rounded())))
            let mark = Int(nextMark.rounded())
            guard mark - h <= t else { break }
            let hD = Double(h)
            // The grain's centre sits at nextMark, which is fractional; it's played from the
            // nearest whole sample `mark`. Read and window relative to the true centre, or every
            // grain lands up to half a sample off its neighbours and the overlaps comb-filter.
            let frac = Double(mark) - nextMark

            // Output sample mark + j reads input at center + (j + frac)·φ, which must already be
            // in when that sample plays. The tighter of the grain's two ends sets the limit.
            let limit = min(Double(mark) - hD - (-hD + frac) * phi,
                            Double(mark) + hD - (hD + frac) * phi) - Self.grainMargin

            // Cut the grain stepping from the last cut by whole periods so consecutive
            // grains line up in phase (PSOLA's fundamental phase-continuity invariant).
            // Step by the same period the previous output hop used: the detected period can
            // move between grains (vibrato), and stepping the cut by the new one while the
            // grain was laid down by the old one misaligns every overlap by the difference.
            let step = lastHopPeriod > 0 ? lastHopPeriod : period
            // Aim a little over half a period behind the latest readable cut, and keep
            // stepping one period at a time while the cut stays within that margin of the aim.
            // Without the margin and the hold, vibrato moving the grain size back and forth
            // flipped the cut between two neighbouring periods with no shift at all: a period
            // repeated or dropped every vibrato cycle.
            let slack = 0.6 * period
            let target = limit - slack
            var center = lastCenter + ((target - lastCenter) / step).rounded() * step
            if lastHopPeriod > 0 && abs(lastCenter + step - target) <= slack {
                center = lastCenter + step
            }
            while center > limit { center -= step }
            if center < target - 4 * period { center = target }   // lost sync (silence, new note)
            // No shift: keep the delay a whole number of samples, so each grain is an exact copy
            // of the input (no interpolation smearing the top end). Rounding to the nearest keeps
            // the delay steady while the detected period wobbles by a fraction of a sample (rounding
            // up crept a sample later grain by grain); the margin covers the half sample.
            if abs(r - 1) < 1e-9 && abs(phi - 1) < 1e-9 {
                center = nextMark - (nextMark - center).rounded()
            }
            lastCenter = center

            if grainCount < Self.maxGrains {
                let g = grainCount
                grainCount += 1
                gMark[g] = mark
                gHalf[g] = h
                gCenter[g] = center
                gFrac[g] = frac
                gPhi[g] = phi
                // Hann window by the Chebyshev recurrence cos(x + Δ) = 2cos(Δ)·cos(x) − cos(x − Δ),
                // Δ = π/h: one cos() per grain start instead of one per sample
                let delta = Double.pi / hD
                let j0 = Double(t - mark)
                gTwoCos[g] = 2 * cos(delta)
                gCPrev[g] = cos((j0 - 1 + frac) * delta)
                gCCurr[g] = cos((j0 + frac) * delta)
            }
            grainLatency = nextMark - center   // input-to-output delay of this grain's centre
            // Grain spacing sets the pitch; the read rate inside each grain sets the formants
            nextMark += hop
            lastHopPeriod = period
        }
    }

    /// The output at time `t`: every playing grain's windowed sample, normalised by the
    /// window sum. Grains past their end are dropped.
    @inline(__always) private func renderGrains(at t: Int) -> Float {
        var sum = 0.0, weight = 0.0
        var g = 0
        while g < grainCount {
            let j = t - gMark[g]
            let h = gHalf[g]
            if j > h {
                // Finished: move the last grain into its place
                grainCount -= 1
                if g < grainCount {
                    gMark[g] = gMark[grainCount]; gHalf[g] = gHalf[grainCount]
                    gCenter[g] = gCenter[grainCount]; gFrac[g] = gFrac[grainCount]
                    gPhi[g] = gPhi[grainCount]; gTwoCos[g] = gTwoCos[grainCount]
                    gCPrev[g] = gCPrev[grainCount]; gCCurr[g] = gCCurr[grainCount]
                }
                continue
            }
            let jj = Double(j) + gFrac[g]
            let c = gCCurr[g]
            if j >= -h {
                let w = abs(jj) >= Double(h) ? 0 : 0.5 + 0.5 * c
                let x = readAbsolute(gCenter[g] + jj * gPhi[g])
                sum += w * x
                weight += w
            }
            let next = gTwoCos[g] * c - gCPrev[g]
            gCPrev[g] = c
            gCCurr[g] = next
            g += 1
        }
        return Float(sum / max(weight, 0.25))
    }

    // MARK: - Shifter helpers

    /// Hann-shaped crossfade: silent at both ends of the span, full at the middle
    @inline(__always) private func gain(_ d: Double, _ w: Double) -> Double {
        let s = sin(Double.pi * max(0, min(1, d / w)))
        return s * s
    }

    @inline(__always) private func clampDelay(_ d: Double, _ w: Double) -> Double {
        max(0, min(w, d))
    }

    /// 4-point Hermite read `d` samples behind the newest sample (+2 so all 4 points exist)
    @inline(__always) private func read(_ d: Double) -> Double {
        readAbsolute(Double(writeIndex - 1) - (d + 2))
    }

    /// 4-point Hermite read at absolute input time `pos` (needs pos + 2 already written)
    @inline(__always) private func readAbsolute(_ pos: Double) -> Double {
        let mask = Self.ringSize - 1
        let i = Int(pos.rounded(.down))
        let t = Float(pos - Double(i))   // sub-sample offset; Float precision is sufficient
        let xm1 = ring[(i - 1) & mask]
        let x0  = ring[i & mask]
        let x1  = ring[(i + 1) & mask]
        let x2  = ring[(i + 2) & mask]
        let c1: Float = 0.5 * (x1 - xm1)
        let c2: Float = xm1 - 2.5 * x0 + 2 * x1 - 0.5 * x2
        let c3: Float = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1)
        return Double(((c3 * t + c2) * t + c1) * t + x0)
    }

    // MARK: - Detection + decision (once per hop)

    private func analyze() {
        let sr = Float(sampleRate)
        let minHz = max(50, Float(bitPattern: minHzBits.load(ordering: .relaxed)))
        let maxHz = max(minHz * 2, Float(bitPattern: maxHzBits.load(ordering: .relaxed)))
        let tauMax = min(Self.maxLag - 2, Int(sr / minHz))
        let tauMin = max(2, Int(sr / maxHz))
        let window = tauMax
        let total = window + tauMax + 2

        // Latest `total` samples, oldest first
        let mask = Self.ringSize - 1
        let start = writeIndex - total
        for k in 0..<total { frame[k] = ring[(start + k) & mask] }

        vDSP_vsq(frame, 1, squares, 1, vDSP_Length(total))
        var e0: Float = 0
        vDSP_sve(squares, 1, &e0, vDSP_Length(window))

        let levelDB = 10 * log10(max(e0 / Float(window), 1e-12))
        inputLevelBits.store(levelDB.bitPattern, ordering: .relaxed)
        let gateDB = Float(bitPattern: gateDBBits.load(ordering: .relaxed))
        let pickiness = Float(bitPattern: pickinessBits.load(ordering: .relaxed))
        let threshold = 0.25 - 0.15 * pickiness            // lenient 0.25 … strict 0.10
        let requiredHops = 2 + Int(pickiness * 5)          // ~10 ms … ~37 ms of steady pitch

        var foundTau = -1
        if levelDB > gateDB {
            // r(τ) = Σ x[p]·x[p+τ] for τ = 0…tauMax+1 — skipped below the gate to save CPU
            vDSP_conv(frame, 1, frame, 1, corr, 1, vDSP_Length(tauMax + 2), vDSP_Length(window))
            // YIN cumulative-mean-normalised difference
            var eTau = e0, running: Float = 0
            cmnd[0] = 1
            for tau in 1...tauMax + 1 {
                eTau += squares[tau + window - 1] - squares[tau - 1]
                let d = max(0, e0 + eTau - 2 * corr[tau])
                running += d
                cmnd[tau] = running > 0 ? d * Float(tau) / running : 1
            }
            var tau = tauMin
            while tau <= tauMax {
                if cmnd[tau] < threshold {
                    while tau + 1 <= tauMax && cmnd[tau + 1] < cmnd[tau] { tau += 1 }
                    foundTau = tau
                    break
                }
                tau += 1
            }
        }

        guard foundTau > 0 else {
            // A note being corrected rides through a few unpitched frames (a breath, a rough
            // patch, one bad analysis) instead of letting go and grabbing the note again,
            // which would dip the correction and come back: a wobble
            if targetNote >= 0 && unvoicedHops < Self.dropoutHoldHops {
                unvoicedHops += 1
                return
            }
            release()
            return
        }
        unvoicedHops = 0
        lastVoicedIndex = writeIndex   // in range, above the gate and clearly pitched

        // Parabolic interpolation for sub-sample period
        let a = cmnd[foundTau - 1], b = cmnd[foundTau], c = cmnd[foundTau + 1]
        let denom = a - 2 * b + c
        let shift = denom != 0 ? max(-0.5, min(0.5, 0.5 * (a - c) / denom)) : 0
        let tauExact = Float(foundTau) + shift

        // Use raw tau for pitch detection and note targeting — no lag.
        let hz = sr / tauExact
        let midi = 69 + 12 * log2(hz / 440)

        // 3-point running median on tau: eliminates single-hop YIN outliers from period
        // tracking without adding any lag to pitch detection or note targeting.
        var mt0 = prevTau.0, mt1 = prevTau.1, mt2 = tauExact
        if mt0 > mt1 { swap(&mt0, &mt1) }; if mt1 > mt2 { swap(&mt1, &mt2) }
        if mt0 > mt1 { swap(&mt0, &mt1) }
        let filteredTau = mt1
        prevTau = (prevTau.1, tauExact)

        let pitchStable = abs(midi - lastMidi) < 0.75
        let prevStableHops = stableHops
        stableHops = pitchStable ? stableHops + 1 : 1
        // Octave-continuity guard uses the median-filtered tau so octave-flip rejection
        // isn't confused by single-frame YIN outliers.
        let tauD = Double(filteredTau)
        var periodTarget = tauD
        if pitchStable && stableHops >= 2 {
            let r = filteredTau / Float(period)
            if r > 1.7 && r < 2.3 && filteredTau / 2 >= Float(tauMin) {
                periodTarget = tauD / 2      // sub-harmonic detected; prefer octave-up period
            } else if r > 0.43 && r < 0.57 && Int((tauD * 2).rounded()) <= tauMax {
                periodTarget = tauD * 2      // harmonic detected; prefer octave-down period
            } else if r > 1.2 || r < 0.83 {
                periodTarget = period        // >20% on stable pitch: hold (YIN glitch)
            }
        }
        if pitchStable {
            // 0.3 (vs old 0.35): median already removed outliers so less smoothing is needed,
            // but we still need fast tracking to keep PSOLA grain spacing in sync with the voice.
            period += (periodTarget - period) * 0.3
        } else if prevStableHops >= 3 {
            // Single noisy frame in a long stable phrase: smooth quickly instead of snapping
            // to avoid a sudden hop-spacing change that would click or warble.
            period += (tauD - period) * 0.6
        } else {
            period = tauD   // new phrase or genuine large pitch jump: snap to follow
        }
        lastMidi = midi
        detectedMidiBits.store(midi.bitPattern, ordering: .relaxed)
        let tolerance = Float(bitPattern: toleranceBits.load(ordering: .relaxed))
        // The pitch the note and the correction are judged on: the note's centre unless Locked
        let pitch = tolerance > 0 ? noteCenter(midi) : midi
        guard stableHops >= requiredHops else { return }

        // Nearest allowed note
        let allowed = scaleMaskBits.load(ordering: .relaxed) & 0xFFF
        let allowedMask = allowed == 0 ? 0xFFF : allowed
        var note = nearestNote(to: pitch, allowed: allowedMask)
        // Note hysteresis: stay on the current note until the voice is clearly nearer the new
        // one, so vibrato or drift around the halfway point doesn't flip the target back and
        // forth (each flip swings the correction by a whole step)
        if targetNote >= 0 && note != targetNote
            && allowedMask & (1 << UInt32(((targetNote % 12) + 12) % 12)) != 0 {
            let margin = (abs(pitch - Float(targetNote)) - abs(pitch - Float(note))) * 100
            let hysteresis = tolerance > 0 ? Self.centreHysteresisCents : Self.noteHysteresisCents
            if margin <= 2 * hysteresis { note = targetNote }
        }

        // Note-change debounce: a new candidate note must appear on 2 consecutive hops before
        // we commit. This stops the corrector from chasing alternate targets when the singer
        // sits between two notes, which would create a low-frequency warble in the output.
        if note == targetNote {
            pendingNote = -1; pendingNoteHops = 0
            noteHops += 1
            let e = targetNote >= 0 ? (Float(targetNote) - pitch) * 100 : 0
            if engaged {
                if abs(e) < tolerance * 0.5 { engaged = false }
            } else if abs(e) > tolerance {
                engaged = true
            }
        } else if note == pendingNote {
            pendingNoteHops += 1
            if pendingNoteHops >= 2 {
                targetNote = note; pendingNote = -1; pendingNoteHops = 0; noteHops = 0
                engaged = abs((Float(note) - pitch) * 100) > tolerance
            }
        } else {
            pendingNote = note; pendingNoteHops = 1
        }

        let amount = Float(bitPattern: amountBits.load(ordering: .relaxed))
        // errorCents is always relative to the committed targetNote, not the candidate.
        // This keeps the correction steady while the debounce counts hops on a new note.
        let errorCents = targetNote >= 0 ? (Float(targetNote) - pitch) * 100 : 0
        desiredCents = engaged ? errorCents * amount : 0
        targetMidiBits.store(Float(engaged && targetNote >= 0 ? targetNote : -1).bitPattern, ordering: .relaxed)

        // Retune Speed, slowed on held notes by Humanize (fast on short notes, looser on long ones)
        var retuneMs = Float(bitPattern: retuneMsBits.load(ordering: .relaxed))
        let heldSeconds = Float(noteHops * Self.hop) / sr
        if heldSeconds > 0.15 {
            retuneMs *= 1 + 3 * Float(bitPattern: humanizeBits.load(ordering: .relaxed))
        }
        // Retune Speed is the time to land (~95% of the way, three time constants), like Auto-Tune
        let timeConstantMs = retuneMs / 3
        // 2 ms minimum prevents a one-sample correction jump in "instant" mode, which causes
        // a step change in hop spacing that misaligns PSOLA grain centers → click.
        let clampedTC = max(2.0, timeConstantMs)
        smoothCoeff = 1 - exp(-1 / (sr * clampedTC / 1000))
    }

    /// Nothing sung (or not confidently): glide back to no correction
    private func release() {
        stableHops = 0
        lastMidi = -1
        engaged = false
        targetNote = -1
        pendingNote = -1
        pendingNoteHops = 0
        centerCount = 0
        desiredCents = 0
        smoothCoeff = 1 - exp(-1 / (Float(sampleRate) * 0.08))
        detectedMidiBits.store(Float(-1).bitPattern, ordering: .relaxed)
        targetMidiBits.store(Float(-1).bitPattern, ordering: .relaxed)
    }

    /// Feeds one pitched hop to the note centre and returns the pitch to judge the note on
    private func noteCenter(_ midi: Float) -> Float {
        let sr = Float(sampleRate)
        let length = max(1, min(Self.centerMaxLength,
                                Int((Self.centerAverageSeconds * sr / Float(Self.hop)).rounded())))
        var restart = centerCount != length
        if !restart && abs(midi - centerMidi) > Self.newNoteSemitones {
            awayHops += 1
            if awayHops >= Self.newNoteHops { restart = true }
        } else {
            awayHops = 0
        }
        if restart {
            for i in 0..<length { centerHistory[i] = midi }
            centerSum = midi * Float(length)
            centerCount = length
            centerPos = 0
            centerMidi = midi
            awayHops = 0
        } else {
            // Clamp what goes in, so an octave slip or the far side of wide vibrato only nudges
            // the centre, while a centre that started off (on a vibrato peak) still finds its way
            let fed = min(max(midi, centerMidi - Self.centerClampSemitones),
                          centerMidi + Self.centerClampSemitones)
            centerSum += fed - centerHistory[centerPos]
            centerHistory[centerPos] = fed
            centerPos = (centerPos + 1) % length
        }
        let a = 1 - exp(-2 * Float.pi * Self.centerSmoothHz * Float(Self.hop) / sr)
        centerMidi += a * (centerSum / Float(length) - centerMidi)
        // Mid note change: follow the voice itself until the new note settles
        return awayHops > 0 ? midi : centerMidi
    }

    private func nearestNote(to midi: Float, allowed: UInt32) -> Int {
        let base = Int(midi.rounded())
        var best = base, bestDist = Float.greatestFiniteMagnitude
        for offset in -6...6 {
            let n = base + offset
            guard allowed & (1 << UInt32(((n % 12) + 12) % 12)) != 0 else { continue }
            let dist = abs(Float(n) - midi)
            if dist < bestDist { best = n; bestDist = dist }
        }
        return best
    }
}
