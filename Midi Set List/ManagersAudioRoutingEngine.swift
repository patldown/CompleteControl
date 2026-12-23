//
//  AudioRoutingEngine.swift
//  Midi Set List
//
//  Manages a single AVAudioEngine graph built from the user's AudioChannel list.
//  Graph topology per channel:
//    inputNode (all channels) → input picker → inputMixer → [FX1…FX4] → pair mixer → output packer → outputNode
//
//  All built-in FX nodes (including LevelRider) are in-process. Custom AUAudioUnit
//  subclasses are found synchronously via AVAudioUnitEffect(audioComponentDescription:),
//  which calls AudioComponentFindNext and picks up classes registered with
//  AUAudioUnit.registerSubclass — no async instantiation or App Extension required.
//
//  Nothing a performer changes restarts the engine. Parameter, bypass, volume and mute
//  changes apply to the running nodes, and so do input, stereo link and output choices
//  (the picker and packer switch instantly). Structural changes (an FX type, adding or
//  removing a channel) rebuild only that channel's nodes via syncChannel
//  while every other channel keeps playing. Only the I/O buffer size, chosen at setup,
//  restarts, and the engine restarts itself if iOS stops it (interface reconnect,
//  sample-rate change, interruption).
//
//  Inputs and outputs: an interface's channels arrive as one N-channel input bus and leave
//  as one M-channel output bus; InputPickerAudioUnit and OutputPackerAudioUnit (see
//  ManagersRoutingIOAU.swift) pick and place channels within them.
//
//  Note: starting this engine sets AVAudioSession to .playAndRecord. The Metronome uses
//  the same category when this engine is running — see ManagersMetronome.swift.
//

import AVFoundation
import Observation
import Synchronization

@Observable
@MainActor
final class AudioRoutingEngine {
    static let shared = AudioRoutingEngine()

    private(set) var isRunning = false
    private(set) var lastError: String?

    // MARK: Buffer size / latency

    static let bufferSizeOptions = [64, 128, 256, 512]
    private static let bufferFramesKey = "routingBufferFrames"

    /// Requested I/O buffer in samples. Smaller = less latency but more risk of crackles.
    /// Device-specific, so it lives in UserDefaults rather than synced preferences.
    var bufferFrames: Int = {
        let saved = UserDefaults.standard.integer(forKey: AudioRoutingEngine.bufferFramesKey)
        return AudioRoutingEngine.bufferSizeOptions.contains(saved) ? saved : 128
    }() {
        didSet {
            UserDefaults.standard.set(bufferFrames, forKey: Self.bufferFramesKey)
            if isRunning { Task { await start() } }
        }
    }
    /// What iOS actually granted — it may round the request
    private(set) var actualBufferFrames: Int?
    /// Input → app → output, as reported by iOS: both converter/driver latencies plus
    /// one input and one output buffer. The built-in effects add none (no lookahead).
    private(set) var roundTripLatency: TimeInterval?
    private(set) var sampleRate: Double?

    /// Key the effects play in: the song loaded in Perform, or one set by hand on the
    /// Routing tab. Pitch Guide and Harmony slots set to follow the song key use it.
    private(set) var songKey: MusicalKey?
    /// Tempo the effects play at: the loaded song's, or one set by hand (typed or tapped).
    /// Tempo-synced Delay, Reverb pre-delay and Micro Detune use it.
    private(set) var songBPM: Int?
    /// True while the key or tempo is one set by hand. Loading a song replaces it, so a
    /// quick setting for a karaoke track never sticks to the set list.
    private(set) var keyIsManual = false
    private(set) var bpmIsManual = false
    /// What the loaded song asked for, to go back to when a manual setting is cleared
    private var loadedSongKey: MusicalKey?
    private var loadedSongBPM: Int?

    private var engine: AVAudioEngine?
    private var graphs: [UUID: ChannelGraph] = [:]
    /// Places every channel on its outputs; each channel owns one of its input busses
    private var packer: AVAudioUnitEffect?
    private var packerBus: [UUID: Int] = [:]
    /// Format inside the channel strips (stereo) and of the whole interface input
    private var graphFormat: AVAudioFormat?
    private var inputFormat: AVAudioFormat?
    /// Channels mid-rebuild, and ones changed again meanwhile (rebuilt once more after)
    private var syncing: Set<UUID> = []
    private var pendingSync: Set<UUID> = []
    /// Rebuild timings go to the Activity log; set by the app at launch
    var activityLog: ActivityLog?
    private let store = AudioRoutingStore.shared

