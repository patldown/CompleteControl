//
//  UserPreferences.swift
//  Midi Set List
//
//  Per-person performance settings. Each chart — a song's own, or one of its parts —
//  remembers, for each person, whether they last read its lyrics or sheet music and at
//  what scroll speed. (A song's own chart shares the song's ID, so memory from before
//  parts existed carries over.) A Settings override
//  can show one view everywhere without erasing that memory. Stored in iCloud
//  key-value storage, which belongs to the signed-in Apple ID, so each person keeps
//  their own even when song data is shared. UserDefaults mirrors every value, so it
//  all works on this device when iCloud is unavailable or not set up.
//

import Combine
import Foundation

/// What the Perform screen shows below the snapshots
enum PerformChartMode: String, CaseIterable, Identifiable {
    case lyrics
    case sheetMusic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .lyrics: "Lyrics"
        case .sheetMusic: "Sheet Music"
        }
    }

    var systemImage: String {
        switch self {
        case .lyrics: "text.alignleft"
        case .sheetMusic: "music.note.list"
        }
    }
}

/// What one person last used on one song
struct SongPerformanceMemory: Codable, Equatable {
    var chartMode: PerformChartMode?
    var lyricsScrollSpeed: Double?
    var sheetMusicScrollSpeed: Double?
}

extension PerformChartMode: Codable {}

final class UserPreferences: ObservableObject {
    static let shared = UserPreferences()

    // Keys match the old @AppStorage keys, so existing settings carry over
    private enum Key {
        static let lastChartMode = "performChartMode"
        static let chartModeOverride = "performChartModeOverride"
        static let songMemory = "performSongMemory"
        static let lyricsScrollSpeed = "performLyricsScrollSpeed"
        static let sheetMusicScrollSpeed = "performSheetMusicScrollSpeed"
        static let lyricsLeadInLines = "lyricsLeadInLines"
        static let lyricsTextScale = "lyricsTextScale"
        static let lyricsHideChords = "lyricsHideChords"
        static let metronomeSound = "metronomeSound"
        static let metronomeVolume = "metronomeVolume"
        static let metronomeAutoStart = "metronomeAutoStart"
        static let metronomeCountInOnly = "metronomeCountInOnly"
        static let metronomeOutputBus = "metronomeOutputBus"
        static let metronomeOutputMono = "metronomeOutputMono"
        static let metronomeMonoChannel = "metronomeMonoChannel"
        static let appleMusicOutputBus = "appleMusicOutputBus"
        static let appleMusicOutputMono = "appleMusicOutputMono"
        static let appleMusicMonoChannel = "appleMusicMonoChannel"
    }

    static let scrollSpeedRange: ClosedRange<Double> = 5...100
    static let leadInLinesRange = 0...10
    /// Lyrics size relative to the size that fits the longest line (1 = fits exactly)
    static let lyricsTextScaleRange: ClosedRange<Double> = 0.5...2.5
    static let lyricsTextScaleStep = 0.1

    /// Settings override: show this view on every song that has it. Nil = each song
    /// shows what this person last used on it. Turning it off brings those back untouched.
    @Published var chartModeOverride: PerformChartMode? {
        didSet {
            store(chartModeOverride?.rawValue ?? "", Key.chartModeOverride)
            visitChartModes = [:]
        }
    }
    /// Each chart's last view and speeds, for this person, keyed by chart (song or part) ID
    @Published private(set) var songMemory: [UUID: SongPerformanceMemory] = [:] {
        didSet { storeSongMemory() }
    }
    /// The view last picked on any song — the starting point for songs not played yet
    @Published private(set) var lastChartMode: PerformChartMode {
        didSet { store(lastChartMode.rawValue, Key.lastChartMode) }
    }
    /// Starting speeds for songs this person hasn't set a speed on yet
    @Published var lyricsScrollSpeed: Double {
        didSet { store(lyricsScrollSpeed, Key.lyricsScrollSpeed) }
    }
    @Published var sheetMusicScrollSpeed: Double {
        didSet { store(sheetMusicScrollSpeed, Key.sheetMusicScrollSpeed) }
    }
    /// Blank lines above a song's lyrics
    @Published var lyricsLeadInLines: Int {
        didSet { store(lyricsLeadInLines, Key.lyricsLeadInLines) }
    }
    /// Lyrics start at the largest size that fits the longest line without wrapping; this
    /// person's size up or down from there, used everywhere lyrics are performed
    @Published var lyricsTextScale: Double {
        didSet { store(lyricsTextScale, Key.lyricsTextScale) }
    }
    /// Show just the words: chord lines and inline [G] chords are hidden (for singers)
    @Published var lyricsHideChords: Bool {
        didSet { store(lyricsHideChords, Key.lyricsHideChords) }
    }
    /// Metronome: play the click (off = the beat display only)
    @Published var metronomeSound: Bool {
        didSet { store(metronomeSound, Key.metronomeSound) }
    }
    @Published var metronomeVolume: Double {
        didSet { store(metronomeVolume, Key.metronomeVolume) }
    }
    /// Start the click when a song marked Click Track loads in Perform
    @Published var metronomeAutoStart: Bool {
        didSet { store(metronomeAutoStart, Key.metronomeAutoStart) }
    }
    /// On those songs, play one bar to count in, then stop
    @Published var metronomeCountInOnly: Bool {
        didSet { store(metronomeCountInOnly, Key.metronomeCountInOnly) }
    }
    /// Output channel pair for the click: 0 = default (Ch 1-2 via main mixer),
    /// 1 = Ch 3-4, 2 = Ch 5-6, etc. Falls back to default when the interface
    /// doesn't have enough channels.
    @Published var metronomeOutputBus: Int {
        didSet { store(metronomeOutputBus, Key.metronomeOutputBus) }
    }
    /// Click on one output instead of a pair (common for an in-ear mix send)
    @Published var metronomeOutputMono: Bool {
        didSet { store(metronomeOutputMono, Key.metronomeOutputMono) }
    }
    /// The output (0-based) used when the click is mono
    @Published var metronomeMonoChannel: Int {
        didSet { store(metronomeMonoChannel, Key.metronomeMonoChannel) }
    }

