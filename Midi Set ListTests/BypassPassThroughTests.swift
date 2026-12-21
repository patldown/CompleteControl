//
//  BypassPassThroughTests.swift
//  Midi Set ListTests
//
//  Bypassing a built-in effect lets the voice through unchanged, wherever it sits in the
//  chain. Runs the effects in a real AVAudioEngine, offline.
//

import Testing
import Foundation
import AVFoundation
@testable import Midi_Set_List

@Suite("Bypass passes the voice through")
@MainActor
struct BypassPassThroughTests {

    final class Phase { var value = 0.0 }

    /// RMS (dBFS) of a 220 Hz tone at −10 dBFS after `effect`, bypassed the given way
    private func renderedLevel(_ description: AudioComponentDescription,
                               engineBypass: Bool) throws -> Double {
        _ = AudioRoutingEngine.shared   // registers the app's effects
        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 512)
        let phase = Phase()
        let amp = pow(10, -10.0 / 20) * sqrt(2.0)
        let source = AVAudioSourceNode(format: fmt) { _, _, frameCount, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            for f in 0..<Int(frameCount) {
                let v = Float(amp * sin(phase.value))
                phase.value += 2 * .pi * 220 / 48_000
                for b in list { b.mData?.assumingMemoryBound(to: Float.self)[f] = v }
            }
            return noErr
        }
        let effect = AVAudioUnitEffect(audioComponentDescription: description)
        engine.attach(source)
        engine.attach(effect)
        engine.connect(source, to: effect, format: fmt)
        engine.connect(effect, to: engine.mainMixerNode, format: fmt)
        if engineBypass { effect.bypass = true } else { AudioRoutingEngine.setBypass(true, on: effect) }
        try engine.start()
        defer { engine.stop() }

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                                   frameCapacity: 512))
        var sum = 0.0, count = 0
        for block in 0..<40 {
            let status = try engine.renderOffline(512, to: buffer)
            #expect(status == .success)
            guard block >= 10, let d = buffer.floatChannelData?[0] else { continue }
            for i in 0..<Int(buffer.frameLength) { sum += Double(d[i]) * Double(d[i]); count += 1 }
        }
        return 10 * log10(max(1e-20, sum / Double(max(1, count))))
    }

    static let effects: [(String, AudioComponentDescription)] = [
        ("Reverb", ReverbAudioUnit.componentDescription),
        ("Delay", DelayAudioUnit.componentDescription),
        ("Pitch Guide", PitchGuideAudioUnit.componentDescription),
        ("Level Rider", LevelRiderAudioUnit.componentDescription),
        ("Smart Gate", OneKnobAudioUnit.gateDescription),
    ]

    @Test func bypassedEffectsPassTheToneThrough() throws {
        for (name, description) in Self.effects {
            let level = try renderedLevel(description, engineBypass: false)
            #expect(abs(level - -10) < 0.5, "\(name) bypassed: \(level) dBFS, expected −10")
            // For the record: what the engine's own bypass gave (the old way)
            let old = try renderedLevel(description, engineBypass: true)
            print("Bypass check: \(name) old way \(String(format: "%.1f", old)) dBFS, new way \(String(format: "%.1f", level)) dBFS")
        }
    }
}