    private init() {
        AUAudioUnit.registerSubclass(
            LevelRiderAudioUnit.self,
            as: LevelRiderAudioUnit.componentDescription,
            name: "LevelRider",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            VintageCompressorAudioUnit.self,
            as: VintageCompressorAudioUnit.optoDescription,
            name: "Opto Comp",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            VintageCompressorAudioUnit.self,
            as: VintageCompressorAudioUnit.fetDescription,
            name: "FET Comp",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            FeedbackNotchAudioUnit.self,
            as: FeedbackNotchAudioUnit.componentDescription,
            name: "Feedback Notch",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            FoldToMonoAudioUnit.self,
            as: FoldToMonoAudioUnit.componentDescription,
            name: "Fold to Mono",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            InputPickerAudioUnit.self,
            as: InputPickerAudioUnit.componentDescription,
            name: "Input Picker",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            OutputPackerAudioUnit.self,
            as: OutputPackerAudioUnit.componentDescription,
            name: "Output Packer",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            PitchGuideAudioUnit.self,
            as: PitchGuideAudioUnit.componentDescription,
            name: "Pitch Guide",
            version: 1
        )
        for (description, name) in [(OneKnobAudioUnit.warmthDescription, "Warmth"),
                                    (OneKnobAudioUnit.airDescription, "Air"),
                                    (OneKnobAudioUnit.punchDescription, "Punch"),
                                    (OneKnobAudioUnit.gateDescription, "Smart Gate")] {
            AUAudioUnit.registerSubclass(OneKnobAudioUnit.self, as: description, name: name, version: 1)
        }
        for (description, name) in [(GuitarDriveAudioUnit.screamerDescription,    "The Screamer"),
                                    (GuitarDriveAudioUnit.bossDistOneDescription, "The Boss Dist-One"),
                                    (GuitarDriveAudioUnit.verminDescription,      "The Vermin"),
                                    (GuitarDriveAudioUnit.horsemanDescription,    "The Horseman")] {
            AUAudioUnit.registerSubclass(GuitarDriveAudioUnit.self, as: description, name: name, version: 1)
        }
        AUAudioUnit.registerSubclass(
            ToneAudioUnit.self,
            as: ToneAudioUnit.componentDescription,
            name: "Tone",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            PiezoBodyAudioUnit.self,
            as: PiezoBodyAudioUnit.componentDescription,
            name: "Piezo Body",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            HarmonyAudioUnit.self,
            as: HarmonyAudioUnit.componentDescription,
            name: "Harmony",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            MicroDetuneAudioUnit.self,
            as: MicroDetuneAudioUnit.componentDescription,
            name: "Micro Detune",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            MakeRoomAudioUnit.self,
            as: MakeRoomAudioUnit.componentDescription,
            name: "Make Room",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            DelayAudioUnit.self,
            as: DelayAudioUnit.componentDescription,
            name: "Delay",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            ReverbAudioUnit.self,
            as: ReverbAudioUnit.componentDescription,
            name: "Reverb",
            version: 1
        )
        AUAudioUnit.registerSubclass(
            AmpModelAudioUnit.self,
            as: AmpModelAudioUnit.componentDescription,
            name: "Amp + Cabinet",
            version: 1
        )

        // iOS stops the engine when the hardware configuration changes (interface
        // re-plugged, sample rate) — bring it straight back rather than going silent
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self] note in
            let changed = note.object as AnyObject?
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, let engine = self.engine, changed === engine else { return }
                await self.start()
            }
        }
        // A phone call or Siri interrupts the session; resume when it's over
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, raw == AVAudioSession.InterruptionType.ended.rawValue,
                      self.engine?.isRunning != true else { return }
                await self.start()
            }
        }
    }

    // MARK: - Lifecycle

    /// The start (or restart) under way, if any. Starts await AUv3 plugins as they load,
    /// so two could overlap: the second one's teardown would run before the first had
    /// stored its engine, leaving that engine running unseen and the new one fighting it.
    private var startTask: Task<Void, Never>?
    /// Another start was asked for while one was under way: run once more after it
    private var restartRequested = false
    /// Bumped by every teardown, so a start whose engine was stopped meanwhile drops it
    private var generation = 0

    /// Starts audio, or rebuilds it with the current channels and effects. Calls made while
    /// a start is under way wait for it and are folded into one more rebuild afterwards.
    func start() async {
        if let running = startTask {
            restartRequested = true
            await running.value
            return
        }
        let task = Task { @MainActor in
            repeat {
                restartRequested = false
                await startOnce()
            } while restartRequested
            // Cleared in the same step as the last check, so no request can slip between
            startTask = nil
        }
        startTask = task
        await task.value
    }

    private func startOnce() async {
        teardown()
        let myGeneration = generation
        do {
            let session = AVAudioSession.sharedInstance()
            // With an interface plugged in, no speaker preference: its output should be used
            store.refreshHardwareInfo()
            let options = AudioRoutingStore.sessionOptions(externalInterface: store.isExternalInterfaceConnected)
            // Setting the category again can close the interface's extra outputs, and every
            // effect change restarts audio: only set it when it's actually different
            if session.category != .playAndRecord || session.mode != .default || session.categoryOptions != options {
                try session.setCategory(.playAndRecord, mode: .default, options: options)
            }
            // A preference only: iOS may round it, so the granted size is read back below
            try? session.setPreferredIOBufferDuration(Double(bufferFrames) / max(1, session.sampleRate))
            try session.setActive(true)
            // Record from the interface itself, with every channel it has — iOS otherwise
            // hands apps 2 channels. Same for outputs, so Ch 3–4 and up exist.
            // Output too: the input preference moves a USB interface's output with it
            store.routeToInterface()
            try? session.setPreferredInputNumberOfChannels(session.maximumInputNumberOfChannels)
            try? session.setPreferredOutputNumberOfChannels(session.maximumOutputNumberOfChannels)
            store.refreshHardwareInfo()

            var eng = AVAudioEngine()
            // iOS opens the interface's extra outputs a moment after asking. An engine made
            // before then has only some of them, and a channel sent to one it lacks is
            // silent (its Out meter flat). Wait briefly for all of them, then make it again.
            if store.isExternalInterfaceConnected,
               Int(eng.outputNode.outputFormat(forBus: 0).channelCount) < store.outputChannelCount {
                for _ in 0..<10 {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard generation == myGeneration else { return }
                    try? session.setPreferredOutputNumberOfChannels(session.maximumOutputNumberOfChannels)
                    if session.outputNumberOfChannels >= store.outputChannelCount { break }
                }
                eng = AVAudioEngine()
            }
            let hardwareOut = eng.outputNode.outputFormat(forBus: 0)
            let hardwareIn = eng.inputNode.outputFormat(forBus: 0)
            guard hardwareOut.sampleRate > 0, hardwareOut.channelCount > 0,
                  let stereo = AVAudioFormat(standardFormatWithSampleRate: hardwareOut.sampleRate, channels: 2)
            else { throw RoutingError.noOutput }

            await buildGraph(in: eng, stereo: stereo, hardwareIn: hardwareIn, hardwareOut: hardwareOut)
            // Audio was turned off while plugins loaded: don't bring it back on
            guard generation == myGeneration else { eng.stop(); teardown(); return }
            linkMakeRoom()
            eng.prepare()
            try eng.start()
            engine = eng
            isRunning = true
            lastError = nil
            SnippetRecorder.shared.engineDidRebuild()
            sampleRate = session.sampleRate
            actualBufferFrames = Int((session.ioBufferDuration * session.sampleRate).rounded())
            roundTripLatency = session.inputLatency + session.outputLatency + 2 * session.ioBufferDuration
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Turns audio off. A start under way stops where it is and isn't run again.
    func stop() {
        restartRequested = false
        teardown()
    }

    /// Outputs the running engine actually has open; nil when audio is off
    private(set) var openOutputCount: Int?

    /// Whether a route lands on an output the running engine has open. A route past them
    /// plays nowhere. True while audio is off (nothing to check yet).
    func outputIsOpen(_ route: OutputRoute) -> Bool {
        Self.route(route, fitsIn: openOutputCount)
    }

    nonisolated static func route(_ route: OutputRoute, fitsIn openOutputs: Int?) -> Bool {
        guard let openOutputs else { return true }
        return route.channel + (route.stereo ? 2 : 1) <= openOutputs
    }

    private func teardown() {
        generation &+= 1
        engine?.stop()
        engine = nil
        graphs = [:]
        packer = nil
        packerBus = [:]
        openOutputCount = nil
        monoOnlySlots = []
        graphFormat = nil
        inputFormat = nil
        syncing = []
        pendingSync = []
        isRunning = false
        actualBufferFrames = nil
        roundTripLatency = nil
        sampleRate = nil
    }

    // MARK: - Graph construction
    //
    //  inputNode (all N interface channels)
    //     ├─▶ picker ─▶ inputMixer ─▶ FX1…FX4 ─▶ packer bus 0 ─┐  (one row per channel; the
    //     ├─▶ picker ─▶ inputMixer ─▶ …       ─▶ packer bus 1 ─┤   picker selects its input
    //     ⋮                                                     ▼   channel or stereo pair)
    //                  output packer (each bus → one output, mono, or a pair) ─▶ outputNode

    private func buildGraph(in eng: AVAudioEngine, stereo: AVAudioFormat,
                            hardwareIn: AVAudioFormat, hardwareOut: AVAudioFormat) async {
        await buildGraph(in: eng, channels: store.channels, stereo: stereo,
                         hardwareIn: hardwareIn, hardwareOut: hardwareOut)
    }

    /// Tests only: the real graph for `channels` in an engine the test renders offline
    /// (manual rendering, its own input block). Call teardownForTesting() afterwards.
    func buildGraphForTesting(in eng: AVAudioEngine, channels: [AudioChannel],
                              hardwareIn: AVAudioFormat, hardwareOut: AVAudioFormat) async {
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: hardwareOut.sampleRate, channels: 2) else { return }
        await buildGraph(in: eng, channels: channels, stereo: stereo,
                         hardwareIn: hardwareIn, hardwareOut: hardwareOut)
    }

    func teardownForTesting() { teardown() }

    private func buildGraph(in eng: AVAudioEngine, channels: [AudioChannel], stereo: AVAudioFormat,
                            hardwareIn: AVAudioFormat, hardwareOut: AVAudioFormat) async {
        graphs = [:]
        packerBus = [:]
        graphFormat = stereo
        inputFormat = hardwareIn
        openOutputCount = Int(hardwareOut.channelCount)

        let packer = AVAudioUnitEffect(audioComponentDescription: OutputPackerAudioUnit.componentDescription)
        eng.attach(packer)
        eng.connect(packer, to: eng.outputNode, format: hardwareOut)
        self.packer = packer

        for channel in channels {
            await buildChannel(channel, in: eng)
        }
        connectInputs(in: eng)
    }

    /// Picker + fader + FX chain for one channel (its picker still needs connectInputs)
    private func buildChannel(_ channel: AudioChannel, in eng: AVAudioEngine, startSilent: Bool = false) async {
        guard let stereo = graphFormat else { return }
        let picker = AVAudioUnitEffect(audioComponentDescription: InputPickerAudioUnit.componentDescription)
        eng.attach(picker)
        (picker.auAudioUnit as? InputPickerAudioUnit)?
            .select(index: channel.inputIndex, stereo: channel.isStereoLinked)

        let inputMixer = AVAudioMixerNode()
        eng.attach(inputMixer)
        inputMixer.volume = startSilent || channel.isMuted ? 0 : channel.volume
        eng.connect(picker, to: inputMixer, format: stereo)

        // A packer bus of its own; the channel's output choice is just that bus's route
        if packerBus[channel.id] == nil,
           let free = (0..<OutputPackerAudioUnit.maxChannels).first(where: { !packerBus.values.contains($0) }) {
            packerBus[channel.id] = free
        }
        (picker.auAudioUnit as? InputPickerAudioUnit)?.selection.levelRow.store(packerBus[channel.id] ?? -1, ordering: .relaxed)
        let loopMixer = AVAudioMixerNode()
        eng.attach(loopMixer)
        let outputMixer = AVAudioMixerNode()
        eng.attach(outputMixer)
        var graph = ChannelGraph(picker: picker, inputMixer: inputMixer, loopMixer: loopMixer,
                                 outputMixer: outputMixer, fxNodes: [])
        await buildChain(for: channel, into: &graph, in: eng)
        graphs[channel.id] = graph
        updateOutput(of: channel)
    }

    /// FX nodes from the channel's fader to its output pair
    private func buildChain(for channel: AudioChannel, into graph: inout ChannelGraph, in eng: AVAudioEngine) async {
        guard let stereo = graphFormat else { return }
        var nodes: [AVAudioNode?] = []
        eng.connect(graph.inputMixer, to: graph.loopMixer, format: stereo)
        var tail: AVAudioNode = graph.loopMixer
        for slot in channel.slots {
            let node: AVAudioNode? = slot.auv3 != nil
                ? await makeAUv3Node(for: slot)
                : makeNode(for: slot)
            if let node {
                eng.attach(node)
                if slot.auv3 != nil, let unit = node as? AVAudioUnit, Self.needsMono(unit.auAudioUnit, stereo: stereo),
                   let mono = AVAudioFormat(standardFormatWithSampleRate: stereo.sampleRate, channels: 1) {
                    // A plugin that only takes mono: fold the channel to mono going in and spread
                    // it back to both sides coming out. Connected in stereo, it would fail to
                    // connect and leave the channel silent.
                    let fold = AVAudioUnitEffect(audioComponentDescription: FoldToMonoAudioUnit.componentDescription)
                    let spread = AVAudioUnitEffect(audioComponentDescription: InputPickerAudioUnit.componentDescription)
                    (spread.auAudioUnit as? InputPickerAudioUnit)?.select(index: 0, stereo: false)
                    eng.attach(fold)
                    eng.attach(spread)
                    eng.connect(tail, to: fold, format: stereo)
                    eng.connect(fold, to: node, format: mono)
                    eng.connect(node, to: spread, format: mono)
                    tail = spread
                    monoOnlySlots.insert(SlotKey(channel: channel.id, index: nodes.count))
                } else {
                    eng.connect(tail, to: node, format: stereo)
                    tail = node
                }
                nodes.append(node)
                if slot.isBypassed { applySlotParams(slot, to: node) }
            } else {
                nodes.append(nil)
            }
        }
        eng.connect(tail, to: graph.outputMixer, format: stereo)
        if let packer, let bus = packerBus[channel.id] {
            eng.connect(graph.outputMixer, to: packer, fromBus: 0, toBus: AVAudioNodeBus(bus), format: stereo)
        }
        graph.fxNodes = nodes
        applyOutputWidth(channel, nodes: nodes)
    }

    /// A third-party plugin that can't take stereo but can take mono
    private static func needsMono(_ unit: AUAudioUnit, stereo: AVAudioFormat) -> Bool {
        guard unit.inputBusses.count > 0, unit.outputBusses.count > 0 else { return false }
        if (try? unit.inputBusses[0].setFormat(stereo)) != nil,
           (try? unit.outputBusses[0].setFormat(stereo)) != nil { return false }
        guard let mono = AVAudioFormat(standardFormatWithSampleRate: stereo.sampleRate, channels: 1) else { return false }
        return (try? unit.inputBusses[0].setFormat(mono)) != nil
            && (try? unit.outputBusses[0].setFormat(mono)) != nil
    }

    struct SlotKey: Hashable { let channel: UUID; let index: Int }
    /// Slots holding a mono-only plugin, folded to mono and spread back (see buildChain)
    private(set) var monoOnlySlots: Set<SlotKey> = []

    /// Whether this slot's effect works on one mono signal and sends it to both sides
    func isMonoEffect(channelID: UUID, slotIndex: Int, slot: ChannelFXSlot) -> Bool {
        slot.type == .pitchGuide || monoOnlySlots.contains(SlotKey(channel: channelID, index: slotIndex))
    }

    /// Tells the channel's wide effects whether its output is mono, so they keep their parts
    /// in the middle there: Harmony centres its voices, Delay drops ping-pong and Reverb folds
    /// its tail with equal power. On a stereo output they spread as set.
    private func applyOutputWidth(_ channel: AudioChannel, nodes: [AVAudioNode?]) {
        let mono = !channel.output.stereo
        for node in nodes.compactMap({ $0 }) {
            let unit = (node as? AVAudioUnit)?.auAudioUnit
            (unit as? ReverbAudioUnit)?.kernel.monoOutput.store(mono, ordering: .relaxed)
            (unit as? DelayAudioUnit)?.kernel.monoOutput.store(mono, ordering: .relaxed)
            (unit as? HarmonyAudioUnit)?.kernel.monoOutput.store(mono, ordering: .relaxed)
        }
    }

    /// Instantiates a third-party AUv3 effect out-of-process and restores its saved state.
    private func makeAUv3Node(for slot: ChannelFXSlot) async -> AVAudioNode? {
        guard let identity = slot.auv3 else { return nil }
        let desc = AudioComponentDescription(
            componentType: identity.componentType,
            componentSubType: identity.componentSubType,
            componentManufacturer: identity.componentManufacturer,
            componentFlags: 0, componentFlagsMask: 0)
        return await withCheckedContinuation { continuation in
            AVAudioUnit.instantiate(with: desc, options: .loadOutOfProcess) { unit, _ in
                guard let unit else { continuation.resume(returning: nil); return }
                if let data = slot.auv3State,
                   let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) {
                    unarchiver.requiresSecureCoding = false
                    if let state = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? [String: Any] {
                        unit.auAudioUnit.fullState = state
                    }
                }
                unit.auAudioUnit.shouldBypassEffect = slot.isBypassed
                continuation.resume(returning: unit)
            }
        }
    }

    private func teardownChain(_ graph: ChannelGraph, in eng: AVAudioEngine) {
        eng.disconnectNodeOutput(graph.inputMixer)
        eng.disconnectNodeOutput(graph.loopMixer)
        eng.detach(graph.loopMixer)
        for node in graph.fxNodes.compactMap({ $0 }) {
            eng.disconnectNodeOutput(node)
            eng.detach(node)
        }
        eng.disconnectNodeOutput(graph.outputMixer)
        eng.detach(graph.outputMixer)
    }

    /// The interface input feeds every channel's picker (one source, many destinations)
    private func connectInputs(in eng: AVAudioEngine) {
        guard let format = inputFormat, format.sampleRate > 0, format.channelCount > 0 else { return }
        let points = graphs.values.map { AVAudioConnectionPoint(node: $0.picker, bus: 0) }
        if points.isEmpty {
            eng.disconnectNodeOutput(eng.inputNode)
        } else {
            eng.connect(eng.inputNode, to: points, fromBus: 0, format: format)
        }
    }

    // MARK: - Live structural changes (no engine restart)

    /// Output changed (pair, single output, mono/stereo): the packer re-routes instantly
    func updateOutput(of channel: AudioChannel) {
        if let nodes = graphs[channel.id]?.fxNodes { applyOutputWidth(channel, nodes: nodes) }
        guard let bus = packerBus[channel.id],
              let routes = (packer?.auAudioUnit as? OutputPackerAudioUnit)?.routes else { return }
        let last = max(0, store.outputChannelCount - 1)
        let start = min(max(0, channel.output.channel), channel.output.stereo ? max(0, last - 1) : last)
        routes.set(bus: bus, channel: start, stereo: channel.output.stereo)
    }

    /// Input or stereo link changed: the picker switches channels instantly
    func updateInput(of channel: AudioChannel) {
        (graphs[channel.id]?.picker.auAudioUnit as? InputPickerAudioUnit)?
            .select(index: channel.inputIndex, stereo: channel.isStereoLinked)
    }

    /// Brings one channel's nodes in line with its saved settings on the running engine:
    /// FX type changes (rebuilds its chain), channel added, channel removed.
    /// The channel fades out ~10 ms, is rebuilt, and fades back in; others keep playing.
    func syncChannel(_ id: UUID) {
        guard isRunning else { return }
        guard !syncing.contains(id) else { pendingSync.insert(id); return }
        let started = Date()
        guard graphs[id] != nil else {
            // Channel added: restart cleanly — hot-wiring a new input bus onto the running
            // packer races allocateRenderResources on the audio thread (same issue as delete)
            guard store.channels.contains(where: { $0.id == id }) else { return }
            logRebuild(store.channels.first { $0.id == id }?.displayName ?? "channel",
                       "restarting engine for channel add", since: started)
            Task { await start() }
            return
        }

        // FX type changed: restart cleanly rather than hot-rewiring packer connections
        // (hot-wiring causes a race with allocateRenderResources on the running packer)
        if store.channels.contains(where: { $0.id == id }) {
            logRebuild(store.channels.first { $0.id == id }?.displayName ?? "channel",
                       "restarting engine for FX change", since: started)
            Task { await start() }
            return
        }

        // Channel removed: restart cleanly to avoid racing the packer's render block
        logRebuild(store.channels.first { $0.id == id }?.displayName ?? "channel", "restarting engine for channel removal", since: started)
        Task { await start() }
    }

    private func finishSync(_ id: UUID) {
        syncing.remove(id)
        if pendingSync.remove(id) != nil { syncChannel(id) }
    }

    /// ~10 ms stepped fade of a channel's fader — turns a rebuild's hard cut into a dip
    private func fade(_ mixer: AVAudioMixerNode, to target: Float, then done: @escaping () -> Void) {
        let from = mixer.volume
        Task { @MainActor in
            for step in 1...5 {
                mixer.volume = from + (target - from) * Float(step) / 5
                try? await Task.sleep(for: .milliseconds(2))
            }
            done()
        }
    }

    private func logRebuild(_ name: String, _ what: String, since start: Date) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        activityLog?.log("Routing: \(name) \(what) in \(ms) ms (other channels kept playing)",
                         direction: .system, proto: .system)
    }

    // MARK: - Node factory

    private func makeNode(for slot: ChannelFXSlot) -> AVAudioNode? {
        // Bypassed slots are still built (then bypassed below) so bypass can toggle live
        guard let type = slot.type else { return nil }
        switch type {
        case .gain:
            let mixer = AVAudioMixerNode()
            mixer.volume = slot.gain.volume
            mixer.pan = slot.gain.pan
            return mixer
        case .eq3Band:
            let eq = AVAudioUnitEQ(numberOfBands: 3)
            applyEQ(slot.eq, to: eq)
            return eq
        case .reverb:
            let effect = AVAudioUnitEffect(audioComponentDescription: ReverbAudioUnit.componentDescription)
            (effect.auAudioUnit as? ReverbAudioUnit)?.kernel.applyParams(slot.reverb.synced(bpm: songBPM))
            return effect
        case .delay:
            let effect = AVAudioUnitEffect(audioComponentDescription: DelayAudioUnit.componentDescription)
            (effect.auAudioUnit as? DelayAudioUnit)?.kernel.applyParams(slot.delay.synced(bpm: songBPM))
            return effect
        case .levelRider:
            // AVAudioUnitEffect(audioComponentDescription:) calls AudioComponentFindNext,
            // which finds subclasses registered via AUAudioUnit.registerSubclass — sync,
            // in-process, no App Extension or XPC required.
            let effect = AVAudioUnitEffect(
                audioComponentDescription: LevelRiderAudioUnit.componentDescription)
            (effect.auAudioUnit as? LevelRiderAudioUnit)?.kernel.applyParams(slot.levelRider)
            return effect
        case .optoComp:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: VintageCompressorAudioUnit.optoDescription)
            (effect.auAudioUnit as? VintageCompressorAudioUnit)?.kernel.applyParams(slot.optoComp)
            return effect
        case .fetComp:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: VintageCompressorAudioUnit.fetDescription)
            (effect.auAudioUnit as? VintageCompressorAudioUnit)?.kernel.applyParams(slot.fetComp)
            return effect
        case .feedbackNotch:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: FeedbackNotchAudioUnit.componentDescription)
            (effect.auAudioUnit as? FeedbackNotchAudioUnit)?.kernel.applyParams(slot.feedbackNotch)
            return effect
        case .pitchGuide:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: PitchGuideAudioUnit.componentDescription)
            (effect.auAudioUnit as? PitchGuideAudioUnit)?.kernel
                .applyParams(slot.pitchGuide.resolved(songKey: songKey))
            return effect
        case .microDetune:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: MicroDetuneAudioUnit.componentDescription)
            (effect.auAudioUnit as? MicroDetuneAudioUnit)?.kernel.applyParams(slot.microDetune, bpm: songBPM)
            return effect
        case .harmony:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: HarmonyAudioUnit.componentDescription)
            (effect.auAudioUnit as? HarmonyAudioUnit)?.kernel
                .applyParams(slot.harmony.resolved(songKey: songKey))
            return effect
        case .piezoBody:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: PiezoBodyAudioUnit.componentDescription)
            (effect.auAudioUnit as? PiezoBodyAudioUnit)?.kernel.applyParams(slot.piezoBody)
            return effect
        case .tone:
            let effect = AVAudioUnitEffect(
                audioComponentDescription: ToneAudioUnit.componentDescription)
            (effect.auAudioUnit as? ToneAudioUnit)?.kernel
                .applyParams(instrument: slot.tone.instrument, amount: slot.tone.amount)
            return effect
        case .makeRoom:
            // Linked to its key channels by linkMakeRoom once the graph is built
            return AVAudioUnitEffect(audioComponentDescription: MakeRoomAudioUnit.componentDescription)
        case .warmth, .air, .punch, .smartGate:
            let description: AudioComponentDescription = switch type {
            case .air:       OneKnobAudioUnit.airDescription
            case .punch:     OneKnobAudioUnit.punchDescription
            case .smartGate: OneKnobAudioUnit.gateDescription
            default:         OneKnobAudioUnit.warmthDescription
            }
            let effect = AVAudioUnitEffect(audioComponentDescription: description)
            applyOneKnob(slot, to: (effect.auAudioUnit as? OneKnobAudioUnit)?.kernel)
            return effect
        case .screamer, .bossDistOne, .vermin, .horseman:
            let description: AudioComponentDescription = switch type {
            case .bossDistOne: GuitarDriveAudioUnit.bossDistOneDescription
            case .vermin:      GuitarDriveAudioUnit.verminDescription
            case .horseman:    GuitarDriveAudioUnit.horsemanDescription
            default:           GuitarDriveAudioUnit.screamerDescription
            }
            let effect = AVAudioUnitEffect(audioComponentDescription: description)
            applyGuitarDrive(slot, to: (effect.auAudioUnit as? GuitarDriveAudioUnit)?.kernel)
            return effect
        case .ampModel:
            let effect = AVAudioUnitEffect(audioComponentDescription: AmpModelAudioUnit.componentDescription)
            (effect.auAudioUnit as? AmpModelAudioUnit)?.kernel.applyParams(slot.ampModel)
            return effect
        }
    }

    // MARK: - Live parameter application

    /// Applies a macro to a running channel without stopping the engine.
    /// Volume, mute and same-type FX params update live; if any slot's FX type changed,
    /// only this channel is rebuilt.
    func applyMacro(_ macro: ChannelMacro, to channelID: UUID) {
        guard var channel = store.channels.first(where: { $0.id == channelID }) else { return }
        let previousSlots = channel.slots
        channel.slots = macro.slots
        channel.output = macro.output
        channel.volume = macro.volume
        channel.isMuted = macro.isMuted
        store.update(channel)

        updateOutput(of: channel)
        if zip(macro.slots, previousSlots).contains(where: { $0.type != $1.type || $0.auv3 != $1.auv3 }) {
            syncChannel(channelID)
            return
        }

        guard let graph = graphs[channelID] else { return }
        graph.inputMixer.volume = macro.isMuted ? 0 : macro.volume
        for (i, slot) in macro.slots.enumerated() where i < graph.fxNodes.count {
            applySlot(slot, channelID: channelID, slotIndex: i)
        }
        // Make Room or sidechain choices, or a key channel's Tone, may have changed
        linkMakeRoom()
    }

    // MARK: - Make Room links

    /// Points every Make Room at its key channels: each key channel's Tone (which already
    /// splits its signal into Make Room's bands) publishes its band levels to its own
    /// KeyBandTable row (Tones nobody listens to don't), and each Make Room gets those rows
    /// plus the bands that matter to each key. A key channel with no active Tone isn't
    /// heard; the editor says so. Cheap; run after anything that could change who listens.
    func linkMakeRoom() {
        let channels = store.channels
        let listenable = Set(channels.filter { $0.listeningToneIndex != nil }.map(\.id))
        var rows: [UUID: Int] = [:]
        for channel in channels {
            for slot in channel.slots where slot.type == .makeRoom && !slot.isBypassed {
                for key in slot.makeRoom.keyChannels
                where key != channel.id && listenable.contains(key) && rows[key] == nil
                    && rows.count < KeyBandTable.maxKeys {
                    rows[key] = rows.count
                }
            }
        }
        for channel in channels {
            guard let graph = graphs[channel.id] else { continue }
            let listening = channel.listeningToneIndex
            for (i, slot) in channel.slots.enumerated() where slot.type == .tone && i < graph.fxNodes.count {
                guard let tone = ((graph.fxNodes[i] as? AVAudioUnitEffect)?.auAudioUnit
                                  as? ToneAudioUnit)?.kernel else { continue }
                let row = i == listening ? rows[channel.id] ?? -1 : -1
                if tone.keySlot.load(ordering: .relaxed) != row {
                    if row >= 0 { KeyBandTable.clear(key: row) }
                    tone.keySlot.store(row, ordering: .relaxed)
                }
            }
        }
        for channel in channels {
            guard let graph = graphs[channel.id] else { continue }
            for (i, slot) in channel.slots.enumerated()
            where slot.type == .makeRoom && i < graph.fxNodes.count {
                guard let kernel = ((graph.fxNodes[i] as? AVAudioUnitEffect)?.auAudioUnit
                                    as? MakeRoomAudioUnit)?.kernel else { continue }
                let keys = slot.makeRoom.keyChannels.compactMap { key -> (slot: Int, weights: [Float])? in
                    guard key != channel.id, let row = rows[key],
                          let keyChannel = channels.first(where: { $0.id == key }) else { return nil }
                    return (row, MakeRoomParams.bandWeights(for: keyChannel.toneInstrument))
                }
                kernel.apply(maxCutDB: slot.makeRoom.amount.maxCutDB,
                             keys: Array(keys.prefix(MakeRoomKernel.maxKeys)))
            }
        }
        linkSidechains()
    }

    /// Points each compressor with a sidechain at its key channels' rows in
    /// ChannelLevelTable (their packer busses); compressors without one follow themselves
    private func linkSidechains() {
        for channel in store.channels {
            guard let graph = graphs[channel.id] else { continue }
            for (i, slot) in channel.slots.enumerated()
            where (slot.type == .optoComp || slot.type == .fetComp) && i < graph.fxNodes.count {
                guard let kernel = ((graph.fxNodes[i] as? AVAudioUnitEffect)?.auAudioUnit
                                    as? VintageCompressorAudioUnit)?.kernel else { continue }
                let rows = slot.sidechain.enabled
                    ? slot.sidechain.keyChannels.filter { $0 != channel.id }.compactMap { packerBus[$0] }
                    : []
                kernel.applySidechain(rows: Array(rows.prefix(VintageCompressorKernel.maxKeys)),
                                      post: slot.sidechain.post)
            }
        }
    }

    /// Applies one slot's settings to the running graph (OSC control, live edits). Bypass
    /// flips the node's bypass; a slot built while bypassed has no node, so un-bypassing
    /// it asks for a restart.
    func applySlot(_ slot: ChannelFXSlot, channelID: UUID, slotIndex: Int) {
        guard let graph = graphs[channelID], graph.fxNodes.indices.contains(slotIndex) else { return }
        guard let node = graph.fxNodes[slotIndex] else {
            if slot.type != nil || slot.auv3 != nil { syncChannel(channelID) }
            return
        }
        applySlotParams(slot, to: node)
        // Make Room and sidechains read other channels; a Tone sets what its channel needs room in
        if let type = slot.type, [.makeRoom, .tone, .optoComp, .fetComp].contains(type) { linkMakeRoom() }
    }

    /// The running AU in a channel's slot, for live editing, ring-out and meters.
    /// Works for both built-in (AVAudioUnitEffect) and third-party AUv3 (AVAudioUnit) nodes.
    func liveAudioUnit(channelID: UUID, slotIndex: Int) -> AUAudioUnit? {
        guard let nodes = graphs[channelID]?.fxNodes, nodes.indices.contains(slotIndex) else { return nil }
        if let effect = nodes[slotIndex] as? AVAudioUnitEffect { return effect.auAudioUnit }
        if let unit = nodes[slotIndex] as? AVAudioUnit { return unit.auAudioUnit }
        return nil
    }

    /// A song loaded (or its transpose changed): retarget every Pitch Guide and Harmony following the song key
    func followSongKey(_ key: MusicalKey?) {
        loadedSongKey = key
        keyIsManual = false
        applyKey(key)
    }

    /// Routing tab: play in this key until it's cleared or a song is loaded
    func setManualKey(_ key: MusicalKey) {
        keyIsManual = true
        applyKey(key)
    }

    /// Routing tab: back to the loaded song's key (or none)
    func clearManualKey() {
        keyIsManual = false
        applyKey(loadedSongKey)
    }

    private func applyKey(_ key: MusicalKey?) {
        guard key != songKey else { return }
        songKey = key
        for channel in store.channels {
            guard let graph = graphs[channel.id] else { continue }
            for (i, slot) in channel.slots.enumerated()
            where i < graph.fxNodes.count
                && ((slot.type == .pitchGuide && slot.pitchGuide.songKeyDrive)
                    || (slot.type == .harmony && slot.harmony.songKeyDrive)) {
                applySlotParams(slot, to: graph.fxNodes[i])
            }
        }
    }

    /// A song loaded: retime every tempo-synced effect to its tempo
    func followSongTempo(_ bpm: Int?) {
        loadedSongBPM = bpm
        bpmIsManual = false
        applyTempo(bpm)
    }

    /// Routing tab: play at this tempo until it's cleared or a song is loaded
    func setManualBPM(_ bpm: Int) {
        bpmIsManual = true
        applyTempo(TapTempo.clamp(bpm))
    }

    /// Routing tab: back to the loaded song's tempo (or none)
    func clearManualBPM() {
        bpmIsManual = false
        applyTempo(loadedSongBPM)
    }

    private func applyTempo(_ bpm: Int?) {
        guard bpm != songBPM else { return }
        songBPM = bpm
        for channel in store.channels {
            guard let graph = graphs[channel.id] else { continue }
            for (i, slot) in channel.slots.enumerated() where i < graph.fxNodes.count {
                let synced = switch slot.type {
                case .microDetune: slot.microDetune.tempoSync
                case .delay:       slot.delay.bpmSync
                case .reverb:      slot.reverb.preDelaySync
                default:           false
                }
                if synced { applySlotParams(slot, to: graph.fxNodes[i]) }
            }
        }
    }

    func applyVolume(of channel: AudioChannel) {
        graphs[channel.id]?.inputMixer.volume = channel.isMuted ? 0 : channel.volume
    }

    // MARK: - Snippet Recorder support

    /// Stereo format used inside the FX graph — matches what the recorder should capture.
    var snippetFormat: AVAudioFormat? { graphFormat }

    /// Installs a tap on the pre-FX gain mixer for a channel. Block runs on the audio thread.
    func installSnippetTap(on channelID: UUID, format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) {
        graphs[channelID]?.inputMixer.installTap(onBus: 0, bufferSize: 4096, format: format, block: block)
    }

    func removeSnippetTap(from channelID: UUID) {
        graphs[channelID]?.inputMixer.removeTap(onBus: 0)
    }

    func installOutputTap(on channelID: UUID, format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) {
        graphs[channelID]?.outputMixer.installTap(onBus: 0, bufferSize: 4096, format: format, block: block)
    }

    func removeOutputTap(from channelID: UUID) {
        graphs[channelID]?.outputMixer.removeTap(onBus: 0)
    }

    /// Attaches a player node to the engine and connects it to the channel's loopMixer bus 1.
    func attachAndConnectLoopPlayer(_ player: AVAudioPlayerNode, to channelID: UUID) -> Bool {
        guard let eng = engine,
              let loopMixer = graphs[channelID]?.loopMixer,
              let format = graphFormat else { return false }
        eng.attach(player)
        eng.connect(player, to: loopMixer, fromBus: 0, toBus: 1, format: format)
        return true
    }

    func disconnectLoopPlayer(_ player: AVAudioPlayerNode, from channelID: UUID) {
        guard let eng = engine else { return }
        eng.disconnectNodeOutput(player)
        eng.detach(player)
    }

    func muteForLoop(channelID: UUID) {
        graphs[channelID]?.inputMixer.volume = 0
    }

    func unmuteAfterLoop(channelID: UUID) {
        guard let channel = store.channels.first(where: { $0.id == channelID }) else { return }
        graphs[channelID]?.inputMixer.volume = channel.isMuted ? 0 : channel.volume
    }

    // MARK: - Level meters (audio thread → main thread)

    /// Pre-FX input level from the interface for this channel (dBFS, -120 when stopped)
    func channelInputLevel(id: UUID) -> Float {
        guard let picker = graphs[id]?.picker,
              let sel = (picker.auAudioUnit as? InputPickerAudioUnit)?.selection else { return -120 }
        return Float(bitPattern: sel.levelBits.load(ordering: .relaxed))
    }

    /// Post-FX output level going to the interface output for this channel (dBFS, -120 when stopped)
    func channelOutputLevel(id: UUID) -> Float {
        guard let bus = packerBus[id],
              let routes = (packer?.auAudioUnit as? OutputPackerAudioUnit)?.routes else { return -120 }
        return routes.level(bus)
    }

    /// What one channel adds on top of the interface's round trip, in ms: Pitch Guide's
    /// grains (the lead voice) and any third-party plugin's reported latency. Bypassed
    /// effects add nothing. nil when audio is off.
    func channelEffectLatencyMs(id: UUID) -> (total: Double, pitchGuide: Double)? {
        guard isRunning, let graph = graphs[id],
              let channel = store.channels.first(where: { $0.id == id }) else { return nil }
        var total = 0.0, pitchGuide = 0.0
        for (i, slot) in channel.slots.enumerated() where i < graph.fxNodes.count && !slot.isBypassed {
            guard let node = graph.fxNodes[i] else { continue }
            let unit = (node as? AVAudioUnit)?.auAudioUnit
            if let pg = unit as? PitchGuideAudioUnit {
                let ms = Double(Float(bitPattern: pg.kernel.latencyMsBits.load(ordering: .relaxed)))
                pitchGuide += ms
                total += ms
            } else if slot.auv3 != nil, let unit {
                total += unit.latency * 1000
            }
        }
        return (total, pitchGuide)
    }

    /// Maker code of the app's own effects ('MSLS')
    static let inHouseManufacturer: OSType = 0x4D534C53

    /// Bypasses a built-in effect so the voice passes straight through. The app's own effects
    /// pass their input through themselves when their flag is set, so only that flag is
    /// touched: the engine's own bypass (AVAudioUnitEffect.bypass) can leave such an effect
    /// sending silence, which muted the whole channel. Apple's EQ keeps the engine's bypass.
    static func setBypass(_ on: Bool, on node: AVAudioNode) {
        guard let effect = node as? AVAudioUnitEffect else { return }
        if effect.auAudioUnit.componentDescription.componentManufacturer == inHouseManufacturer {
            if effect.bypass { effect.bypass = false }
            effect.auAudioUnit.shouldBypassEffect = on
        } else {
            effect.bypass = on
        }
    }

    private func applySlotParams(_ slot: ChannelFXSlot, to node: AVAudioNode?) {
        guard let node else { return }
        // AUv3 plugins manage their own state; only bypass is controlled from outside
        if slot.auv3 != nil {
            if let effect = node as? AVAudioUnitEffect { effect.bypass = slot.isBypassed }
            else { (node as? AVAudioUnit)?.auAudioUnit.shouldBypassEffect = slot.isBypassed }
            return
        }
        Self.setBypass(slot.isBypassed, on: node)
        switch slot.type {
        case .gain:
            if let m = node as? AVAudioMixerNode {
                m.volume = slot.isBypassed ? 1 : slot.gain.volume
                m.pan = slot.isBypassed ? 0 : slot.gain.pan
            }
        case .eq3Band:
            if let eq = node as? AVAudioUnitEQ { applyEQ(slot.eq, to: eq) }
        case .reverb:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? ReverbAudioUnit)?
                .kernel.applyParams(slot.reverb.synced(bpm: songBPM))
        case .delay:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? DelayAudioUnit)?
                .kernel.applyParams(slot.delay.synced(bpm: songBPM))
        case .levelRider:
            if let effect = node as? AVAudioUnitEffect,
               let au = effect.auAudioUnit as? LevelRiderAudioUnit {
                au.kernel.applyParams(slot.levelRider)
            }
        case .optoComp:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? VintageCompressorAudioUnit)?
                .kernel.applyParams(slot.optoComp)
        case .fetComp:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? VintageCompressorAudioUnit)?
                .kernel.applyParams(slot.fetComp)
        case .feedbackNotch:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? FeedbackNotchAudioUnit)?
                .kernel.applyParams(slot.feedbackNotch)
        case .pitchGuide:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? PitchGuideAudioUnit)?
                .kernel.applyParams(slot.pitchGuide.resolved(songKey: songKey))
        case .microDetune:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? MicroDetuneAudioUnit)?
                .kernel.applyParams(slot.microDetune, bpm: songBPM)
        case .harmony:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? HarmonyAudioUnit)?
                .kernel.applyParams(slot.harmony.resolved(songKey: songKey))
        case .piezoBody:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? PiezoBodyAudioUnit)?
                .kernel.applyParams(slot.piezoBody)
        case .tone:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? ToneAudioUnit)?
                .kernel.applyParams(instrument: slot.tone.instrument, amount: slot.tone.amount)
        case .warmth, .air, .punch, .smartGate:
            applyOneKnob(slot, to: ((node as? AVAudioUnitEffect)?.auAudioUnit as? OneKnobAudioUnit)?.kernel)
        case .screamer, .bossDistOne, .vermin, .horseman:
            applyGuitarDrive(slot, to: ((node as? AVAudioUnitEffect)?.auAudioUnit as? GuitarDriveAudioUnit)?.kernel)
        case .ampModel:
            ((node as? AVAudioUnitEffect)?.auAudioUnit as? AmpModelAudioUnit)?
                .kernel.applyParams(slot.ampModel)
        case .makeRoom:
            break   // needs the other channels: linkMakeRoom
        case nil:
            break
        }
    }

    // MARK: - FX parameter helpers

    private func applyOneKnob(_ slot: ChannelFXSlot, to kernel: OneKnobKernel?) {
        guard let kernel else { return }
        switch slot.type {
        case .warmth:    kernel.applyParams(slot.warmth)
        case .air:       kernel.applyParams(slot.air)
        case .punch:     kernel.applyParams(slot.punch)
        case .smartGate: kernel.applyParams(slot.smartGate)
        default:         break
        }
    }

    private func applyGuitarDrive(_ slot: ChannelFXSlot, to kernel: GuitarDriveKernel?) {
        guard let kernel else { return }
        switch slot.type {
        case .screamer:    kernel.applyParams(slot.screamer)
        case .bossDistOne: kernel.applyParams(slot.bossDistOne)
        case .vermin:      kernel.applyParams(slot.vermin)
        case .horseman:    kernel.applyParams(slot.horseman)
        default:           break
        }
    }

    private func applyEQ(_ p: EQ3BandParams, to eq: AVAudioUnitEQ) {
        let b = eq.bands
        b[0].filterType = .lowShelf;   b[0].frequency = p.lowShelfFrequency
        b[0].gain = p.lowShelfGain;    b[0].bypass = false
        b[1].filterType = .parametric; b[1].frequency = p.midFrequency
        b[1].gain = p.midGain;         b[1].bandwidth = p.midBandwidth; b[1].bypass = false
        b[2].filterType = .highShelf;  b[2].frequency = p.highShelfFrequency
        b[2].gain = p.highShelfGain;   b[2].bypass = false
    }

}

// MARK: - Supporting types

private struct ChannelGraph {
    let picker: AVAudioUnitEffect
    let inputMixer: AVAudioMixerNode
    let loopMixer: AVAudioMixerNode    // pre-FX injection point for snippet loopback
    let outputMixer: AVAudioMixerNode  // post-FX tap point for armed-channel recording
    var fxNodes: [AVAudioNode?]
}

enum RoutingError: LocalizedError {
    case noOutput
    var errorDescription: String? { "No audio output available." }
}