    /// The click's output as a route: a stereo pair (metronomeOutputBus) or one output
    var metronomeOutput: OutputRoute {
        get {
            metronomeOutputMono ? OutputRoute(channel: metronomeMonoChannel, stereo: false)
                                : OutputRoute(channel: metronomeOutputBus * 2, stereo: true)
        }
        set {
            if newValue.stereo {
                metronomeOutputMono = false
                metronomeOutputBus = newValue.channel / 2
            } else {
                metronomeOutputMono = true
                metronomeMonoChannel = newValue.channel
            }
        }
    }

    @Published var appleMusicOutputBus: Int {
        didSet { store(appleMusicOutputBus, Key.appleMusicOutputBus) }
    }
    @Published var appleMusicOutputMono: Bool {
        didSet { store(appleMusicOutputMono, Key.appleMusicOutputMono) }
    }
    @Published var appleMusicMonoChannel: Int {
        didSet { store(appleMusicMonoChannel, Key.appleMusicMonoChannel) }
    }

    /// The Apple Music output as a route: a stereo pair or one output
    var appleMusicOutput: OutputRoute {
        get {
            appleMusicOutputMono ? OutputRoute(channel: appleMusicMonoChannel, stereo: false)
                                 : OutputRoute(channel: appleMusicOutputBus * 2, stereo: true)
        }
        set {
            if newValue.stereo {
                appleMusicOutputMono = false
                appleMusicOutputBus = newValue.channel / 2
            } else {
                appleMusicOutputMono = true
                appleMusicMonoChannel = newValue.channel
            }
        }
    }

    /// Views picked on Perform while the override is on: kept for this visit only, so the
    /// per-song memory stays exactly as it was
    @Published private var visitChartModes: [UUID: PerformChartMode] = [:]

    private let cloud = NSUbiquitousKeyValueStore.default
    private let local = UserDefaults.standard
    private var isApplyingCloudChange = false
    private var cancellable: AnyCancellable?

