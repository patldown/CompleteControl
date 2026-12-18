//
//  ManagersGuitarDriveAU.swift
//  Midi Set List
//
//  In-process AUAudioUnit wrapping GuitarDriveKernel. One class handles all four
//  pedal modes; the component subtype picks which one the instance runs.
//

import AVFoundation
import AudioToolbox
import Synchronization

final class GuitarDriveAudioUnit: AUAudioUnit {

    private static func description(_ sub: OSType) -> AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                  componentSubType: sub,
                                  componentManufacturer: 0x4D534C53,  // 'MSLS'
                                  componentFlags: 0, componentFlagsMask: 0)
    }

    static let screamerDescription    = description(0x5343524D)  // 'SCRM'
    static let bossDistOneDescription = description(0x44535431)  // 'DST1'
    static let verminDescription      = description(0x56524D4E)  // 'VRMN'
    static let horsemanDescription    = description(0x4852534D)  // 'HRSM'

    let kernel: GuitarDriveKernel

    private var _inputBusses:  AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        let mode: GuitarDriveMode = switch componentDescription.componentSubType {
        case Self.bossDistOneDescription.componentSubType: .bossDistOne
        case Self.verminDescription.componentSubType:      .vermin
        case Self.horsemanDescription.componentSubType:    .horseman
        default:                                           .screamer
        }
        kernel = GuitarDriveKernel(mode: mode)
        try super.init(componentDescription: componentDescription, options: options)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        _inputBusses  = AUAudioUnitBusArray(audioUnit: self, busType: .input,
                                             busses: [try AUAudioUnitBus(format: fmt)])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output,
                                             busses: [try AUAudioUnitBus(format: fmt)])
    }

    override var inputBusses:  AUAudioUnitBusArray { _inputBusses  }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }
    override var latency: TimeInterval { 0 }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        kernel.setSampleRate(outputBusses[0].format.sampleRate)
    }

    private let bypassFlag = AUBypassFlag()

    override var shouldBypassEffect: Bool {
        get { bypassFlag.isOn.load(ordering: .relaxed) }
        set { bypassFlag.isOn.store(newValue, ordering: .relaxed) }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let k = kernel
        let bypass = bypassFlag
        return { _, timestamp, frameCount, _, outputData, _, pullInput in
            var flags: AudioUnitRenderActionFlags = []
            let status = pullInput?(&flags, timestamp, frameCount, 0, outputData) ?? noErr
            guard status == noErr else { return status }
            if bypass.isOn.load(ordering: .relaxed) { return noErr }
            k.process(outputData, frameCount: Int(frameCount))
            return noErr
        }
    }
}
