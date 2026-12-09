//
//  SnippetRecorder.swift
//  Midi Set List
//
//  Records pre-FX audio from a channel and loops it indefinitely so the user can
//  fine-tune FX settings against a repeatable reference signal. When a channel is
//  armed, it also captures a post-FX copy (via the outputMixer tap) that can be
//  exported for comparison.
//
//  Multi-channel: arming channels groups them — starting a recording on any armed
//  channel starts all armed channels simultaneously at the same duration.
//
//  The captured AVAudioPCMBuffer survives engine restarts; active loopers reconnect
//  automatically after a channel rebuild.
//

import AVFoundation
import Observation

// MARK: - Mutable capture state (accessed from both audio and main threads)

private final class RecordingCapture: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    let targetFrameCount: AVAudioFrameCount
    let channelCount: Int

    // Written only from the audio thread, read from main thread (display only — race is benign)
    private(set) var framesWritten: AVAudioFrameCount = 0

    init(format: AVAudioFormat, duration: TimeInterval) {
        let frames = AVAudioFrameCount(max(1, format.sampleRate * duration))
        self.buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        self.buffer.frameLength = 0
        self.targetFrameCount = frames
        self.channelCount = Int(format.channelCount)
    }

    /// Called from the audio thread. Returns progress 0–1 and fires completion when full.
    func append(from tapBuffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) -> Double {
        let remaining = targetFrameCount - framesWritten
        guard remaining > 0 else { return 1.0 }
        let toCopy = min(tapBuffer.frameLength, remaining)
        if let src = tapBuffer.floatChannelData, let dst = buffer.floatChannelData {
            for ch in 0..<channelCount {
                memcpy(dst[ch].advanced(by: Int(framesWritten)),
                       src[ch],
                       Int(toCopy) * MemoryLayout<Float>.size)
            }
        }
        framesWritten += toCopy
        buffer.frameLength = framesWritten
        if framesWritten >= targetFrameCount { completion() }
        return Double(framesWritten) / Double(targetFrameCount)
    }

    var progress: Double { Double(framesWritten) / Double(targetFrameCount) }
}

// MARK: - SnippetRecorder

@Observable
@MainActor
final class SnippetRecorder {
    static let shared = SnippetRecorder()

    enum State: Equatable {
        case idle
        case recording(progress: Double)
        case looping
    }

    private(set) var states: [UUID: State] = [:]
    /// Which channels are armed for simultaneous recording + post-FX capture
    private(set) var armedChannels: Set<UUID> = []

    private var preBuffers: [UUID: AVAudioPCMBuffer] = [:]    // pre-FX (loopable)
    private var postBuffers: [UUID: AVAudioPCMBuffer] = [:]   // post-FX (export only)
    private var preFXURLCache: [UUID: URL] = [:]              // one temp file per recording
    private var postFXURLCache: [UUID: URL] = [:]
    private var captures: [UUID: RecordingCapture] = [:]
    private var postCaptures: [UUID: RecordingCapture] = [:]
    private var playerNodes: [UUID: AVAudioPlayerNode] = [:]

    private let engine = AudioRoutingEngine.shared

    private init() {}

    func state(for id: UUID) -> State { states[id] ?? .idle }
    func hasRecording(for id: UUID) -> Bool { preBuffers[id] != nil }
    func hasPostRecording(for id: UUID) -> Bool { postBuffers[id] != nil }
    func isArmed(_ id: UUID) -> Bool { armedChannels.contains(id) }

    // MARK: - Arm

    func toggleArm(_ id: UUID) {
        if armedChannels.contains(id) { armedChannels.remove(id) } else { armedChannels.insert(id) }
    }
    func arm(_ id: UUID)    { armedChannels.insert(id) }
    func disarm(_ id: UUID) { armedChannels.remove(id) }
    func armAll(_ ids: [UUID]) { ids.forEach { armedChannels.insert($0) } }

    // MARK: - Recording

    /// Single-channel capture for the soundcheck loop workflow.
    /// Always records just this channel; ignores arm grouping.
    func startLoopCapture(channelID: UUID, duration: TimeInterval) {
        startSingle(channelID, duration: duration)
    }

    /// Starts recording on `channelID`. If that channel is armed, all other armed
    /// channels also start simultaneously at the same duration.
    func startRecording(channelID: UUID, duration: TimeInterval) {
        let ids: Set<UUID> = armedChannels.contains(channelID)
            ? armedChannels
            : [channelID]
        for id in ids { startSingle(id, duration: duration) }
    }

    /// Starts recording on all currently armed channels simultaneously.
    func startRecordingAllArmed(duration: TimeInterval) {
        for id in armedChannels { startSingle(id, duration: duration) }
    }

    /// Stops all channels that are currently recording.
    func stopAllRecording() {
        let active = Array(states.keys.filter {
            if case .recording = states[$0] ?? .idle { return true }
            return false
        })
        for id in active { finishEarly(id) }
    }

    func stopRecordingEarly(channelID: UUID) {
        // Stop the whole armed group if this channel is part of one
        let ids: Set<UUID> = armedChannels.contains(channelID)
            ? armedChannels.filter { states[$0].map { if case .recording = $0 { return true }; return false } ?? false }
            : [channelID]
        for id in ids { finishEarly(id) }
    }

