//
//  DSPBenchmarkTests.swift
//  Midi Set ListTests
//
//  Micro-benchmark for each kernel targeted by the Group A/B/C/D tuning pass.
//  Run this suite BEFORE and AFTER the changes and compare the printed µs/buf numbers.
//  Tests always pass — all output is printed to the console.
//

import Testing
import Foundation
import AVFoundation
@testable import Midi_Set_List

@Suite("DSP Benchmarks")
@MainActor
struct DSPBenchmarkTests {

    private static let sr: Double  = 48_000
    private static let frames: Int = 512
    private static let passes: Int = 1_000
    private static let warmup: Int = 50

    // MARK: - Timing

    private func nsPerBuf(_ block: () -> Void) -> Double {
        for _ in 0..<Self.warmup { block() }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let t0 = mach_absolute_time()
        for _ in 0..<Self.passes { block() }
        let raw = mach_absolute_time() - t0
        return Double(raw) * Double(tb.numer) / Double(tb.denom) / Double(Self.passes)
    }

    private func report(_ label: String, ns: Double) {
        let us = ns / 1_000
        let budget = Double(Self.frames) / Self.sr * 1_000_000  // µs per buffer of real time
        let rt = us / budget * 100
        let pad = label.padding(toLength: 34, withPad: " ", startingAt: 0)
        print(String(format: "  %@  %7.2f µs/buf   %5.2f%% RT", pad, us, rt))
    }

    // MARK: - Buffer factory

    private func makeBuf(channels: AVAudioChannelCount = 2) throws -> AVAudioPCMBuffer {
        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.sr, channels: channels))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.frames)))
        buf.frameLength = AVAudioFrameCount(Self.frames)
        for ch in 0..<Int(channels) {
            let d = buf.floatChannelData![ch]
            for i in 0..<Self.frames {
                d[i] = 0.3 * sinf(2 * .pi * 220 * Float(i) / Float(Self.sr))
            }
        }
        return buf
    }

    // MARK: - PiezoBody  (Groups A + B: 3 exp + 512 pow per buffer)

    @Test func benchmarkPiezoBody() throws {
        let k = PiezoBodyKernel()
        k.setSampleRate(Self.sr)
        let buf = try makeBuf()
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[PiezoBody — Groups A+B: 3 cached exp, per-16-sample pow]")
        report("process()", ns: ns)
    }

    // MARK: - Punch  (Groups A + B: 5 exp + 512 pow per buffer)

    @Test func benchmarkPunch() throws {
        let k = OneKnobKernel(mode: .punch)
        k.setSampleRate(Self.sr)
        let buf = try makeBuf()
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[Punch — Groups A+B: 5 cached exp, per-16-sample pow]")
        report("process()", ns: ns)
    }

    // MARK: - SmartGate  (Groups A + B: 2 exp + 512 pow per buffer)

    @Test func benchmarkSmartGate() throws {
        let k = OneKnobKernel(mode: .gate)
        k.setSampleRate(Self.sr)
        let buf = try makeBuf()
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[SmartGate — Groups A+B: 2 cached exp, per-16-sample pow]")
        report("process()", ns: ns)
    }

    // MARK: - Air  (Group A: 1 exp per buffer)

    @Test func benchmarkAir() throws {
        let k = OneKnobKernel(mode: .air)
        k.setSampleRate(Self.sr)
        let buf = try makeBuf()
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[Air — Group A: 1 cached exp]")
        report("process()", ns: ns)
    }

    // MARK: - Warmth  (Group A: 1 exp per buffer)

    @Test func benchmarkWarmth() throws {
        let k = OneKnobKernel(mode: .warmth)
        k.setSampleRate(Self.sr)
        let buf = try makeBuf()
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[Warmth — Group A: 1 cached exp]")
        report("process()", ns: ns)
    }

    // MARK: - MakeRoom  (Group C: block 32 → 128)

    @Test func benchmarkMakeRoom() throws {
        let row = KeyBandTable.maxKeys - 4
        KeyBandTable.clear(key: row)
        KeyBandTable.levels[row * MakeRoomBands.count + 3] = -15  // active key in 1 kHz band
        let k = MakeRoomKernel()
        k.setSampleRate(Self.sr)
        k.apply(maxCutDB: 4, keys: [(row, [Float](repeating: 1, count: MakeRoomBands.count))])
        let buf = try makeBuf()
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[MakeRoom — Group C: block 32 → 128]")
        report("process()", ns: ns)
        KeyBandTable.clear(key: row)
    }

    // MARK: - PitchGuide  (baseline: PSOLA emitGrains cos() per sample)

    @Test func benchmarkPitchGuide() throws {
        let k = PitchGuideKernel()
        k.setSampleRate(Self.sr)
        k.applyParams(PitchGuideParams())   // defaults: gate -45 dB, PSOLA on, 220 Hz in range
        let buf = try makeBuf(channels: 1)
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[PitchGuide — cosine recurrence + Float Hermite]")
        report("process()", ns: ns)
    }

    // MARK: - Harmony  (baseline: PSOLA emitGrains cos() × 3 voices)

    @Test func benchmarkHarmony() throws {
        let k = HarmonyKernel()
        k.setSampleRate(Self.sr)
        var p = HarmonyParams()
        p.voice1.enabled = true; p.voice2.enabled = true; p.voice3.enabled = true
        k.applyParams(p)
        let buf = try makeBuf(channels: 2)
        let ns = nsPerBuf { k.process(buf.mutableAudioBufferList, frameCount: Self.frames) }
        print("\n[Harmony — cosine recurrence + Float Hermite × 3 voices]")
        report("process()", ns: ns)
    }
}
