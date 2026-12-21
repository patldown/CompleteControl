//
//  KeyTempoControl.swift
//  Midi Set List
//
//  Routing tab: the key and tempo the effects follow, at a glance in the toolbar and
//  changeable by hand (typed or tapped) for a song that isn't in a set list. A song
//  loaded in Perform replaces a setting made here, so it never sticks.
//

import SwiftUI

/// Toolbar pill: "D Maj · 120" in the app's tint for the loaded song, orange when set by hand
struct KeyTempoButton: View {
    private let engine = AudioRoutingEngine.shared
    @State private var showing = false

    private var isManual: Bool { engine.keyIsManual || engine.bpmIsManual }

    private var title: String {
        let key = engine.songKey.map { "\(KeyTempoPanel.pretty($0.root)) \(PitchScale($0.scale).shortName)" }
        let bpm = engine.songBPM.map { "\($0)" }
        switch (key, bpm) {
        case let (k?, b?): return "\(k) · \(b)"
        case let (k?, nil): return k
        case let (nil, b?): return "\(b) BPM"
        default: return "Key & BPM"
        }
    }

    var body: some View {
        Button { showing = true } label: {
            Label(title, systemImage: isManual ? "hand.point.up.left.fill" : "music.note")
                .labelStyle(.titleAndIcon)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(isManual ? Color.orange : Color.accentColor)
        .accessibilityLabel("Key and tempo: \(title)\(isManual ? ", set by hand" : "")")
        .accessibilityHint("Set the key and tempo the effects follow")
        .popover(isPresented: $showing) {
            KeyTempoPanel()
                .presentationDetents([.medium, .large])
                .presentationCompactAdaptation(.sheet)
        }
    }
}

struct KeyTempoPanel: View {
    private let engine = AudioRoutingEngine.shared
    @Environment(\.dismiss) private var dismiss
    @State private var tapper = TapTempo()
    @State private var tapFlash = false
    @State private var tapCount = 0
    @State private var fingerDown = false

    /// One spelling per pitch, the way most charts write them
    static let roots = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]

    static func pretty(_ root: String) -> String {
        root.replacingOccurrences(of: "#", with: "♯").replacingOccurrences(of: "b", with: "♭")
    }

    private var currentScale: MusicalScale { engine.songKey?.scale ?? .major }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    statusLine
                    keySection
                    tempoSection
                }
                .padding()
            }
            .navigationTitle("Key & Tempo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(idealWidth: 420, idealHeight: 620)
    }

    // MARK: Status

    private var statusLine: some View {
        let manual = engine.keyIsManual || engine.bpmIsManual
        return Label(manual
                     ? "Set by hand. The next song you load in Perform replaces it."
                     : "Following the song loaded in Perform. Change anything here to set it by hand.",
                     systemImage: manual ? "hand.point.up.left.fill" : "music.note.list")
            .font(.callout)
            .foregroundStyle(manual ? Color.orange : .secondary)
    }

    // MARK: Key

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("Key", detail: "Pitch Guide and Harmony use it when Follow Song Key is on.",
                   showReset: engine.keyIsManual) { engine.clearManualKey() }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                ForEach(Self.roots, id: \.self) { root in
                    let selected = engine.songKey?.pitchClass == NoteName.pitchClass(root)
                    Button {
                        engine.setManualKey(MusicalKey(root: root, scale: currentScale))
                    } label: {
                        Text(Self.pretty(root))
                            .font(.title3.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 48)
                    }
                    .buttonStyle(.bordered)
                    .tint(selected ? (engine.keyIsManual ? Color.orange : Color.accentColor) : Color.gray)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }

            HStack {
                Picker("Scale", selection: Binding(
                    get: { currentScale == .minor ? MusicalScale.minor : currentScale == .major ? .major : nil },
                    set: { scale in if let scale { setScale(scale) } }
                )) {
                    Text("Major").tag(Optional(MusicalScale.major))
                    Text("Minor").tag(Optional(MusicalScale.minor))
                }
                .pickerStyle(.segmented)

                Menu {
                    ForEach(MusicalScale.allCases.filter { $0 != .major && $0 != .minor }) { scale in
                        Button(scale.rawValue) { setScale(scale) }
                    }
                } label: {
                    Text(currentScale == .major || currentScale == .minor ? "More" : currentScale.rawValue)
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    /// A scale on its own needs a root: keep the current one, or C when nothing is loaded
    private func setScale(_ scale: MusicalScale) {
        engine.setManualKey(MusicalKey(root: engine.songKey?.root ?? "C", scale: scale))
    }

    // MARK: Tempo

    private var tempoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            header("Tempo", detail: "Delay, reverb pre-delay and Micro Detune use it when synced.",
                   showReset: engine.bpmIsManual) {
                tapper.reset()
                engine.clearManualBPM()
            }

            HStack(spacing: 12) {
                stepButton("minus", delta: -1)
                VStack(spacing: 0) {
                    Text(engine.songBPM.map { "\($0)" } ?? "—")
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(engine.bpmIsManual ? Color.orange : .primary)
                        .contentTransition(.numericText())
                    Text("BPM").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                stepButton("plus", delta: 1)
            }

            tapButton
        }
    }

    private func stepButton(_ symbol: String, delta: Int) -> some View {
        Button {
            engine.setManualBPM((engine.songBPM ?? 120) + delta)
        } label: {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .frame(width: 56, height: 56)
        }
        .buttonStyle(.bordered)
        .buttonRepeatBehavior(.enabled)
        .accessibilityLabel(delta > 0 ? "Faster" : "Slower")
    }

    /// Counts on touch-down, not release, so taps land where the beat is
    private var tapButton: some View {
        Text("TAP")
            .font(.title.weight(.heavy))
            .frame(maxWidth: .infinity, minHeight: 88)
            .foregroundStyle(.white)
            .background(RoundedRectangle(cornerRadius: 16)
                .fill(tapFlash ? Color.orange : Color.orange.opacity(0.75)))
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !fingerDown else { return }
                    fingerDown = true
                    tap()
                }
                .onEnded { _ in fingerDown = false })
            .sensoryFeedback(.impact(weight: .light), trigger: tapCount)
            .accessibilityElement()
            .accessibilityLabel("Tap tempo")
            .accessibilityHint("Tap in time with the music, at least twice")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
    }

    private func tap() {
        if let bpm = tapper.tap(at: ProcessInfo.processInfo.systemUptime) {
            withAnimation(.snappy) { engine.setManualBPM(bpm) }
        }
        tapCount += 1
        tapFlash = true
        Task {
            try? await Task.sleep(for: .milliseconds(90))
            tapFlash = false
        }
    }

    // MARK: Shared

    private func header(_ title: String, detail: String, showReset: Bool,
                        reset: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if showReset {
                Button("Use Song's", systemImage: "arrow.uturn.backward", action: reset)
                    .font(.subheadline)
                    .buttonStyle(.borderless)
            }
        }
    }
}