    private func startSingle(_ channelID: UUID, duration: TimeInterval) {
        stopAny(channelID: channelID)
        guard engine.isRunning, let format = engine.snippetFormat else { return }

        // Pre-FX tap (always)
        let preCapture = RecordingCapture(format: format, duration: duration)
        captures[channelID] = preCapture
        states[channelID] = .recording(progress: 0)
        engine.installSnippetTap(on: channelID, format: format) { [weak self, weak preCapture] tapBuffer, _ in
            guard let preCapture else { return }
            let prog = preCapture.append(from: tapBuffer) {
                Task { @MainActor [weak self] in self?.finishRecording(channelID: channelID) }
            }
            Task { @MainActor [weak self] in
                guard let self, case .recording = self.states[channelID] else { return }
                self.states[channelID] = .recording(progress: prog)
            }
        }

        // Post-FX tap (only when armed)
        if armedChannels.contains(channelID) {
            let postCapture = RecordingCapture(format: format, duration: duration)
            postCaptures[channelID] = postCapture
            engine.installOutputTap(on: channelID, format: format) { [weak postCapture] tapBuffer, _ in
                guard let postCapture else { return }
                let _ = postCapture.append(from: tapBuffer) {}
            }
        }
    }

    private func finishEarly(_ channelID: UUID) {
        guard case .recording = states[channelID] else { return }
        engine.removeSnippetTap(from: channelID)
        engine.removeOutputTap(from: channelID)
        if let c = captures.removeValue(forKey: channelID), c.buffer.frameLength > 0 {
            preBuffers[channelID] = c.buffer
        }
        if let c = postCaptures.removeValue(forKey: channelID), c.buffer.frameLength > 0 {
            postBuffers[channelID] = c.buffer
        }
        states[channelID] = .idle
    }

    private func finishRecording(channelID: UUID) {
        engine.removeSnippetTap(from: channelID)
        engine.removeOutputTap(from: channelID)
        if let c = captures.removeValue(forKey: channelID) { preBuffers[channelID] = c.buffer }
        if let c = postCaptures.removeValue(forKey: channelID) { postBuffers[channelID] = c.buffer }
        states[channelID] = .idle
    }

    // MARK: - Looping

    func startLooping(channelID: UUID) {
        guard let buffer = preBuffers[channelID], engine.isRunning else { return }
        stopAny(channelID: channelID)
        let player = AVAudioPlayerNode()
        guard engine.attachAndConnectLoopPlayer(player, to: channelID) else { return }
        playerNodes[channelID] = player
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.play()
        engine.muteForLoop(channelID: channelID)
        states[channelID] = .looping
    }

    func stopLooping(channelID: UUID) {
        guard case .looping = states[channelID] else { return }
        if let player = playerNodes.removeValue(forKey: channelID) {
            player.stop()
            engine.disconnectLoopPlayer(player, from: channelID)
        }
        engine.unmuteAfterLoop(channelID: channelID)
        states[channelID] = .idle
    }

    func clearRecording(channelID: UUID) {
        stopAny(channelID: channelID)
        preBuffers.removeValue(forKey: channelID)
        postBuffers.removeValue(forKey: channelID)
        preFXURLCache.removeValue(forKey: channelID)
        postFXURLCache.removeValue(forKey: channelID)
    }

    // MARK: - File export

    /// Returns (or lazily creates) a temp .wav for the pre-FX recording. Cached so
    /// repeated calls from SwiftUI renders don't produce duplicate files.
    func exportPreFXURL(channelID: UUID) -> URL? {
        if let cached = preFXURLCache[channelID] { return cached }
        guard let buf = preBuffers[channelID], let url = writeToTemp(buf, name: "pre-fx") else { return nil }
        preFXURLCache[channelID] = url
        return url
    }

    /// Returns (or lazily creates) a temp .wav for the post-FX recording. Cached so
    /// repeated calls from SwiftUI renders don't produce duplicate files.
    func exportPostFXURL(channelID: UUID) -> URL? {
        if let cached = postFXURLCache[channelID] { return cached }
        guard let buf = postBuffers[channelID], let url = writeToTemp(buf, name: "post-fx") else { return nil }
        postFXURLCache[channelID] = url
        return url
    }

    private func writeToTemp(_ buffer: AVAudioPCMBuffer, name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6)).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: buffer.format.sampleRate,
            AVNumberOfChannelsKey: buffer.format.channelCount,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        guard let file = try? AVAudioFile(forWriting: url, settings: settings) else { return nil }
        try? file.write(from: buffer)
        return url
    }

    // MARK: - Engine rebuild

    func engineDidRebuild() {
        playerNodes = [:]

        for id in captures.keys {
            engine.removeOutputTap(from: id)
            states[id] = .idle
        }
        captures = [:]
        postCaptures = [:]

        let loopingIDs = states.compactMap { id, state -> UUID? in
            if case .looping = state { return id } else { return nil }
        }
        for id in loopingIDs {
            guard let buffer = preBuffers[id] else { states[id] = .idle; continue }
            let player = AVAudioPlayerNode()
            guard engine.attachAndConnectLoopPlayer(player, to: id) else {
                states[id] = .idle
                continue
            }
            playerNodes[id] = player
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            engine.muteForLoop(channelID: id)
        }
    }

    // MARK: - Internal

    private func stopAny(channelID: UUID) {
        switch states[channelID] ?? .idle {
        case .recording:
            engine.removeSnippetTap(from: channelID)
            engine.removeOutputTap(from: channelID)
            captures.removeValue(forKey: channelID)
            postCaptures.removeValue(forKey: channelID)
            states[channelID] = .idle
        case .looping:
            stopLooping(channelID: channelID)
        case .idle:
            break
        }
    }
}
