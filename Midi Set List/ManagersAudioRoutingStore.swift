//
//  AudioRoutingStore.swift
//  Midi Set List
//
//  Persists user-defined audio channels as JSON in Documents and tracks
//  which hardware input buses are currently available from AVAudioSession.
//

import AVFoundation
import Foundation
import Observation
import UIKit

// MARK: - Hardware input descriptor

struct AudioInputPort: Identifiable, Equatable {
    let id: String          // portUID:channelIndex
    let portUID: String
    let portName: String
    let channelIndex: Int   // within the port (0-based)
    let monoIndex: Int      // global 0-based mono bus index on inputNode

    var displayName: String { "\(portName) · In \(channelIndex + 1)" }
}

// MARK: - Store

@Observable
@MainActor
final class AudioRoutingStore {
    static let shared = AudioRoutingStore()

    var channels: [AudioChannel] = []
    private(set) var availableInputs: [AudioInputPort] = []
    /// Hardware output channels on the interface (2 without one)
    private(set) var outputChannelCount: Int = 2
    private(set) var isExternalInterfaceConnected: Bool = false
    /// An interface is plugged in, yet iPadOS is playing through the iPad's own speaker
    private(set) var isOutputOnBuiltInSpeaker: Bool = false

    /// The port UID of the interface whose channel profile is currently loaded; nil = no interface
    private var loadedInterfaceUID: String? = nil

