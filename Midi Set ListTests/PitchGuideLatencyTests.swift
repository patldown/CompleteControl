//
//  PitchGuideLatencyTests.swift
//  Midi Set ListTests
//
//  Pitch Guide's formant mode plays each grain sample by sample as it's due, so the voice is
//  held back under about one pitch cycle (it was two and a half to three), and a shifted
//  voice still lands on the right pitch at the same level.
//

import Testing
import Foundation
import AVFoundation
import Synchronization
@testable import Midi_Set_List

@Suite("Pitch Guide latency")
@MainActor
struct PitchGuideLatencyTests {

    static let sr = 48_000.0
    static let block = 256

    private func tone(seconds: Double, hz: Double) -> [Float] {
        let n = Int(Self.sr * seconds)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            phase += 2 * .pi * hz / Self.sr
            var s = 0.0
            for h in 1...10 { s += cos(Double(h) * phase) / Double(h) }
            out[i] = Float(0.1 * s)
        }
        return out
    }

    /// Renders through the kernel; returns the output and the latency it reported (ms) at the end
    private func render(_ input: [Float], params: PitchGuideParams) throws -> ([Float], Float) {
        let k = PitchGuideKernel()
        k.setSampleRate(Self.sr)
        k.applyParams(params)
        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sr, channels: 1))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.block)))
        var output = [Float](repeating: 0, count: input.count)
        var start = 0
        var latency: Float = 0
        while start < input.count {
            let count = min(Self.block, input.count - start)
            buf.frameLength = AVAudioFrameCount(count)
            let d = buf.floatChannelData![0]
            for i in 0..<count { d[i] = input[start + i] }
            k.process(buf.mutableAudioBufferList, frameCount: count)
            for i in 0..<count { output[start + i] = d[i] }
            start += count
            latency = Float(bitPattern: k.latencyMsBits.load(ordering: .relaxed))
        }
        return (output, latency)
    }

    /// Fundamental of `x` over `range`, by the strongest autocorrelation lag between 60 and 600 Hz
    private func pitch(_ x: [Float], _ range: Range<Int>) -> Double {
        var best = 0, bestScore = -Double.infinity
        for lag in Int(Self.sr / 600)...Int(Self.sr / 60) {
            var s = 0.0
            for i in range.lowerBound..<(range.upperBound - lag) { s += Double(x[i]) * Double(x[i + lag]) }
            s /= Double(range.count - lag)
            if s > bestScore * 1.0001 { bestScore = s; best = lag }   // first of near-equal peaks: the period
        }
        return Self.sr / Double(best)
    }

    private func rmsDB(_ x: [Float], _ range: Range<Int>) -> Double {
        var sum = 0.0
        for i in range { sum += Double(x[i]) * Double(x[i]) }
        return 10 * log10(max(1e-20, sum / Double(range.count)))
    }

    private var base: PitchGuideParams {
        var p = PitchGuideParams()
        p.songKeyDrive = false
        p.tuneSpeed = .off
        p.preserveFormants = true
        p.shiftOnlyWhileSinging = false
        return p
    }

    @Test(arguments: [120.0, 220.0])
    func unshiftedVoiceIsHeldBackUnderACycle(hz: Double) throws {
        let (_, latencyMs) = try render(tone(seconds: 1.5, hz: hz), params: base)
        let cycleMs = Float(1000 / hz)
        // It was 2.5–3 cycles before grains played sample by sample
        #expect(latencyMs > 0 && latencyMs < 1.2 * cycleMs,
                "latency \(latencyMs) ms, one cycle is \(cycleMs) ms")
    }

    @Test(arguments: [3, -3, 7])
    func shiftedVoiceLandsOnPitchAtTheSameLevel(semitones: Int) throws {
        var p = base
        p.transpose = semitones
        let input = tone(seconds: 2, hz: 220)
        let (output, latencyMs) = try render(input, params: p)
        let range = 48_000..<(48_000 + 8_192)
        let expected = 220 * pow(2, Double(semitones) / 12)
        let heard = pitch(output, range)
        #expect(abs(heard / expected - 1) < 0.02, "heard \(heard) Hz, expected \(expected) Hz")
        let change = rmsDB(output, range) - rmsDB(input, range)
        #expect(abs(change) < 1.5, "level changed \(change) dB")
        // Shifting needs up to one more cycle now and then, never the old two and a half
        #expect(latencyMs < Float(2.2 * 1000 / 220), "latency \(latencyMs) ms")
    }
}
