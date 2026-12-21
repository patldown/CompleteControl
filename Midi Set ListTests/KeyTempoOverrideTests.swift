//
//  KeyTempoOverrideTests.swift
//  Midi Set ListTests
//
//  The Routing tab's key and tempo set by hand: it wins until a song loads, then the
//  song's own key and tempo take over. Tap tempo reads a steady beat and ignores pauses.
//

import Testing
import Foundation
@testable import Midi_Set_List

@Suite("Key and tempo set by hand")
@MainActor
struct KeyTempoOverrideTests {

    private let engine = AudioRoutingEngine.shared
    private let dMajor = MusicalKey(root: "D", scale: .major)
    private let aMinor = MusicalKey(root: "A", scale: .minor)

    @Test func manualKeyWinsUntilASongLoads() {
        engine.followSongKey(dMajor)
        engine.setManualKey(aMinor)
        #expect(engine.songKey == aMinor)
        #expect(engine.keyIsManual)

        // Loading a song (even one in the same key as before) replaces the manual key
        engine.followSongKey(dMajor)
        #expect(engine.songKey == dMajor)
        #expect(!engine.keyIsManual)
    }

    @Test func clearingTheManualKeyGoesBackToTheSongs() {
        engine.followSongKey(dMajor)
        engine.setManualKey(aMinor)
        engine.clearManualKey()
        #expect(engine.songKey == dMajor)
        #expect(!engine.keyIsManual)

        // No song loaded: clearing leaves no key
        engine.followSongKey(nil)
        engine.setManualKey(aMinor)
        engine.clearManualKey()
        #expect(engine.songKey == nil)
    }

    @Test func manualTempoWinsUntilASongLoads() {
        engine.followSongTempo(90)
        engine.setManualBPM(128)
        #expect(engine.songBPM == 128)
        #expect(engine.bpmIsManual)

        engine.followSongTempo(nil)
        #expect(engine.songBPM == nil)
        #expect(!engine.bpmIsManual)

        engine.followSongTempo(100)
        engine.setManualBPM(140)
        engine.clearManualBPM()
        #expect(engine.songBPM == 100)
    }

    @Test func manualTempoStaysInRange() {
        engine.setManualBPM(5)
        #expect(engine.songBPM == TapTempo.range.lowerBound)
        engine.setManualBPM(999)
        #expect(engine.songBPM == TapTempo.range.upperBound)
        engine.followSongTempo(nil)
    }

    @Test func tapTempoReadsASteadyBeat() {
        var tapper = TapTempo()
        #expect(tapper.tap(at: 10.0) == nil)          // one tap: no tempo yet
        var bpm: Int?
        for i in 1...4 { bpm = tapper.tap(at: 10.0 + Double(i) * 0.5) }
        #expect(bpm == 120)
    }

    @Test func tapTempoSettlesOnTheLatestTaps() {
        var tapper = TapTempo()
        var bpm: Int?
        // Six taps at 100 BPM, then six at 150: only the last six count
        var t = 0.0
        for _ in 0..<6 { bpm = tapper.tap(at: t); t += 0.6 }
        #expect(bpm == 100)
        t -= 0.6
        for _ in 0..<6 { t += 0.4; bpm = tapper.tap(at: t) }
        #expect(bpm == 150)
    }

    @Test func aPauseStartsANewCount() {
        var tapper = TapTempo()
        _ = tapper.tap(at: 0)
        _ = tapper.tap(at: 0.5)                       // 120
        #expect(tapper.tap(at: 5.0) == nil)           // long pause: counting starts over
        #expect(tapper.tap(at: 5.75) == 80)
    }

    @Test func syncedDelayAndReverbFollowTheTempo() {
        var delay = DelayParams()
        delay.bpmSync = true
        delay.bpmSubdivision = .quarter
        #expect(delay.synced(bpm: 120).delayTimeMs == 500)
        #expect(delay.synced(bpm: nil).delayTimeMs == delay.delayTimeMs)

        var reverb = ReverbParams()
        reverb.preDelaySync = true
        reverb.preDelaySubdivision = .thirtysecond
        #expect(reverb.synced(bpm: 120).preDelayMs == 62.5)

        reverb.preDelaySync = false
        #expect(reverb.synced(bpm: 120).preDelayMs == reverb.preDelayMs)
    }
}
