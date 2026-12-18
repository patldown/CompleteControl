//
//  AssistantButton.swift
//  Midi Set List
//
//  The AI Assistant sheet, opened from the Assistant button in each tab's toolbar
//  (AssistantToolbarButton). The user types a request; multi-action
//  requests are detected and split before classifying each sub-request
//  individually, matching the BulkRequestPlanner pattern used in macro chat.
//

import CoreData
import SwiftUI

// MARK: - Sheet
// Opened from AssistantToolbarButton (PerformShortcut.swift) on each tab's main screen.

struct AssistantSheet: View {
    let currentTab: String

    @Environment(\.dismiss) private var dismiss
    @Environment(AppNavigation.self) private var navigation: AppNavigation?
    @State private var input = ""
    @State private var isWorking = false
    @State private var result: AssistantResult?
    /// Keyed by AssistantResultItem.id; stores the value to restore on undo
    @State private var undoStates: [UUID: (key: String, oldValue: Bool)] = [:]
    @State private var showingSetListAssistant = false
    @State private var showingMixLevels = false
    @FocusState private var inputFocused: Bool

    // One item per classified sub-request
    private struct AssistantResultItem: Identifiable {
        let id = UUID()
        let reply: String
        let action: AssistantIntent.Action
    }

    private struct AssistantResult: Identifiable {
        let id = UUID()
        let userMessage: String
        var items: [AssistantResultItem]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Group {
                    if let result {
                        resultView(result)
                    } else {
                        emptyState
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                inputBar
            }
            .navigationTitle("Assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $showingSetListAssistant) {
            SetListAssistantView(setList: nil)
        }
        .sheet(isPresented: $showingMixLevels) {
            MixLevelsSheet()
        }
        .onAppear { inputFocused = true }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "wand.and.stars")
                .font(.largeTitle)
                .foregroundStyle(Color.accentColor)
            Text("What can I help with?")
                .font(.headline)
            Text("Toggle settings, manage set lists, or set mix levels — just ask.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(suggestions, id: \.self) { suggestionChip($0) }
            }
            .padding(.top, 8)
        }
        .padding()
    }

    /// Starters for the tab the Assistant was opened from, within what it can do:
    /// build set lists, set mix levels, and show or hide parts of the app
    private var suggestions: [String] {
        switch currentTab {
        case "setlists", "songs":
            ["Build a set list for a 45-minute gig",
             "Make an upbeat opening set from my songs",
             "Show the Activity tab"]
        case "routing":
            ["Set mix levels for a quiet acoustic room",
             "Set mix levels for a loud band",
             "Hide the reference track on Perform"]
        default:
            ["Build a set list for a 45-minute gig",
             "Hide the metronome on Perform",
             "Show the Activity tab"]
        }
    }

    private func suggestionChip(_ text: String) -> some View {
        Button { input = text } label: {
            Text(text)
                .font(.subheadline)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color(.secondarySystemBackground), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Result

    @ViewBuilder
    private func resultView(_ result: AssistantResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // User bubble
                HStack {
                    Spacer(minLength: 48)
                    Text(result.userMessage)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 18))
                        .foregroundStyle(.white)
                }

                // Working indicator when items are still arriving
                if isWorking && result.items.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Working…").font(.caption).foregroundStyle(.secondary)
                    }
                }

                // One reply row per classified sub-request
                ForEach(result.items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "wand.and.stars")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 10) {
                            Text(item.reply)
                            actionArea(for: item)
                        }
                    }
                }

                // Spinner below last item while more are processing
                if isWorking && !result.items.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Working…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.leading, 34)
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    private func actionArea(for item: AssistantResultItem) -> some View {
        switch item.action {
        case .toggleSetting(let key, _):
            if let undo = undoStates[item.id] {
                Button {
                    AssistantRouter.applyToggle(key: undo.key, value: undo.oldValue)
                    undoStates.removeValue(forKey: item.id)
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
                // Remove the undo option once the key has been used
                .id("\(key)-\(undoStates[item.id] != nil)")
            }

        case .openSetListAssistant:
            Button { showingSetListAssistant = true } label: {
                Label("Open Set List Assistant", systemImage: "sparkles.rectangle.stack")
            }
            .buttonStyle(.borderedProminent)

        case .openMixLevels:
            Button { showingMixLevels = true } label: {
                Label("Open Mix Levels", systemImage: "slider.vertical.3")
            }
            .buttonStyle(.borderedProminent)

        case .unknown:
            EmptyView()
        }
    }

    // MARK: - Input bar

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("Ask the assistant…", text: $input, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                .focused($inputFocused)
                .disabled(isWorking)
                .submitLabel(.send)
                .onSubmit { submit() }

            Button { submit() } label: {
                if isWorking {
                    ProgressView().controlSize(.small).frame(width: 36, height: 36)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(input.trimmingCharacters(in: .whitespaces).isEmpty
                                         ? Color.secondary : Color.accentColor)
                }
            }
            .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || isWorking)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    // MARK: - Submit

    private func submit() {
        let message = input.trimmingCharacters(in: .whitespaces)
        guard !message.isEmpty else { return }
        input = ""
        isWorking = true
        undoStates = [:]

        Task {
            do {
                // 1. Detect whether the message contains multiple actions
                let isMulti = await AssistantRouter.isMultiAction(message)

                // 2. Split into individual requests if needed
                let requests: [String]
                if isMulti {
                    let split = try await AssistantRouter.splitActions(message)
                    requests = split.isEmpty ? [message] : split
                } else {
                    requests = [message]
                }

                // 3. Start showing the user bubble while items stream in
                await MainActor.run {
                    result = AssistantResult(userMessage: message, items: [])
                }

                // 4. Classify and apply each sub-request in order
                for req in requests {
                    let intent = try await AssistantRouter.classify(message: req, tab: currentTab)
                    let item = AssistantResultItem(reply: intent.reply, action: intent.action)

                    if case .toggleSetting(let key, let value) = intent.action {
                        let oldValue = UserDefaults.standard.object(forKey: key) as? Bool ?? true
                        AssistantRouter.applyToggle(key: key, value: value)
                        await MainActor.run {
                            undoStates[item.id] = (key: key, oldValue: oldValue)
                            result?.items.append(item)
                            if value, let tabValue = AssistantRouter.tabValue(for: key) {
                                navigation?.selectedTab = tabValue
                            }
                        }
                    } else {
                        await MainActor.run {
                            result?.items.append(item)
                        }
                    }
                }

                await MainActor.run { isWorking = false }

            } catch {
                await MainActor.run {
                    let errItem = AssistantResultItem(
                        reply: "Sorry — \(error.localizedDescription)",
                        action: .unknown
                    )
                    if result != nil {
                        result?.items.append(errItem)
                    } else {
                        result = AssistantResult(userMessage: message, items: [errItem])
                    }
                    isWorking = false
                }
            }
        }
    }
}
