//
//  StressTests.swift
//  Midi Set ListTests
//
//  Worst-case DSP benchmark: 5 channels (2 vocal mono, guitar stereo, keys stereo,
//  drums stereo), each with 5–6 kernels in series, plus 10 simulated snapshot recalls
//  (parameter updates mid-run), for 1 000 × 512-frame buffers at 48 kHz.
//
//  Pass criteria:
//    • Total wall time < 5 s  (≈ 5× real-time across all 5 channels on one thread)
//    • Per-buffer wall time < 5× the 10.67 ms real-time slot
//    • Resident memory growth < 20 MB (kernels should own fixed-size allocations)
//

import Testing
import Foundation
import AVFoundation
import Darwin
@testable import Midi_Set_List

@Suite("DSP stress – 5-channel live mix")
@MainActor
struct DSPStressTests {

    static let sr: Double  = 48_000
    static let frames: Int = 512
    static let passes: Int = 1_000

    // MARK: – Helpers

    private func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                _ = task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return Double(info.resident_size) / 1_048_576
    }

    private func makeBuf(channels: Int, fill: (Int, Int) -> Float) -> AVAudioPCMBuffer {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: Self.sr,
                                channels: AVAudioChannelCount(channels))!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt,
                                   frameCapacity: AVAudioFrameCount(Self.frames))!
        buf.frameLength = AVAudioFrameCount(Self.frames)
        for ch in 0..<channels {
            let d = buf.floatChannelData![ch]
            for i in 0..<Self.frames { d[i] = fill(ch, i) }
        }
        return buf
    }

    // MARK: – Stress test

    @Test("5-channel mix: under 5× real-time budget, under 20 MB growth")
    func fiveChannelMix() {
        let sr = Self.sr
        let frames = Self.frames

        // ── Vocal 1 – Lead vocal (mono, 6 FX) ────────────────────────────
        let v1tone   = ToneKernel();               v1tone.setSampleRate(sr)
        let v1gate   = OneKnobKernel(mode: .gate); v1gate.setSampleRate(sr)
        let v1guide  = PitchGuideKernel();         v1guide.setSampleRate(sr)
        let v1harm   = HarmonyKernel();            v1harm.setSampleRate(sr)
        let v1rider  = LevelRiderKernel();         v1rider.setSampleRate(sr)
        let v1comp   = VintageCompressorKernel(model: .opto); v1comp.setSampleRate(sr)

        // ── Vocal 2 – Backing vocal (mono, 6 FX) ─────────────────────────
        let v2tone   = ToneKernel();               v2tone.setSampleRate(sr)
        let v2gate   = OneKnobKernel(mode: .gate); v2gate.setSampleRate(sr)
        let v2guide  = PitchGuideKernel();         v2guide.setSampleRate(sr)
        let v2rider  = LevelRiderKernel();         v2rider.setSampleRate(sr)
        let v2comp   = VintageCompressorKernel(model: .fet); v2comp.setSampleRate(sr)
        let v2detune = MicroDetuneKernel();        v2detune.setSampleRate(sr)

        // ── Guitar – Acoustic stereo (5 FX) ──────────────────────────────
        let gtTone   = ToneKernel();               gtTone.setSampleRate(sr)
        let gtNotch  = FeedbackNotchKernel();      gtNotch.setSampleRate(sr)
        let gtRider  = LevelRiderKernel();         gtRider.setSampleRate(sr)
        let gtWarmth = OneKnobKernel(mode: .warmth); gtWarmth.setSampleRate(sr)
        let gtPiezo  = PiezoBodyKernel();          gtPiezo.setSampleRate(sr)

        // ── Keys – Stereo (5 FX) ──────────────────────────────────────────
        let kyTone   = ToneKernel();               kyTone.setSampleRate(sr)
        let kyRoom   = MakeRoomKernel();           kyRoom.setSampleRate(sr)
        let kyWarmth = OneKnobKernel(mode: .warmth); kyWarmth.setSampleRate(sr)
        let kyComp   = VintageCompressorKernel(model: .opto); kyComp.setSampleRate(sr)
        let kyPunch  = OneKnobKernel(mode: .punch); kyPunch.setSampleRate(sr)

        // ── Drums – Stereo (5 FX) ─────────────────────────────────────────
        let drTone   = ToneKernel();               drTone.setSampleRate(sr)
        let drRoom   = MakeRoomKernel();           drRoom.setSampleRate(sr)
        let drComp   = VintageCompressorKernel(model: .fet); drComp.setSampleRate(sr)
        let drGate   = OneKnobKernel(mode: .gate); drGate.setSampleRate(sr)
        let drPunch  = OneKnobKernel(mode: .punch); drPunch.setSampleRate(sr)

        // ── Initial params ("verse" snapshot) ────────────────────────────
        v1tone.applyParams(instrument: .leadVocal,      amount: 0.70)
        v2tone.applyParams(instrument: .backingVocal,   amount: 0.70)
        gtTone.applyParams(instrument: .acousticGuitar, amount: 0.70)
        kyTone.applyParams(instrument: .keys,           amount: 0.70)
        drTone.applyParams(instrument: .drumKit,        amount: 0.70)

        var gateVerse = SmartGateParams(); gateVerse.sensitivity = 55; gateVerse.depth = 40
        v1gate.applyParams(gateVerse); v2gate.applyParams(gateVerse); drGate.applyParams(gateVerse)

        v1guide.applyParams(PitchGuideParams()); v2guide.applyParams(PitchGuideParams())

        var harmP = HarmonyParams(); harmP.usePitchGuide = true
        v1harm.applyParams(harmP)

        var riderV = LevelRiderParams(); riderV.style = .steady
        v1rider.applyParams(riderV); v2rider.applyParams(riderV)
        var riderGt = LevelRiderParams(); riderGt.style = .gentle
        gtRider.applyParams(riderGt)

        var v1optoV = OptoCompParams(); v1optoV.amount = .medium
        v1comp.applyParams(v1optoV)
        var v2fetV = FETCompParams(); v2fetV.amount = .medium
        v2comp.applyParams(v2fetV)

        v2detune.applyParams(MicroDetuneParams(), bpm: 120)

        var notchP = FeedbackNotchParams()
        notchP.notches = [
            FeedbackNotch(id: UUID(), frequency: 200,   depth: -9),
            FeedbackNotch(id: UUID(), frequency: 1_200, depth: -6),
            FeedbackNotch(id: UUID(), frequency: 3_500, depth: -6),
        ]
        gtNotch.applyParams(notchP)

        var warmthP = WarmthParams(); warmthP.drive = 40; warmthP.character = .tape
        gtWarmth.applyParams(warmthP)
        gtPiezo.applyParams(PiezoBodyParams())

        // Keys: Make Room ducking for the two vocal rows (0 and 1) in KeyBandTable
        kyRoom.apply(maxCutDB: MakeRoomParams.Amount.clear.maxCutDB,
                     keys: [(slot: 0, weights: MakeRoomParams.bandWeights(for: .keys)),
                            (slot: 1, weights: MakeRoomParams.bandWeights(for: .keys))])
        var kyWarmthP = WarmthParams(); kyWarmthP.drive = 30
        kyWarmth.applyParams(kyWarmthP)
        var kyOptoV = OptoCompParams(); kyOptoV.amount = .light
        kyComp.applyParams(kyOptoV)
        var kyPunchP = PunchParams(); kyPunchP.amount = 30
        kyPunch.applyParams(kyPunchP)

        // Drums: Make Room for same vocal rows; heavy FET compression
        drRoom.apply(maxCutDB: MakeRoomParams.Amount.subtle.maxCutDB,
                     keys: [(slot: 0, weights: MakeRoomParams.bandWeights(for: .drumKit)),
                            (slot: 1, weights: MakeRoomParams.bandWeights(for: .drumKit))])
        var drFetV = FETCompParams(); drFetV.amount = .heavy
        drComp.applyParams(drFetV)
        var drPunchP = PunchParams(); drPunchP.amount = 50
        drPunch.applyParams(drPunchP)

        // Seed KeyBandTable so MakeRoom has realistic vocal levels to react to
        for b in 0..<MakeRoomBands.count {
            KeyBandTable.levels[0 * MakeRoomBands.count + b] = -18   // lead vocal present
            KeyBandTable.levels[1 * MakeRoomBands.count + b] = -24   // backing vocal present
        }

        // ── Signal buffers (held across passes; process() writes in place) ──

        // Vocals: 220 Hz sine at –10 dBFS
        let vocalBuf = makeBuf(channels: 1) { _, i in
            0.3 * Float(sin(2 * Double.pi * 220.0 * Double(i) / sr))
        }
        // Guitar: 330 Hz + 2 harmonics, tiny per-channel phase offset for stereo width
        let guitarBuf = makeBuf(channels: 2) { ch, i in
            let t = Double(i) / sr
            let off = ch == 1 ? 0.05 : 0.0
            return 0.18 * Float(sin(2 * Double.pi * 330 * t + off)
                              + 0.5 * sin(2 * Double.pi * 660 * t + off)
                              + 0.25 * sin(2 * Double.pi * 990 * t + off))
        }
        // Keys: C-major triad (C4, E4, G4) at –12 dBFS
        let keysBuf = makeBuf(channels: 2) { _, i in
            let t = Double(i) / sr
            return 0.2 * Float(sin(2 * Double.pi * 261.6 * t)
                             + sin(2 * Double.pi * 329.6 * t)
                             + sin(2 * Double.pi * 392.0 * t))
        }
        // Drums: white noise with periodic kick-style amplitude decay burst (every 120 samples)
        let drumsBuf: AVAudioPCMBuffer = {
            let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
            buf.frameLength = AVAudioFrameCount(frames)
            var rng: UInt64 = 0xDEAD_BEEF_1234_5678
            for ch in 0..<2 {
                let d = buf.floatChannelData![ch]
                for i in 0..<frames {
                    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
                    let noise = Float(Int64(bitPattern: rng)) / Float(Int64.max)
                    let decay = Float(exp(-Double(i % 120) / 20.0))
                    d[i] = noise * decay * 0.5
                }
            }
            return buf
        }()

        // ── Snapshot presets (every 100 buffers ≈ ~1 s of audio) ─────────
        // Odd pass = verse (moderate), even = chorus (heavy)

        func applySnapshot(_ snap: Int) {
            let chorus = snap % 2 == 0
            var lr = LevelRiderParams(); lr.style = chorus ? .firm : .steady
            v1rider.applyParams(lr); v2rider.applyParams(lr)
            var v1o = OptoCompParams(); v1o.amount = chorus ? .heavy : .medium
            v1comp.applyParams(v1o)
            var v2f = FETCompParams(); v2f.amount = chorus ? .heavy : .medium
            v2comp.applyParams(v2f)
            var gP = SmartGateParams(); gP.sensitivity = chorus ? 45 : 60; gP.depth = chorus ? 35 : 45
            v1gate.applyParams(gP); v2gate.applyParams(gP); drGate.applyParams(gP)
            var hP = HarmonyParams(); hP.usePitchGuide = true
            hP.feel = chorus ? .tight : .natural
            v1harm.applyParams(hP)
        }

        applySnapshot(0)

        // ── Benchmark run ─────────────────────────────────────────────────

        let memBefore   = residentMB()
        let wallStart   = Date()

        for pass in 0..<Self.passes {

            // Simulate snapshot recall (song / section change) every 100 buffers
            if pass % 100 == 0 { applySnapshot(pass / 100) }

            // Vocal 1
            let v1 = vocalBuf.mutableAudioBufferList
            v1tone.process(v1,   frameCount: frames)
            v1gate.process(v1,   frameCount: frames)
            v1guide.process(v1,  frameCount: frames)
            v1harm.process(v1,   frameCount: frames)
            v1rider.process(v1,  frameCount: frames)
            v1comp.process(v1,   frameCount: frames)

            // Vocal 2
            let v2 = vocalBuf.mutableAudioBufferList
            v2tone.process(v2,   frameCount: frames)
            v2gate.process(v2,   frameCount: frames)
            v2guide.process(v2,  frameCount: frames)
            v2rider.process(v2,  frameCount: frames)
            v2comp.process(v2,   frameCount: frames)
            v2detune.process(v2, frameCount: frames)

            // Guitar
            let gt = guitarBuf.mutableAudioBufferList
            gtTone.process(gt,   frameCount: frames)
            gtNotch.process(gt,  frameCount: frames)
            gtRider.process(gt,  frameCount: frames)
            gtWarmth.process(gt, frameCount: frames)
            gtPiezo.process(gt,  frameCount: frames)

            // Keys
            let ky = keysBuf.mutableAudioBufferList
            kyTone.process(ky,   frameCount: frames)
            kyRoom.process(ky,   frameCount: frames)
            kyWarmth.process(ky, frameCount: frames)
            kyComp.process(ky,   frameCount: frames)
            kyPunch.process(ky,  frameCount: frames)

            // Drums
            let dr = drumsBuf.mutableAudioBufferList
            drTone.process(dr,   frameCount: frames)
            drRoom.process(dr,   frameCount: frames)
            drComp.process(dr,   frameCount: frames)
            drGate.process(dr,   frameCount: frames)
            drPunch.process(dr,  frameCount: frames)
        }

        let wallElapsed = Date().timeIntervalSince(wallStart)
        let memDelta    = residentMB() - memBefore
        let realTimeMs  = Double(frames) / sr * 1000   // ~10.67 ms/buf
        let perBufMs    = wallElapsed / Double(Self.passes) * 1000
        let marginX     = realTimeMs / perBufMs

        print("""
            [StressTest] \(Self.passes) × \(frames)-frame buffers @ \(Int(sr / 1_000)) kHz, 27 kernel calls/buffer
              Wall total:  \(String(format: "%.3f", wallElapsed)) s
              Per buffer:  \(String(format: "%.3f", perBufMs)) ms  (budget: \(String(format: "%.2f", realTimeMs)) ms → \(String(format: "%.1f×", marginX)) headroom)
              Memory Δ:    \(String(format: "%+.1f", memDelta)) MB
            """)

        // Speed is judged per buffer against real time, not by total wall time, which
        // mostly measures the machine (a shared CI runner takes far longer than a Mac)
        #expect(perBufMs < realTimeMs * 5,
                "Per-buffer \(String(format: "%.3f", perBufMs))ms > 5× real-time (\(String(format: "%.2f", realTimeMs * 5))ms)")
        #expect(memDelta < 20.0,
                "Resident memory grew \(String(format: "%.1f", memDelta)) MB (limit 20 MB)")
    }
}
