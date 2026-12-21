//
//  MonoStereoTests.swift
//  Midi Set ListTests
//
//  Mono and stereo across the chain: effects that work in mono hear both sides, wide
//  effects keep their level on a mono output, and a mono-only plugin's fold-and-spread
//  keeps the voice at its level.
//

import Testing
import Foundation
import AVFoundation
import Synchronization
@testable import Midi_Set_List

@Suite("Mono and stereo")
@MainActor
struct MonoStereoTests {

    static let sr = 48_000.0
    static let block = 256

    /// Runs a stereo signal through `process` in blocks; returns (left, right)
    private func renderStereo(left: [Float], right: [Float],
                              _ process: (UnsafeMutablePointer<AudioBufferList>, Int) -> Void) throws -> ([Float], [Float]) {
        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sr, channels: 2))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.block)))
        var outL = [Float](repeating: 0, count: left.count), outR = outL
        var start = 0
        while start < left.count {
            let count = min(Self.block, left.count - start)
            buf.frameLength = AVAudioFrameCount(count)
            let l = buf.floatChannelData![0], r = buf.floatChannelData![1]
            for i in 0..<count { l[i] = left[start + i]; r[i] = right[start + i] }
            process(buf.mutableAudioBufferList, count)
            for i in 0..<count { outL[start + i] = l[i]; outR[start + i] = r[i] }
            start += count
        }
        return (outL, outR)
    }

    private func tone(seconds: Double, hz: Double, level: Float = 0.1) -> [Float] {
        let n = Int(Self.sr * seconds)
        var out = [Float](repeating: 0, count: n)
        var phase = 0.0
        for i in 0..<n {
            phase += 2 * .pi * hz / Self.sr
            var s = 0.0
            for h in 1...10 { s += cos(Double(h) * phase) / Double(h) }
            out[i] = level * Float(s)
        }
        return out
    }

    private func rmsDB(_ x: [Float], _ range: Range<Int>) -> Double {
        var sum = 0.0
        for i in range { sum += Double(x[i]) * Double(x[i]) }
        return 10 * log10(max(1e-20, sum / Double(range.count)))
    }

    /// What a mono output plays: (L + R) / 2
    private func fold(_ l: [Float], _ r: [Float]) -> [Float] { zip(l, r).map { 0.5 * ($0 + $1) } }

    @Test func pitchGuideHearsAVoiceOnTheRightOnly() throws {
        // Stereo-linked input with the mic on the right: Pitch Guide used to read only the
        // left (silence) and send that to both sides
        let k = PitchGuideKernel()
        k.setSampleRate(Self.sr)
        var p = PitchGuideParams()
        p.songKeyDrive = false
        p.tuneSpeed = .off
        k.applyParams(p)
        let voice = tone(seconds: 1.5, hz: 220)
        let silence = [Float](repeating: 0, count: voice.count)
        let (l, r) = try renderStereo(left: silence, right: voice) { k.process($0, frameCount: $1) }
        let range = 24_000..<voice.count
        // Its mono mix is the voice at half level, on both sides
        #expect(abs(rmsDB(l, range) - (rmsDB(voice, range) - 6.02)) < 1, "left \(rmsDB(l, range)) dB")
        #expect(abs(rmsDB(r, range) - rmsDB(l, range)) < 0.01)
    }

    @Test func levelRiderRidesAVoiceOnTheRightOnly() throws {
        let k = LevelRiderKernel()
        k.setSampleRate(Self.sr)
        k.applyParams(LevelRiderParams())   // Steady: target −18 dBFS
        let loud = tone(seconds: 1, hz: 220, level: 0.4)
        let silence = [Float](repeating: 0, count: loud.count)
        _ = try renderStereo(left: silence, right: loud) { k.process($0, frameCount: $1) }
        // A voice well over the target on the right gets turned down (it read only the left)
        #expect(Float(bitPattern: k.gainReductionBits.load(ordering: .relaxed)) < -3)
    }

    @Test func reverbTailKeepsItsLevelOnAMonoOutput() throws {
        var p = ReverbParams()
        p.mix = 100
        let burst = tone(seconds: 0.3, hz: 220) + [Float](repeating: 0, count: Int(Self.sr * 1.2))
        func tail(mono: Bool) throws -> Double {
            let k = ReverbKernel()
            k.setSampleRate(Self.sr)
            k.applyParams(p)
            k.monoOutput.store(mono, ordering: .relaxed)
            let (l, r) = try renderStereo(left: burst, right: burst) { k.process($0, frameCount: $1) }
            return rmsDB(fold(l, r), Int(Self.sr * 0.4)..<Int(Self.sr * 1.2))
        }
        let stereoFolded = try tail(mono: false)
        let monoMode = try tail(mono: true)
        // Folded by the output, the stereo tail loses up to 3 dB (its two sides differ);
        // mono mode folds it with equal power and keeps it
        #expect(monoMode - stereoFolded > 0.5, "mono \(monoMode) dB, stereo folded \(stereoFolded) dB")
        #expect(monoMode - stereoFolded < 3.2, "mono \(monoMode) dB, stereo folded \(stereoFolded) dB")
    }

    @Test func foldAndSpreadKeepTheVoiceAtItsLevel() throws {
        // The adapters around a mono-only plugin, in a real engine, with nothing between them
        _ = AudioRoutingEngine.shared   // registers the app's units
        let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sr, channels: 2))
        let mono = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sr, channels: 1))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 512)
        final class Phase { var value = 0.0 }
        let phase = Phase()
        let amp = pow(10, -12.0 / 20) * sqrt(2.0)
        let source = AVAudioSourceNode(format: stereo) { _, _, frameCount, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            for f in 0..<Int(frameCount) {
                let v = Float(amp * sin(phase.value))
                phase.value += 2 * .pi * 220 / 48_000
                for b in list { b.mData?.assumingMemoryBound(to: Float.self)[f] = v }
            }
            return noErr
        }
        let fold = AVAudioUnitEffect(audioComponentDescription: FoldToMonoAudioUnit.componentDescription)
        let spread = AVAudioUnitEffect(audioComponentDescription: InputPickerAudioUnit.componentDescription)
        (spread.auAudioUnit as? InputPickerAudioUnit)?.select(index: 0, stereo: false)
        for n in [source, fold, spread] as [AVAudioNode] { engine.attach(n) }
        engine.connect(source, to: fold, format: stereo)
        engine.connect(fold, to: spread, format: mono)
        engine.connect(spread, to: engine.mainMixerNode, format: stereo)
        try engine.start()
        defer { engine.stop() }
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512))
        var sums = [0.0, 0.0], count = 0
        for block in 0..<40 {
            _ = try engine.renderOffline(512, to: buffer)
            guard block >= 10 else { continue }
            for ch in 0..<2 {
                let d = buffer.floatChannelData![ch]
                for i in 0..<Int(buffer.frameLength) { sums[ch] += Double(d[i]) * Double(d[i]) }
            }
            count += Int(buffer.frameLength)
        }
        for ch in 0..<2 {
            let db = 10 * log10(sums[ch] / Double(count))
            #expect(abs(db - -12) < 0.5, "side \(ch): \(db) dBFS, expected −12")
        }
    }
}
