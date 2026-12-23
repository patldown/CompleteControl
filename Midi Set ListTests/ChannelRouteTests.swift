//
//  ChannelRouteTests.swift
//  Midi Set ListTests
//
//  One routing channel built the way the engine builds it (input picker, faders, effects,
//  output packer) in an offline AVAudioEngine, to see what reaches each output with a mono
//  or a stereo output route. Each test answers one question, so the result list alone says
//  where the sound stops.
//

import Testing
import Foundation
import AVFoundation
@testable import Midi_Set_List

@Suite("Channel routes", .serialized)
@MainActor
struct ChannelRouteTests {

    final class Phase { var value = 0.0 }

    /// dBFS RMS of each output side after a −12 dBFS voice-like tone on input 1, through
    /// picker → input fader → loop mixer → `effects` → output fader → packer bus 0
    private func outputLevels(effects: [AudioComponentDescription], stereoRoute: Bool,
                              pitchGuide: PitchGuideParams? = nil) throws -> [Double] {
        _ = AudioRoutingEngine.shared   // registers the app's units
        let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 512)
        let phase = Phase()
        let source = AVAudioSourceNode(format: stereo) { _, _, frameCount, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            for f in 0..<Int(frameCount) {
                phase.value += 2 * .pi * 196 / 48_000
                var s = 0.0
                for h in 1...10 { s += cos(Double(h) * phase.value) / Double(h) }
                let v = Float(0.2 * s)
                // The voice on input 1 only, like a mic on an interface
                for (c, b) in list.enumerated() { b.mData?.assumingMemoryBound(to: Float.self)[f] = c == 0 ? v : 0 }
            }
            return noErr
        }
        let picker = AVAudioUnitEffect(audioComponentDescription: InputPickerAudioUnit.componentDescription)
        (picker.auAudioUnit as? InputPickerAudioUnit)?.select(index: 0, stereo: false)
        let inputMixer = AVAudioMixerNode(), loopMixer = AVAudioMixerNode(), outputMixer = AVAudioMixerNode()
        let fx = effects.map { AVAudioUnitEffect(audioComponentDescription: $0) }
        for unit in fx {
            if let pg = unit.auAudioUnit as? PitchGuideAudioUnit, let p = pitchGuide { pg.kernel.applyParams(p) }
        }
        let packer = AVAudioUnitEffect(audioComponentDescription: OutputPackerAudioUnit.componentDescription)
        (packer.auAudioUnit as? OutputPackerAudioUnit)?.routes.set(bus: 0, channel: 0, stereo: stereoRoute)

