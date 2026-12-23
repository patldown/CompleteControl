//
//  OpenOutputsTests.swift
//  Midi Set ListTests
//
//  A channel sent to an output the engine didn't open plays nowhere; the strip warns then.
//

import Testing
@testable import Midi_Set_List

@Suite("Open outputs")
struct OpenOutputsTests {

    @Test func stereoPairInsideTheOpenOutputsFits() {
        #expect(AudioRoutingEngine.route(OutputRoute(channel: 2, stereo: true), fitsIn: 4))
    }

    @Test func stereoPairPastTheOpenOutputsDoesNotFit() {
        #expect(!AudioRoutingEngine.route(OutputRoute(channel: 2, stereo: true), fitsIn: 2))
    }

    @Test func stereoPairHalfPastTheOpenOutputsDoesNotFit() {
        #expect(!AudioRoutingEngine.route(OutputRoute(channel: 2, stereo: true), fitsIn: 3))
    }

    @Test func monoOutputOnTheLastOpenOneFits() {
        #expect(AudioRoutingEngine.route(OutputRoute(channel: 1, stereo: false), fitsIn: 2))
    }

    @Test func monoOutputPastTheOpenOutputsDoesNotFit() {
        #expect(!AudioRoutingEngine.route(OutputRoute(channel: 2, stereo: false), fitsIn: 2))
    }

    @Test func anyRouteFitsWhileAudioIsOff() {
        #expect(AudioRoutingEngine.route(OutputRoute(channel: 16, stereo: true), fitsIn: nil))
    }
}
