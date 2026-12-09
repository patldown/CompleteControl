//
//  AssistantRouter.swift
//  Midi Set List
//
//  One-shot intent classifier for the global AI assistant. Takes a user
//  message and the current tab name, then returns either a setting toggle
//  to apply immediately or a task to route to an existing AI feature.
//

import Foundation
import FoundationModels

// MARK: - On-device structured output

@Generable
struct GeneratedAssistantIntent {
    @Guide(description: """
        What to do. Exactly one of:
        "toggleSetting" — change an app setting listed below,
        "openSetListAssistant" — create or edit a set list with AI,
        "openMixLevels" — set mixer fader levels with AI,
        "unknown" — answer a question or explain what the assistant can do
        """)
    var action: String

    @Guide(description: """
        For toggleSetting only: the exact UserDefaults key from the list.
        Must be one of: showTabDevices, showTabConnections, showTabActivity,
        showTabHelp, performShowMetronome, performShowReferenceTrack,
        performShowSnapshots, metronomeSound, metronomeAutoStart,
        metronomeCountInOnly, lyricsHideChords,
        showMIDIFeatures, showOSCFeatures.
        Empty for all other actions.
        """)
    var settingKey: String

    @Guide(description: "For toggleSetting only: true to show/enable/turn on, false to hide/disable/turn off")
    var settingValue: Bool

    @Guide(description: "For openSetListAssistant or openMixLevels: a clean, direct version of the request. Empty for other actions.")
    var routedRequest: String

    @Guide(description: "A short, friendly one-sentence reply confirming the action or answering the question. No markdown.")
    var reply: String
}

// MARK: - Parsed intent

struct AssistantIntent {
    enum Action {
        case toggleSetting(key: String, value: Bool)
        case openSetListAssistant(initialMessage: String)
        case openMixLevels(initialMessage: String)
        case unknown
    }
    let action: Action
    let reply: String

    init(_ g: GeneratedAssistantIntent) {
        reply = g.reply
        switch g.action.lowercased() {
        case "togglesetting" where !g.settingKey.isEmpty:
            action = .toggleSetting(key: g.settingKey, value: g.settingValue)
        case "opensetlistassistant":
            action = .openSetListAssistant(initialMessage: g.routedRequest)
        case "openmixlevels":
            action = .openMixLevels(initialMessage: g.routedRequest)
        default:
            action = .unknown
        }
    }

    init(json: [String: Any]) {
        reply = json["reply"] as? String ?? ""
        switch (json["action"] as? String ?? "").lowercased() {
        case "togglesetting":
            let key   = json["settingKey"]   as? String ?? ""
            let value = json["settingValue"] as? Bool   ?? false
            action = key.isEmpty ? .unknown : .toggleSetting(key: key, value: value)
        case "opensetlistassistant":
            action = .openSetListAssistant(initialMessage: json["routedRequest"] as? String ?? "")
        case "openmixlevels":
            action = .openMixLevels(initialMessage: json["routedRequest"] as? String ?? "")
        default:
            action = .unknown
        }
    }
}

// MARK: - Router

enum AssistantRouter {

    // All UserDefaults keys the assistant can toggle, with human descriptions
    static let knownSettings: [(key: String, description: String)] = [
        ("showTabDevices",            "Devices tab — show or hide it in the tab bar"),
        ("showTabConnections",        "Connections tab — show or hide it in the tab bar"),
        ("showTabActivity",           "Activity tab — show or hide it in the tab bar"),
        ("showTabHelp",               "Help tab — show or hide it in the tab bar"),
        ("performShowMetronome",      "Metronome control on the Perform screen"),
        ("performShowReferenceTrack", "Apple Music reference-track player on the Perform screen"),
        ("performShowSnapshots",      "MIDI snapshot strip on the Perform screen"),
        ("metronomeSound",            "Metronome click sound (on = audible click; off = visual-only beat)"),
        ("metronomeAutoStart",        "Metronome auto-starts when a Click Track song loads in Perform"),
        ("metronomeCountInOnly",      "Metronome plays one count-in bar then stops automatically"),
        ("lyricsHideChords",          "Hide chord lines in the lyrics view (useful for singers)"),
        ("showMIDIFeatures",          "Show or hide all MIDI-specific UI: MIDI clock, channel control, command templates. Snapshot commands stay visible if OSC is still on."),
        ("showOSCFeatures",           "Show or hide OSC / Mixer Link UI. Snapshot commands stay visible if MIDI is still on."),
    ]

