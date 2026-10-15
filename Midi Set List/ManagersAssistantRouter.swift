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
        metronomeCountInOnly, lyricsHideChords.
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

    // MARK: Apply settings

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
