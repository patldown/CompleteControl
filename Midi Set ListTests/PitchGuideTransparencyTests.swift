//
//  PitchGuideTransparencyTests.swift
//  Midi Set ListTests
//
//  Pitch Guide's kernel run offline on synthetic voices: with nothing to correct the voice
//  should come through as a clean delay, wide vibrato between two notes shouldn't flip the
//  correction target back and forth, and the natural settings should tune the note's centre
//  while leaving vibrato alone.
//

import Testing
import Foundation
import AVFoundation
import Synchronization
@testable import Midi_Set_List

@Suite("Pitch Guide transparency")
@MainActor
struct PitchGuideTransparencyTests {

    static let sr = 48_000.0
    static let block = 256

    /// A 10-harmonic tone (cosine phase, so pulse-like, like a voice), optionally with vibrato
    private func tone(seconds: Double, hz: Double, vibratoCents: Double = 0,
                      vibratoHz: Double = 5.5, offsetCents: Double = 0) -> [Float] {
        let n = Int(Self.sr * seconds)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / Self.sr
            let f = hz * pow(2, (offsetCents + vibratoCents * sin(2 * .pi * vibratoHz * t)) / 1200)
            phase += 2 * .pi * f / Self.sr
            var s = 0.0
            for h in 1...10 { s += cos(Double(h) * phase) / Double(h) }
            out[i] = Float(0.1 * s)
        }
        return out
    }

    /// Runs `input` through the kernel in small blocks, like the audio thread does.
    /// `meter` is called after each block.
    private func render(_ input: [Float], params: PitchGuideParams,
                        meter: ((PitchGuideKernel, Int) -> Void)? = nil) throws -> [Float] {
        let k = PitchGuideKernel()
        k.setSampleRate(Self.sr)
        k.applyParams(params)
        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sr, channels: 1))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.block)))
        var output = [Float](repeating: 0, count: input.count)
        var start = 0
        while start < input.count {
            let count = min(Self.block, input.count - start)
            buf.frameLength = AVAudioFrameCount(count)
            let d = buf.floatChannelData![0]
            for i in 0..<count { d[i] = input[start + i] }
            k.process(buf.mutableAudioBufferList, frameCount: count)
            for i in 0..<count { output[start + i] = d[i] }
            start += count
            meter?(k, start)
        }
        return output
    }

    /// How many 100 ms stretches (after the first half second) match the input exactly at
    /// some whole-sample delay, out of how many
    private func exactStretches(input: [Float], output: [Float],
                                from start: Int = 24_000) -> (exact: Int, total: Int) {
        let seg = 4_800
        var exact = 0, total = 0
        var s = start
        while s + seg <= input.count {
            var best = Float.greatestFiniteMagnitude
            for lag in 0..<1_500 {
                var worst: Float = 0
                for i in s..<(s + seg) {
                    worst = max(worst, abs(output[i] - input[i - lag]))
                    if worst >= best { break }
                }
                best = min(best, worst)
            }
            total += 1
            if best < 1e-4 { exact += 1 }
            s += seg
        }
        return (exact, total)
    }

    private var noCorrection: PitchGuideParams {
        var p = PitchGuideParams()
        p.songKeyDrive = false
        p.tuneSpeed = .off
        return p
    }

    @Test func steadyNotePassesThroughUntouchedWhenOff() throws {
        let input = tone(seconds: 2, hz: 220)
        let output = try render(input, params: noCorrection)
        let r = exactStretches(input: input, output: output)
        #expect(r.exact == r.total, "\(r.exact) of \(r.total) stretches came through exactly")
    }

    @Test func vibratoPassesThroughUntouchedWhenOff() throws {
        // The detected period moves with the vibrato; the grains must still copy the input
        let input = tone(seconds: 2, hz: 220, vibratoCents: 35)
        let output = try render(input, params: noCorrection)
        let r = exactStretches(input: input, output: output)
        #expect(r.exact == r.total, "\(r.exact) of \(r.total) stretches came through exactly")
    }

    @Test func wideVibratoKeepsOneTarget() throws {
        // ±65 cents around A3, chromatic, Hard: the voice crosses the halfway point to G♯ and
        // A♯ every cycle but never gets clearly nearer either, so the target should stay on A
        var p = PitchGuideParams()
        p.songKeyDrive = false
        p.scale = .chromatic
        p.tuneSpeed = .hard
        p.tuneFlex = .locked
        p.tuneAmount = .allTheWay
        let input = tone(seconds: 2, hz: 220, vibratoCents: 65)
        var targets = Set<Int>()
        _ = try render(input, params: p) { k, rendered in
            guard rendered > 24_000 else { return }
            let t = Float(bitPattern: k.targetMidiBits.load(ordering: .relaxed))
            if t >= 0 { targets.insert(Int(t)) }
        }
        #expect(targets == [57], "targets seen: \(targets.sorted())")
    }

    @Test func naturalSettingLeavesInTuneVibratoAlone() throws {
        // Natural – Loose, A Little, Mostly (the defaults) on an in-tune note with ±35-cent
        // vibrato: the vibrato swings past the 10-cent tolerance every cycle, but the note's
        // centre is in tune, so after the first moments nothing should be corrected at all
        var p = PitchGuideParams()
        p.songKeyDrive = false
        let input = tone(seconds: 2, hz: 220, vibratoCents: 35)
        let output = try render(input, params: p)
        let r = exactStretches(input: input, output: output, from: 48_000)
        #expect(r.exact == r.total, "\(r.exact) of \(r.total) stretches came through exactly")
    }

    @Test func naturalSettingTunesTheCentreNotTheVibrato() throws {
        // 20 cents sharp with ±25-cent vibrato, Natural – Tight, A Little, All the Way: the
        // correction should sit near −20 cents and stay there, not swing with the vibrato
        var p = PitchGuideParams()
        p.songKeyDrive = false
        p.tuneSpeed = .naturalTight
        p.tuneFlex = .aLittle
        p.tuneAmount = .allTheWay
        let input = tone(seconds: 2, hz: 220, vibratoCents: 25, offsetCents: 20)
        var lowest = Float.greatestFiniteMagnitude, highest = -Float.greatestFiniteMagnitude
        _ = try render(input, params: p) { k, rendered in
            guard rendered > 48_000 else { return }
            let c = Float(bitPattern: k.correctionBits.load(ordering: .relaxed))
            lowest = min(lowest, c)
            highest = max(highest, c)
        }
        #expect(lowest > -25 && highest < -15, "correction ranged \(lowest) … \(highest) cents")
    }
}