        for n in [source, picker, inputMixer, loopMixer, outputMixer, packer] as [AVAudioNode] { engine.attach(n) }
        for n in fx { engine.attach(n) }
        engine.connect(source, to: picker, format: stereo)
        engine.connect(picker, to: inputMixer, format: stereo)
        engine.connect(inputMixer, to: loopMixer, format: stereo)
        var tail: AVAudioNode = loopMixer
        for n in fx { engine.connect(tail, to: n, format: stereo); tail = n }
        engine.connect(tail, to: outputMixer, format: stereo)
        engine.connect(outputMixer, to: packer, fromBus: 0, toBus: 0, format: stereo)
        engine.connect(packer, to: engine.mainMixerNode, format: stereo)
        try engine.start()
        defer { engine.stop() }

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512))
        var sums = [0.0, 0.0], count = 0
        for block in 0..<200 {
            _ = try engine.renderOffline(512, to: buffer)
            guard block >= 100 else { continue }
            for ch in 0..<2 {
                let d = buffer.floatChannelData![ch]
                for i in 0..<Int(buffer.frameLength) { sums[ch] += Double(d[i]) * Double(d[i]) }
            }
            count += Int(buffer.frameLength)
        }
        return sums.map { 10 * log10(max(1e-20, $0 / Double(max(1, count)))) }
    }

    private var pitchGuideOn: PitchGuideParams {
        var p = PitchGuideParams()
        p.songKeyDrive = false
        return p
    }

    private static let audible = -40.0
    private static let pg = PitchGuideAudioUnit.componentDescription

    // Without Pitch Guide

    @Test func stereoRouteWithoutPitchGuideReachesBothSides() throws {
        let db = try outputLevels(effects: [], stereoRoute: true)
        #expect(db[0] > Self.audible && db[1] > Self.audible, "\(db)")
    }

    @Test func monoRouteWithoutPitchGuideReachesOutput1() throws {
        let db = try outputLevels(effects: [], stereoRoute: false)
        #expect(db[0] > Self.audible, "\(db)")
    }

    // With Pitch Guide

    @Test func monoRouteWithPitchGuideReachesOutput1() throws {
        let db = try outputLevels(effects: [Self.pg], stereoRoute: false, pitchGuide: pitchGuideOn)
        #expect(db[0] > Self.audible, "\(db)")
    }

    @Test func stereoRouteWithPitchGuideReachesTheLeft() throws {
        let db = try outputLevels(effects: [Self.pg], stereoRoute: true, pitchGuide: pitchGuideOn)
        #expect(db[0] > Self.audible, "\(db)")
    }

    @Test func stereoRouteWithPitchGuideReachesTheRight() throws {
        let db = try outputLevels(effects: [Self.pg], stereoRoute: true, pitchGuide: pitchGuideOn)
        #expect(db[1] > Self.audible, "\(db)")
    }

    @Test func stereoRouteWithPitchGuideTapeModeReachesBothSides() throws {
        var p = pitchGuideOn
        p.preserveFormants = false
        let db = try outputLevels(effects: [Self.pg], stereoRoute: true, pitchGuide: p)
        #expect(db[0] > Self.audible && db[1] > Self.audible, "\(db)")
    }

    @Test func stereoRouteWithPitchGuideKeepsItsLevel() throws {
        let off = try outputLevels(effects: [], stereoRoute: true)
        let on = try outputLevels(effects: [Self.pg], stereoRoute: true, pitchGuide: pitchGuideOn)
        #expect(abs(on[0] - off[0]) < 3 && abs(on[1] - off[1]) < 3, "off \(off), on \(on)")
    }

    @Test func stereoRouteWithPitchGuideThenReverbReachesBothSides() throws {
        let db = try outputLevels(effects: [Self.pg, ReverbAudioUnit.componentDescription],
                                  stereoRoute: true, pitchGuide: pitchGuideOn)
        #expect(db[0] > Self.audible && db[1] > Self.audible, "\(db)")
    }
}

/// The app's own graph builder (the same code the live engine runs), rendered offline with a
/// mono mic on one input of a 4-input interface. Each test answers one question. Nested in
/// ChannelRouteTests so the two never run at once (both use the shared engine's units).
extension ChannelRouteTests {
@Suite("Channel routes, real graph")
@MainActor
struct RealGraph {

    final class Voice: @unchecked Sendable {
        var phase = 0.0
        let input: Int
        let buffer: AVAudioPCMBuffer
        init(input: Int, format: AVAudioFormat) {
            self.input = input
            buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        }
        func fill(_ frames: AVAudioFrameCount) -> UnsafePointer<AudioBufferList> {
            buffer.frameLength = frames
            let data = buffer.floatChannelData!
            for f in 0..<Int(frames) {
                phase += 2 * .pi * 196 / 48_000
                var s = 0.0
                for h in 1...10 { s += cos(Double(h) * phase) / Double(h) }
                for c in 0..<Int(buffer.format.channelCount) { data[c][f] = c == input ? Float(0.2 * s) : 0 }
            }
            return UnsafePointer(buffer.audioBufferList)
        }
    }

    struct Result { var db: [Double]; var nans: Int; var meter: Float }

    private func slot(_ type: BuiltInFXType) -> ChannelFXSlot {
        var s = ChannelFXSlot()
        s.type = type
        return s
    }

