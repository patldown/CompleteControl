//
//  SnippetRecorder.swift
//  Midi Set List
//
//  Records a short pre-FX audio snippet from a channel and loops it indefinitely
//  so the user can fine-tune FX settings against a repeatable reference signal.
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

    private var buffers: [UUID: AVAudioPCMBuffer] = [:]
    private var captures: [UUID: RecordingCapture] = [:]
    private var playerNodes: [UUID: AVAudioPlayerNode] = [:]

    private let engine = AudioRoutingEngine.shared

    private init() {}

    func state(for id: UUID) -> State { states[id] ?? .idle }
    func hasRecording(for id: UUID) -> Bool { buffers[id] != nil }

    // MARK: - Recording

    func startRecording(channelID: UUID, duration: TimeInterval) {
        stopAny(channelID: channelID)
        guard engine.isRunning, let format = engine.snippetFormat else { return }

        let capture = RecordingCapture(format: format, duration: duration)
        captures[channelID] = capture
        states[channelID] = .recording(progress: 0)

        engine.installSnippetTap(on: channelID, format: format) { [weak self, weak capture] tapBuffer, _ in
            guard let capture else { return }
            let _ = capture.append(from: tapBuffer) {
                Task { @MainActor [weak self] in
                    self?.finishRecording(channelID: channelID, capture: capture)
                }
            }
            // Update progress on main actor without blocking the audio thread
            let p = capture.progress
            Task { @MainActor [weak self] in
                guard let self, case .recording = self.states[channelID] else { return }
                self.states[channelID] = .recording(progress: p)
            }
        }
    }

    func stopRecordingEarly(channelID: UUID) {
        guard case .recording = states[channelID] else { return }
        engine.removeSnippetTap(from: channelID)
        if let capture = captures.removeValue(forKey: channelID), capture.buffer.frameLength > 0 {
            buffers[channelID] = capture.buffer
        }
        states[channelID] = .idle
    }

    private func finishRecording(channelID: UUID, capture: RecordingCapture) {
        engine.removeSnippetTap(from: channelID)
        captures.removeValue(forKey: channelID)
        buffers[channelID] = capture.buffer
        states[channelID] = .idle
    }

    // MARK: - Looping

    func startLooping(channelID: UUID) {
        guard let buffer = buffers[channelID], engine.isRunning else { return }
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
        buffers.removeValue(forKey: channelID)
    }

    // MARK: - Engine rebuild

    /// Called by AudioRoutingEngine after every full engine restart.
    /// Active loopers reconnect to the new graph; recordings in progress are cancelled.
    func engineDidRebuild() {
        playerNodes = [:]  // all old AVAudioPlayerNodes are invalid after engine restart

        // Cancel any in-progress recordings
        for id in captures.keys {
            states[id] = .idle
        }
        captures = [:]

        // Reconnect channels that were looping
        let loopingIDs = states.compactMap { id, state -> UUID? in
            if case .looping = state { return id } else { return nil }
        }
        for id in loopingIDs {
            guard let buffer = buffers[id] else { states[id] = .idle; continue }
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
            captures.removeValue(forKey: channelID)
            states[channelID] = .idle
        case .looping:
            stopLooping(channelID: channelID)
        case .idle:
            break
        }
    }
}