    private init() {
        chartModeOverride = nil
        lastChartMode = .lyrics
        lyricsScrollSpeed = 20
        sheetMusicScrollSpeed = 20
        lyricsLeadInLines = 5
        lyricsTextScale = 1
        lyricsHideChords = false
        metronomeSound = true
        metronomeVolume = 0.8
        metronomeAutoStart = true
        metronomeCountInOnly = false
        metronomeOutputBus = 0
        metronomeOutputMono = false
        metronomeMonoChannel = 0
        appleMusicOutputBus = 0
        appleMusicOutputMono = false
        appleMusicMonoChannel = 0
        load()

        cancellable = NotificationCenter.default
            .publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.load() }
        cloud.synchronize()
    }

    // MARK: View per song

    /// The view to show for a song: the override if on, else this person's last choice on
    /// this song, else their most recent choice anywhere. Songs with only one kind show that.
    func chartMode(for song: any ChartSource) -> PerformChartMode? {
        guard song.hasLyricsText && song.hasSheetMusic else { return song.chartMode(preferred: .lyrics) }
        if let override = chartModeOverride {
            return visitChartModes[song.id] ?? override
        }
        return songMemory[song.id]?.chartMode ?? lastChartMode
    }

    func setChartMode(_ mode: PerformChartMode, for song: any ChartSource) {
        if chartModeOverride != nil {
            visitChartModes[song.id] = mode
        } else {
            songMemory[song.id, default: SongPerformanceMemory()].chartMode = mode
            lastChartMode = mode
        }
    }

    /// True when the override is deciding this song's view
    func isOverriding(_ song: any ChartSource) -> Bool {
        chartModeOverride != nil && song.hasLyricsText && song.hasSheetMusic
    }

    // MARK: Speed per song

    func scrollSpeed(for mode: PerformChartMode, song: any ChartSource) -> Double {
        let memory = songMemory[song.id]
        switch mode {
        case .lyrics: return memory?.lyricsScrollSpeed ?? lyricsScrollSpeed
        case .sheetMusic: return memory?.sheetMusicScrollSpeed ?? sheetMusicScrollSpeed
        }
    }

    func setScrollSpeed(_ speed: Double, for mode: PerformChartMode, song: any ChartSource) {
        let clamped = Self.clampSpeed(speed)
        switch mode {
        case .lyrics: songMemory[song.id, default: SongPerformanceMemory()].lyricsScrollSpeed = clamped
        case .sheetMusic: songMemory[song.id, default: SongPerformanceMemory()].sheetMusicScrollSpeed = clamped
        }
    }

    // MARK: Lyrics size

    /// Steps the lyrics size up (+1) or down (-1)
    func stepLyricsTextScale(_ direction: Int) {
        // Rounded to tenths so repeated steps don't drift (1.0, 1.1, 1.2…)
        let stepped = ((lyricsTextScale + Double(direction) * Self.lyricsTextScaleStep) * 10).rounded() / 10
        lyricsTextScale = Self.clampTextScale(stepped)
    }

    static func clampTextScale(_ scale: Double) -> Double {
        min(max(scale, lyricsTextScaleRange.lowerBound), lyricsTextScaleRange.upperBound)
    }

    private static func clampSpeed(_ speed: Double) -> Double {
        min(max(speed, scrollSpeedRange.lowerBound), scrollSpeedRange.upperBound)
    }

    // MARK: Storage

    /// iCloud first (this person's latest choice from any device), then this device
    private func value(_ key: String) -> Any? {
        cloud.object(forKey: key) ?? local.object(forKey: key)
    }

    private func load() {
        isApplyingCloudChange = true
        defer { isApplyingCloudChange = false }
        if let raw = value(Key.chartModeOverride) as? String {
            let override = PerformChartMode(rawValue: raw)
            if override != chartModeOverride { chartModeOverride = override }
        }
        if let raw = value(Key.lastChartMode) as? String, let mode = PerformChartMode(rawValue: raw) {
            lastChartMode = mode
        }
        if let data = value(Key.songMemory) as? Data,
           let decoded = try? JSONDecoder().decode([UUID: SongPerformanceMemory].self, from: data) {
            songMemory = decoded
        }
        if let speed = (value(Key.lyricsScrollSpeed) as? NSNumber)?.doubleValue {
            lyricsScrollSpeed = Self.clampSpeed(speed)
        }
        if let speed = (value(Key.sheetMusicScrollSpeed) as? NSNumber)?.doubleValue {
            sheetMusicScrollSpeed = Self.clampSpeed(speed)
        }
        if let lines = (value(Key.lyricsLeadInLines) as? NSNumber)?.intValue {
            lyricsLeadInLines = min(max(lines, Self.leadInLinesRange.lowerBound), Self.leadInLinesRange.upperBound)
        }
        if let scale = (value(Key.lyricsTextScale) as? NSNumber)?.doubleValue {
            lyricsTextScale = Self.clampTextScale(scale)
        }
        if let hide = (value(Key.lyricsHideChords) as? NSNumber)?.boolValue {
            lyricsHideChords = hide
        }
        if let sound = (value(Key.metronomeSound) as? NSNumber)?.boolValue {
            metronomeSound = sound
        }
        if let volume = (value(Key.metronomeVolume) as? NSNumber)?.doubleValue {
            metronomeVolume = min(max(volume, 0), 1)
        }
        if let auto = (value(Key.metronomeAutoStart) as? NSNumber)?.boolValue {
            metronomeAutoStart = auto
        }
        if let countIn = (value(Key.metronomeCountInOnly) as? NSNumber)?.boolValue {
            metronomeCountInOnly = countIn
        }
        if let bus = (value(Key.metronomeOutputBus) as? NSNumber)?.intValue {
            metronomeOutputBus = max(0, bus)
        }
        if let mono = (value(Key.metronomeOutputMono) as? NSNumber)?.boolValue {
            metronomeOutputMono = mono
        }
        if let channel = (value(Key.metronomeMonoChannel) as? NSNumber)?.intValue {
            metronomeMonoChannel = max(0, channel)
        }
        if let bus = (value(Key.appleMusicOutputBus) as? NSNumber)?.intValue {
            appleMusicOutputBus = max(0, bus)
        }
        if let mono = (value(Key.appleMusicOutputMono) as? NSNumber)?.boolValue {
            appleMusicOutputMono = mono
        }
        if let channel = (value(Key.appleMusicMonoChannel) as? NSNumber)?.intValue {
            appleMusicMonoChannel = max(0, channel)
        }
    }

    private func storeSongMemory() {
        guard let data = try? JSONEncoder().encode(songMemory) else { return }
        store(data, Key.songMemory)
    }

    private func store(_ value: Any, _ key: String) {
        local.set(value, forKey: key)
        // Don't echo values that just arrived from iCloud back up to it
        guard !isApplyingCloudChange else { return }
        cloud.set(value, forKey: key)
    }
}