    /// Renders `channels` through the real graph; returns the first channel's sides, NaN count
    /// and its Out meter. Blocks of 128 frames, like a live interface.
    private func render(_ channels: [AudioChannel], voiceInput: Int = 0) async throws -> Result {
        let engine = AudioRoutingEngine.shared
        let out = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let inFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 4))
        let eng = AVAudioEngine()
        try eng.enableManualRenderingMode(.offline, format: out, maximumFrameCount: 512)
        let voice = Voice(input: voiceInput, format: inFormat)
        let inputSet = eng.inputNode.setManualRenderingInputPCMFormat(inFormat) { frames in voice.fill(frames) }
        try #require(inputSet, "manual input format refused")
        await engine.buildGraphForTesting(in: eng, channels: channels, hardwareIn: inFormat, hardwareOut: out)
        defer { eng.stop(); engine.teardownForTesting() }
        eng.prepare()
        try eng.start()

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: eng.manualRenderingFormat, frameCapacity: 512))
        var sums = [0.0, 0.0], count = 0, nans = 0
        for block in 0..<800 {
            let status = try eng.renderOffline(128, to: buffer)
            try #require(status == .success, "render status \(status.rawValue) at block \(block)")
            guard block >= 400 else { continue }
            for ch in 0..<2 {
                let d = buffer.floatChannelData![ch]
                for i in 0..<Int(buffer.frameLength) {
                    if d[i].isNaN || d[i].isInfinite { nans += 1; continue }
                    sums[ch] += Double(d[i]) * Double(d[i])
                }
            }
            count += Int(buffer.frameLength)
        }
        let meter = engine.channelOutputLevel(id: channels[0].id)
        return Result(db: sums.map { 10 * log10(max(1e-20, $0 / Double(max(1, count)))) },
                      nans: nans, meter: meter)
    }

    private func vocal(_ types: [BuiltInFXType], stereo: Bool, input: Int = 0) -> AudioChannel {
        var c = AudioChannel()
        c.inputIndex = input
        c.output = OutputRoute(channel: 0, stereo: stereo)
        for (i, t) in types.enumerated() { c.slots[i] = slot(t) }
        return c
    }

    private static let audible = -40.0
    private static let chain: [BuiltInFXType] = [.levelRider, .fetComp, .tone, .pitchGuide, .reverb]

    @Test func noEffectsStereoOutReachesBothSides() async throws {
        let r = try await render([vocal([], stereo: true)])
        #expect(r.db[0] > Self.audible && r.db[1] > Self.audible, "\(r.db)")
    }

    @Test func pitchGuideMonoOutReachesOutput1() async throws {
        let r = try await render([vocal([.pitchGuide], stereo: false)])
        #expect(r.db[0] > Self.audible, "\(r.db)")
    }

    @Test func pitchGuideStereoOutReachesTheLeft() async throws {
        let r = try await render([vocal([.pitchGuide], stereo: true)])
        #expect(r.db[0] > Self.audible, "\(r.db)")
    }

    @Test func pitchGuideStereoOutReachesTheRight() async throws {
        let r = try await render([vocal([.pitchGuide], stereo: true)])
        #expect(r.db[1] > Self.audible, "\(r.db)")
    }

    @Test func pitchGuideStereoOutMeterMoves() async throws {
        let r = try await render([vocal([.pitchGuide], stereo: true)])
        #expect(r.meter > Float(Self.audible), "\(r.meter)")
    }

    @Test func pitchGuideStereoOutHasNoNaNs() async throws {
        let r = try await render([vocal([.pitchGuide], stereo: true)])
        #expect(r.nans == 0, "\(r.nans)")
    }

    @Test func fullChainMonoOutReachesOutput1() async throws {
        let r = try await render([vocal(Self.chain, stereo: false)])
        #expect(r.db[0] > Self.audible, "\(r.db)")
    }

    @Test func fullChainStereoOutReachesBothSides() async throws {
        let r = try await render([vocal(Self.chain, stereo: true)])
        #expect(r.db[0] > Self.audible && r.db[1] > Self.audible, "\(r.db)")
    }

    @Test func fullChainStereoOutHasNoNaNs() async throws {
        let r = try await render([vocal(Self.chain, stereo: true)])
        #expect(r.nans == 0, "\(r.nans)")
    }

    @Test func pitchGuideStereoOutMicOnInput3ReachesBothSides() async throws {
        let r = try await render([vocal([.pitchGuide], stereo: true, input: 2)], voiceInput: 2)
        #expect(r.db[0] > Self.audible && r.db[1] > Self.audible, "\(r.db)")
    }

    @Test func pitchGuideStereoOutWithASecondChannelReachesBothSides() async throws {
        var guitar = AudioChannel()
        guitar.inputIndex = 1
        guitar.output = OutputRoute(channel: 0, stereo: true)
        let r = try await render([vocal([.pitchGuide], stereo: true), guitar])
        #expect(r.db[0] > Self.audible && r.db[1] > Self.audible, "\(r.db)")
    }
}
}