    private static func fileURL(for interfaceUID: String?) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let uid = interfaceUID else {
            return docs.appendingPathComponent("AudioRoutingChannels.json")
        }
        let safe = uid.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? String($0) : "_"
        }.joined()
        return docs.appendingPathComponent("AudioRoutingChannels_\(safe).json")
    }

    private init() {
        load()
        refreshHardwareInfo()
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshHardwareInfo() }
        }
        // Route changes made while the app was in the background aren't delivered,
        // so re-check when returning to the foreground (e.g. XR18 plugged in meanwhile).
        for name in [UIApplication.didBecomeActiveNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshHardwareInfo() }
            }
        }
        // At launch the session is .soloAmbient, which routes to built-in speakers —
        // USB interfaces (e.g. Focusrite) never appear in currentRoute.outputs until
        // the session is activated with a recording-capable category. Probe on the
        // next run-loop tick so the initial render isn't blocked.
        Task { @MainActor [weak self] in self?.enableInputEnumeration() }
    }

    // MARK: - Persistence

    private func load() {
        let url = Self.fileURL(for: loadedInterfaceUID)
        // First time this interface connects, fall back to the default file as a starting
        // point — this migrates channels set up before per-interface profiles were added.
        let effectiveURL: URL
        if loadedInterfaceUID != nil && !FileManager.default.fileExists(atPath: url.path) {
            effectiveURL = Self.fileURL(for: nil)
        } else {
            effectiveURL = url
        }
        guard let data = try? Data(contentsOf: effectiveURL),
              let decoded = try? JSONDecoder().decode([AudioChannel].self, from: data)
        else { channels = []; return }
        // Older saves could hold duplicate names; make them unique so /app/ addresses are unambiguous
        var fixed: [AudioChannel] = []
        var needsSave = false
        for var channel in decoded {
            channel.name = Self.uniqueName(channel.name, excluding: channel.id, among: fixed)
            // Migrate: expand channels saved with fewer than 8 FX slots
            if channel.slots.count < 8 {
                channel.slots += Array(repeating: ChannelFXSlot(), count: 8 - channel.slots.count)
                needsSave = true
            }
            for i in channel.macros.indices where channel.macros[i].slots.count < 8 {
                channel.macros[i].slots += Array(repeating: ChannelFXSlot(),
                                                 count: 8 - channel.macros[i].slots.count)
                needsSave = true
            }
            // Migrate: Bleed Duck moved from Pitch Guide to Smart Gate
            if channel.slots.moveBleedDuckToSmartGate() != nil { needsSave = true }
            if channel.slots.syncHarmonyWithPitchGuide() { needsSave = true }
            for mi in channel.macros.indices where channel.macros[mi].slots.moveBleedDuckToSmartGate() != nil {
                needsSave = true
            }
            fixed.append(channel)
        }
        channels = fixed
        if fixed.map(\.name) != decoded.map(\.name) || needsSave { save() }
    }

    // MARK: - Unique names
    // Channel names are OSC addresses (/app/<name>/…), so no two may match once case, spaces,
    // "-" and "_" are ignored, and none may look like a position (ch2) or "engine".
    // Empty names are allowed; those channels are addressed by position.

    func isNameAvailable(_ name: String, excluding id: UUID?) -> Bool {
        Self.isNameAvailable(name, excluding: id, among: channels)
    }

    /// `name` if it's free, otherwise "name 2", "name 3"…
    func uniqueName(_ name: String, excluding id: UUID?) -> String {
        Self.uniqueName(name, excluding: id, among: channels)
    }

    private static func isNameAvailable(_ name: String, excluding id: UUID?, among list: [AudioChannel]) -> Bool {
        let n = AppOSC.normalize(name)
        guard !n.isEmpty else { return true }
        guard !AppOSC.isReservedName(name) else { return false }
        return !list.contains { $0.id != id && AppOSC.normalize($0.name) == n }
    }

    private static func uniqueName(_ name: String, excluding id: UUID?, among list: [AudioChannel]) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if isNameAvailable(trimmed, excluding: id, among: list) { return trimmed }
        let base = AppOSC.isReservedName(trimmed) ? "Channel \(trimmed)" : trimmed
        if isNameAvailable(base, excluding: id, among: list) { return base }
        var n = 2
        while !isNameAvailable("\(base) \(n)", excluding: id, among: list) { n += 1 }
        return "\(base) \(n)"
    }

    func save() {
        guard let data = try? JSONEncoder().encode(channels) else { return }
        try? data.write(to: Self.fileURL(for: loadedInterfaceUID), options: .atomic)
    }

    private func switchProfile(to newUID: String?) {
        save()                      // persist channels for the interface that was active
        loadedInterfaceUID = newUID
        load()                      // load (or start fresh) for the new interface
    }

    // MARK: - Channel management

    func add(_ channel: AudioChannel) {
        var channel = channel
        channel.name = uniqueName(channel.name, excluding: channel.id)
        channels.append(channel)
        save()
    }

    func remove(_ channel: AudioChannel) {
        channels.removeAll { $0.id == channel.id }
        save()
    }

    func update(_ channel: AudioChannel) {
        guard let i = channels.firstIndex(where: { $0.id == channel.id }) else { return }
        var channel = channel
        channel.slots.syncHarmonyWithPitchGuide()
        channels[i] = channel
        save()
    }

    // MARK: - Hardware info

    func refreshHardwareInfo() {
        let session = AVAudioSession.sharedInstance()
        // Inputs are only listed when the session category supports recording; at launch
        // the category is .soloAmbient and the metronome uses .playback, so availableInputs
        // is empty. The output side of the route is reported in every category, and a USB
        // interface like the XR18 shows up there too, so check both.
        let externalTypes: Set<AVAudioSession.Port> = [.usbAudio, .lineIn, .lineOut, .thunderbolt]
        let route = session.currentRoute
        let routePorts = route.outputs + route.inputs + (session.availableInputs ?? [])
        let externalPort = routePorts.first { externalTypes.contains($0.portType) }
        isExternalInterfaceConnected = externalPort != nil
        let builtIn: Set<AVAudioSession.Port> = [.builtInSpeaker, .builtInReceiver]
        isOutputOnBuiltInSpeaker = isExternalInterfaceConnected
            && route.outputs.contains { builtIn.contains($0.portType) }
            && !route.outputs.contains { externalTypes.contains($0.portType) }

        // Load the channel profile for this interface if it changed (connect, disconnect,
        // or swap to a different device)
        let newUID = externalPort?.uid
        if newUID != loadedInterfaceUID {
            switchProfile(to: newUID)
        }

        let outChannels = session.maximumOutputNumberOfChannels
        outputChannelCount = max(2, outChannels)

        guard isExternalInterfaceConnected else { availableInputs = []; return }
        // Keep the last known input list while the category hides inputs (e.g. metronome
        // switched to .playback), so existing channel strips keep their input names.
        guard categorySupportsInput(session.category), let port = externalInputPort else { return }
        // The engine records from this one port, so its channels are the engine's input
        // channels 0…N-1 (the picker selects among them). While the session is active the
        // live channel count is the truth; the port's own list is the fallback.
        let liveCount = session.isInputAvailable ? session.inputNumberOfChannels : 0
        let count = max(1, max(liveCount, port.channels?.count ?? 1))
        availableInputs = (0..<count).map { ch in
            AudioInputPort(id: "\(port.uid):\(ch)", portUID: port.uid, portName: port.portName,
                           channelIndex: ch, monoIndex: ch)
        }
    }

    /// The interface the routing engine records from (USB, line in, Thunderbolt)
    var externalInputPort: AVAudioSessionPortDescription? {
        let externalTypes: Set<AVAudioSession.Port> = [.usbAudio, .lineIn, .thunderbolt]
        return AVAudioSession.sharedInstance().availableInputs?.first { externalTypes.contains($0.portType) }
    }

    /// Options for the .playAndRecord session. With an interface plugged in there is no
    /// speaker or Bluetooth headset preference, so iPadOS sends the output to the interface
    /// along with the input instead of to the iPad's speaker.
    static func sessionOptions(externalInterface: Bool) -> AVAudioSession.CategoryOptions {
        externalInterface ? [.mixWithOthers] : [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
    }

    /// Points the session at the interface in both directions: preferring a USB interface's
    /// input moves the output to it too, and any speaker override is dropped. Call with the
    /// session in .playAndRecord.
    func routeToInterface() {
        let session = AVAudioSession.sharedInstance()
        guard let port = externalInputPort else { return }
        try? session.setPreferredInput(port)
        try? session.overrideOutputAudioPort(.none)
    }

    /// Switches the session to .playAndRecord so the interface's inputs can be listed.
    /// Skipped while the metronome is clicking so its output isn't interrupted.
    func enableInputEnumeration() {
        let session = AVAudioSession.sharedInstance()
        if !categorySupportsInput(session.category) && !Metronome.shared.isRunning {
            try? session.setCategory(.playAndRecord, mode: .default,
                                     options: Self.sessionOptions(externalInterface: isExternalInterfaceConnected))
            // Skip setActive(true) when Apple Music is playing: re-activating the session
            // during a category change interrupts ApplicationMusicPlayer even with .mixWithOthers.
            // The category change alone is enough when the session is already active.
            if !AppleMusicReference.shared.isPlaying {
                try? session.setActive(true)
            }
        }
        // Set the interface as the preferred input so iOS routes it as both input AND output —
        // this makes maximumOutputNumberOfChannels return the interface's channel count rather
        // than the iPad speaker's 2, even before the routing engine has been started.
        routeToInterface()
        refreshHardwareInfo()
        // Some interfaces (e.g. Focusrite USB) take a moment to appear in availableInputs
        // and to be reflected in maximumOutputNumberOfChannels after the category change settles.
        // Retry once if inputs are empty or the output count still looks like the iPad's 2.
        let needsRetry = (availableInputs.isEmpty || outputChannelCount <= 2) && isExternalInterfaceConnected
        guard needsRetry else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.refreshHardwareInfo()
        }
    }

    private func categorySupportsInput(_ category: AVAudioSession.Category) -> Bool {
        category == .playAndRecord || category == .record || category == .multiRoute
    }

    // MARK: - Helpers

    /// Every output a channel can use: stereo pairs (1–2, 3–4…) first, then single outputs
    var outputRoutes: [OutputRoute] {
        let pairs = stride(from: 0, to: outputChannelCount - 1, by: 2).map { OutputRoute(channel: $0, stereo: true) }
        let monos = (0..<outputChannelCount).map { OutputRoute(channel: $0, stereo: false) }
        return pairs + monos
    }


    func inputPort(for channel: AudioChannel) -> AudioInputPort? {
        availableInputs.first { $0.monoIndex == channel.inputIndex }
    }
}