    static func systemPrompt(currentTab: String) -> String {
        let settingLines = knownSettings
            .map { "  \($0.key) → \($0.description)" }
            .joined(separator: "\n")

        return """
        You are the built-in assistant for "Complete Control", a musician's gig-management app. \
        The user is currently on the \(currentTab.capitalized) tab.

        WHAT YOU CAN DO:

        1. Toggle a setting (action: "toggleSetting")
           settingKey must be exactly one of:
        \(settingLines)
           settingValue: true = on/show/enable, false = off/hide/disable
           "metronome" without further context means performShowMetronome (the Perform-screen control).
           "hide the [X] tab" or "show the [X] tab" maps to the matching showTab key.

        2. Open the Set List Assistant (action: "openSetListAssistant")
           For anything about creating, editing, or reordering set lists with AI.
           routedRequest: a clean, direct version of the user's request.

        3. Open Mix Levels (action: "openMixLevels")
           For setting channel fader levels on the audio mixer with AI.
           routedRequest: a clean, direct version of the user's request.

        4. Unknown (action: "unknown")
           Questions, clarifications, or anything outside the above. Answer in reply.

        Rules:
        - Detect "show/hide/toggle/turn on/turn off/enable/disable" as toggleSetting.
        - Match setting descriptions loosely — the user may paraphrase.
        - reply is always one short conversational sentence. No markdown, no lists.
        - routedRequest strips conversational filler and is a direct instruction.
        """
    }

    private static let jsonFormat = """

    Respond ONLY with a JSON object — no markdown fences, no explanation:
    {"action":"toggleSetting"|"openSetListAssistant"|"openMixLevels"|"unknown","settingKey":"key or empty","settingValue":true|false,"routedRequest":"string or empty","reply":"string"}
    """

    // MARK: Classify

    static func classify(message: String, tab: String) async throws -> AssistantIntent {
        let ai = AISettings.shared
        let provider = ai.provider(for: .setListAssistant)

        if provider == .onDevice {
            return try await classifyOnDevice(message: message, tab: tab)
        }

        guard let apiKey = provider == .openAI ? ai.openAIKey : ai.anthropicKey
        else { throw ExternalAIError.notConfigured }

        do {
            let response = try await ExternalAIClient.chat(
                provider: provider,
                apiKey: apiKey,
                systemPrompt: systemPrompt(currentTab: tab) + jsonFormat,
                messages: [ExternalAIMessage(role: "user", content: message)],
                workspaceID: provider == .anthropic ? ai.anthropicWorkspaceID : nil,
                anthropicModelID: ai.anthropicModel(for: .setListAssistant),
                maxOutputTokens: 256
            )
            let text = response.text
            guard let start = text.firstIndex(of: "{"),
                  let end   = text.lastIndex(of: "}"),
                  let data  = String(text[start...end]).data(using: .utf8),
                  let json  = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { throw ExternalAIError.parseError }
            return AssistantIntent(json: json)
        } catch let error where ExternalAIError.isConnectivity(error) && ai.onDeviceAvailable {
            return try await classifyOnDevice(message: message, tab: tab)
        }
    }

    private static func classifyOnDevice(message: String, tab: String) async throws -> AssistantIntent {
        guard AISettings.shared.onDeviceAvailable else {
            throw ExternalAIError.apiError("No AI available. Add an API key in Settings.")
        }
        let session = LanguageModelSession(instructions: systemPrompt(currentTab: tab))
        let response = try await session.respond(to: message, generating: GeneratedAssistantIntent.self)
        return AssistantIntent(response.content)
    }

    // MARK: Multi-action detection + split

