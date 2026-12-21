//
//  TapTempo.swift
//  Midi Set List
//
//  Tap a button in time with the music to set the tempo the effects follow.
//

import Foundation

struct TapTempo {
    /// Tempos the Routing tab offers, typed or tapped
    static let range = 30...300
    /// A gap longer than this starts a new count, so a stray tap never drags the tempo
    static let resetGap: TimeInterval = 2.0
    /// Only the last few taps count, so the tempo settles fast when the song changes
    static let maxTaps = 6

    private(set) var taps: [TimeInterval] = []

    static func clamp(_ bpm: Int) -> Int { min(range.upperBound, max(range.lowerBound, bpm)) }

    /// Records a tap at `time` (seconds). Returns the tempo once two taps are in.
    mutating func tap(at time: TimeInterval) -> Int? {
        if let last = taps.last, time - last > Self.resetGap || time <= last { taps = [] }
        taps.append(time)
        if taps.count > Self.maxTaps { taps.removeFirst(taps.count - Self.maxTaps) }
        guard taps.count >= 2, let first = taps.first, let last = taps.last else { return nil }
        let beat = (last - first) / Double(taps.count - 1)
        guard beat > 0 else { return nil }
        return Self.clamp(Int((60 / beat).rounded()))
    }

    mutating func reset() { taps = [] }
}
