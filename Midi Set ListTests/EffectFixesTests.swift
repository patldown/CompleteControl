//
//  EffectFixesTests.swift
//  Midi Set ListTests
//
//  Level Rider moving as fast as its Speed settings say at any buffer size, and Air not
//  spiking on a sharp start after silence.
//

import Testing
import Foundation
import AVFoundation
import Synchronization
@testable import Midi_Set_List

@Suite("Effect fixes")
@MainActor
struct EffectFixesTests {

    /// An empty stereo buffer of `frames` samples at 48 kHz
    private func makeBuffer(frames: Int) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    /// Level Rider's cut after 0.3 s of a tone 9 dB over its target, at one buffer size
    private func riderCut(bufferFrames: Int) throws -> Float {
        let k = LevelRiderKernel()
        k.setSampleRate(48_000)
        k.applyParams(LevelRiderParams())   // Steady: target -18 dBFS, 80 ms cut, up to -9 dB
        let buffer = try makeBuffer(frames: bufferFrames)
        var n = 0
        for _ in 0..<(48_000 * 3 / 10 / bufferFrames) {
            for ch in 0..<2 {
                let d = buffer.floatChannelData![ch]
                for i in 0..<bufferFrames {
                    d[i] = Float(0.5 * sin(2 * Double.pi * 220 * Double(n + i) / 48_000))
                }
            }
            n += bufferFrames
            k.process(buffer.mutableAudioBufferList, frameCount: bufferFrames)
        }
        return Float(bitPattern: k.gainReductionBits.load(ordering: .relaxed))
    }

    @Test func levelRiderCutsWithinItsSpeedAtAnyBufferSize() throws {
        let small = try riderCut(bufferFrames: 64)
        let large = try riderCut(bufferFrames: 512)
        // Within 0.3 s it has cut most of the 9 dB (before the fix: under 1 dB at 512)
        #expect(small < -6)
        #expect(large < -6)
        #expect(abs(small - large) < 1)
    }

    @Test func airDoesNotSpikeOnASharpStart() throws {
        let k = OneKnobKernel(mode: .air)
        k.setSampleRate(48_000)
        k.applyParams(AirParams())   // 40%, Presence
        let frames = 4_800
        let buffer = try makeBuffer(frames: frames)
        // 50 ms of silence, then a 4 kHz tone at 0.2 that starts at full level
        for ch in 0..<2 {
            let d = buffer.floatChannelData![ch]
            for i in 0..<frames {
                d[i] = i < 2_400 ? 0 : Float(0.2 * sin(2 * Double.pi * 4_000 * Double(i - 2_400) / 48_000))
            }
        }
        k.process(buffer.mutableAudioBufferList, frameCount: frames)
        let d = buffer.floatChannelData![0]
        let peak = (0..<frames).map { abs(d[$0]) }.max() ?? 0
        // Before the fix the start jumped to about 1.7 (past full scale)
        #expect(peak < 0.4)
    }
}
