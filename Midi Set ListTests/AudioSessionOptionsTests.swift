//
//  AudioSessionOptionsTests.swift
//  Midi Set ListTests
//
//  With an interface plugged in, the routing session asks for no speaker or Bluetooth
//  headset, so iPadOS sends the sound to the interface; without one it keeps both.
//

import Testing
import AVFoundation
@testable import Midi_Set_List

@Suite("Audio session options")
@MainActor
struct AudioSessionOptionsTests {

    @Test func interfacePluggedInGetsTheOutput() {
        let options = AudioRoutingStore.sessionOptions(externalInterface: true)
        #expect(!options.contains(.defaultToSpeaker))
        #expect(!options.contains(.allowBluetoothHFP))
        #expect(options.contains(.mixWithOthers))   // Apple Music references keep playing
    }

    @Test func noInterfaceUsesTheSpeaker() {
        let options = AudioRoutingStore.sessionOptions(externalInterface: false)
        #expect(options.contains(.defaultToSpeaker))
        #expect(options.contains(.allowBluetoothHFP))
        #expect(options.contains(.mixWithOthers))
    }
}