    /// Quick yes/no: does the message contain more than one assistant action?
    /// Returns false on any failure so single-action flow proceeds uninterrupted.
    static func isMultiAction(_ message: String) async -> Bool {
        let ai = AISettings.shared
        let instructions = """
            You classify requests sent to an AI assistant in a musician's app.
            An "action" is ONE of:
            - Changing a single app setting (show/hide one tab, toggle one feature on or off)
            - Opening one AI feature (set list assistant, mix levels)
            Answer true only when the request clearly asks for MORE THAN ONE action, e.g.
            "hide the metronome and show the activity tab" or
            "turn off reference track and make a set list".
            Answer false for a single action, a question, or vague intent.
            """

        func checkOnDevice() async -> Bool {
            guard ai.onDeviceAvailable else { return false }
            let session = LanguageModelSession(instructions: instructions)
            return (try? await session.respond(to: message, generating: MultiActionCheck.self)
                .content.hasMultipleActions) ?? false
        }

        let provider = ai.provider(for: .bulkCheck)
        guard provider != .onDevice,
              let apiKey = provider == .openAI ? ai.openAIKey : ai.anthropicKey
        else { return await checkOnDevice() }

        do {
            let response = try await ExternalAIClient.chat(
                provider: provider,
                apiKey: apiKey,
                systemPrompt: instructions + "\n\nRespond ONLY with JSON: {\"multiple\": true} or {\"multiple\": false}",
                messages: [ExternalAIMessage(role: "user", content: message)],
                workspaceID: provider == .anthropic ? ai.anthropicWorkspaceID : nil,
                anthropicModelID: ai.anthropicModel(for: .bulkCheck),
                maxOutputTokens: 16
            )
            guard let start = response.text.firstIndex(of: "{"),
                  let end   = response.text.lastIndex(of: "}"),
                  let data  = String(response.text[start...end]).data(using: .utf8),
                  let json  = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return json["multiple"] as? Bool ?? false
        } catch let error where ExternalAIError.isConnectivity(error) {
            return await checkOnDevice()
        } catch {
            return false
        }
    }

    /// Splits a multi-action message into individual standalone requests.
    static func splitActions(_ message: String) async throws -> [String] {
        let ai = AISettings.shared
        let instructions = """
            You split a request for an AI assistant in a musician's app into individual actions.
            An "action" is ONE of:
            - A single setting change (show/hide one tab or screen element, toggle one feature)
            - Opening one AI feature (set list assistant, mix levels)
            Rules:
            - Keep the exact order the user gave.
            - Each action must be fully self-contained (repeat any shared context).
            - Do not add, drop, or invent actions. Keep each brief and direct.
            """

        func splitOnDevice() async throws -> [String] {
            let session = LanguageModelSession(instructions: instructions)
            return try await session.respond(to: message, generating: SplitActionList.self).content.actions
        }

        let provider = ai.provider(for: .bulkSplit)
        if provider == .onDevice {
            return (try await splitOnDevice())
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        guard let apiKey = provider == .openAI ? ai.openAIKey : ai.anthropicKey
        else { throw ExternalAIError.notConfigured }

        do {
            let response = try await ExternalAIClient.chat(
                provider: provider,
                apiKey: apiKey,
                systemPrompt: instructions + "\n\nRespond ONLY with JSON: {\"actions\": [\"first\", \"second\"]}",
                messages: [ExternalAIMessage(role: "user", content: message)],
                workspaceID: provider == .anthropic ? ai.anthropicWorkspaceID : nil,
                anthropicModelID: ai.anthropicModel(for: .bulkSplit),
                maxOutputTokens: 256
            )
            let text = response.text
            guard let start = text.firstIndex(of: "{"),
                  let end   = text.lastIndex(of: "}"),
                  let data  = String(text[start...end]).data(using: .utf8),
                  let json  = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw   = json["actions"] as? [String]
            else { throw ExternalAIError.parseError }
            return raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        } catch let error where ExternalAIError.isConnectivity(error) && ai.onDeviceAvailable {
            return (try await splitOnDevice())
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
    }

    // MARK: Apply settings

    private static let tabKeys: [String: String] = [
        "showTabDevices":     "devices",
        "showTabConnections": "connections",
        "showTabActivity":    "activity",
        "showTabHelp":        "help",
    ]

    /// Returns the TabView selection value for a showTab key, or nil if not a tab key.
    static func tabValue(for key: String) -> String? { tabKeys[key] }

    /// Applies a toggle immediately. Returns true if the key is recognised.
    @discardableResult
    static func applyToggle(key: String, value: Bool) -> Bool {
        let validKeys = Set(knownSettings.map(\.key))
        guard validKeys.contains(key) else { return false }
        UserDefaults.standard.set(value, forKey: key)
        // Keys that mirror into UserPreferences need to stay in sync
        switch key {
        case "metronomeSound":       UserPreferences.shared.metronomeSound       = value
        case "metronomeAutoStart":   UserPreferences.shared.metronomeAutoStart   = value
        case "metronomeCountInOnly": UserPreferences.shared.metronomeCountInOnly = value
        case "lyricsHideChords":     UserPreferences.shared.lyricsHideChords     = value
        default: break
        }
        return true
    }
}
