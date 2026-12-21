//
//  KaraokeFixesTests.swift
//  Midi Set ListTests
//
//  The four fixes before karaoke night: Pitch Guide keeps its level below 100% Wet Mix,
//  moves to a new note sung a little flat, allows every note when following the song key
//  with no song loaded, and Smart Gate keeps a soft line open right after a loud one.
//

import Testing
import Foundation
import AVFoundation
import Synchronization
@testable import Midi_Set_List

@Suite("Karaoke fixes")
@MainActor
struct KaraokeFixesTests {

    static let sr = 48_000.0
    static let block = 256

    /// A 10-harmonic tone, like a voice; `cents(t)` bends it from `hz`, with continuous phase
    private func tone(seconds: Double, hz: Double, level: Float = 0.1,
                      cents: (Double) -> Double = { _ in 0 }) -> [Float] {
        let n = Int(Self.sr * seconds)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / Self.sr
            phase += 2 * .pi * hz * pow(2, cents(t) / 1200) / Self.sr
            var s = 0.0
            for h in 1...10 { s += cos(Double(h) * phase) / Double(h) }
            out[i] = level * Float(s)
        }
        return out
    }

    private func renderPitchGuide(_ input: [Float], params: PitchGuideParams,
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

    private func rmsDB(_ x: [Float], _ range: Range<Int>) -> Double {
        var sum = 0.0
        for i in range { sum += Double(x[i]) * Double(x[i]) }
        return 10 * log10(max(1e-20, sum / Double(range.count)))
    }

    // MARK: Pitch Guide

    @Test(arguments: [true, false])
    func halfWetMixKeepsTheLevel(preserveFormants: Bool) throws {
        // Nothing to correct, Wet Mix 50%: the blend of wet and dry should be as loud as the
        // voice. Before the fix the dry voice was blended 8–17 ms early and partly cancelled.
        var p = PitchGuideParams()
        p.songKeyDrive = false
        p.tuneSpeed = .off
        p.preserveFormants = preserveFormants
        p.wetMix = 50
        let input = tone(seconds: 2, hz: 196, cents: { 30 * sin(2 * .pi * 5 * $0) })
        let output = try renderPitchGuide(input, params: p)
        let range = 24_000..<input.count
        let change = rmsDB(output, range) - rmsDB(input, range)
        #expect(abs(change) < 0.5, "level changed \(change) dB")
    }

    @Test func aNewNoteSungAlittleFlatIsTheNewNote() throws {
        // A3 for a second, then up to A♯3 sung 30 cents flat (defaults, chromatic). The new
        // note is clearly nearer A♯3; before the fix the target stayed on A3 and the voice
        // was pulled 70 cents the wrong way.
        var p = PitchGuideParams()
        p.songKeyDrive = false
        p.scale = .chromatic
        let input = tone(seconds: 2.5, hz: 220, cents: { $0 < 1 ? 0 : 70 })
        var lateTargets = Set<Int>()
        _ = try renderPitchGuide(input, params: p) { k, rendered in
            guard rendered > 84_000 else { return }   // from 1.75 s
            let t = Float(bitPattern: k.targetMidiBits.load(ordering: .relaxed))
            if t >= 0 { lateTargets.insert(Int(t)) }
        }
        #expect(lateTargets == [58], "targets seen: \(lateTargets.sorted())")
    }

    @Test func followingTheSongKeyWithNoSongAllowsEveryNote() {
        var p = PitchGuideParams()
        p.key = 7
        p.scale = .major
        p.songKeyDrive = true
        let none = p.resolved(songKey: nil)
        #expect(none.scale == .chromatic)
        #expect(none.allowedPitchClassMask == 0xFFF)

        let d = p.resolved(songKey: MusicalKey(root: "D", scale: .minor))
        #expect(d.key == 2)
        #expect(d.scale == .naturalMinor)

        // Not following: the slot's own key stays
        p.songKeyDrive = false
        #expect(p.resolved(songKey: nil).scale == .major)
        #expect(p.resolved(songKey: nil).key == 7)
    }

    // MARK: Smart Gate

    @Test func smartGateKeepsASoftLineAfterALoudOne() throws {
        // Bleed at −30 dBFS, a loud line at −12, half a second of bleed, then a soft line at
        // −24, at the default Sensitivity 50 and Depth 40. Before the fix the threshold still
        // sat near the loud line and the whole soft line was turned down 40 dB.
        let k = OneKnobKernel(mode: .gate)
        k.setSampleRate(Self.sr)
        k.applyParams(SmartGateParams())
        let seconds = 1 + 3 + 0.5 + 3 + 1.5
        let n = Int(Self.sr * seconds)
        var seed: UInt32 = 12_345
        func noise() -> Float {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return Float(seed) / Float(UInt32.max) * 2 - 1
        }
        let bleedAmp = Float(pow(10, -30.0 / 20) * sqrt(3.0))     // uniform noise at −30 dBFS
        var input = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / Self.sr
            var voice = 0.0
            let syllables = 0.6 + 0.4 * sin(2 * .pi * 4 * t)
            if t >= 1 && t < 4 { voice = pow(10, -12.0 / 20) }
            if t >= 4.5 && t < 7.5 { voice = pow(10, -24.0 / 20) }
            input[i] = noise() * bleedAmp
                + Float(voice * sqrt(2) / 0.663 * syllables * sin(2 * .pi * 220 * t))
        }

        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sr, channels: 2))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.block)))
        var output = [Float](repeating: 0, count: n)
        var start = 0
        while start < n {
            let count = min(Self.block, n - start)
            buf.frameLength = AVAudioFrameCount(count)
            for ch in 0..<2 {
                let d = buf.floatChannelData![ch]
                for i in 0..<count { d[i] = input[start + i] }
            }
            k.process(buf.mutableAudioBufferList, frameCount: count)
            let d = buf.floatChannelData![0]
            for i in 0..<count { output[start + i] = d[i] }
            start += count
        }

        let soft = Int(4.8 * Self.sr)..<Int(7.5 * Self.sr)
        let after = Int(8.2 * Self.sr)..<n
        let softChange = rmsDB(output, soft) - rmsDB(input, soft)
        let gapChange = rmsDB(output, after) - rmsDB(input, after)
        #expect(softChange > -3, "soft line turned down \(softChange) dB")
        #expect(gapChange < -20, "bleed after the line only turned down \(gapChange) dB")
    }
}
