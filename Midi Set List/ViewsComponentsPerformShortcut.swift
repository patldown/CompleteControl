//
//  PerformShortcut.swift
//  Midi Set List
//
//  Toolbar items every tab's screens share:
//    - iPad: a Perform button (icon + title) at the leading edge of each tab's main screen,
//      and icon-only right of the back button on pushed screens. On iPhone, Perform is
//      always the first tab, so no extra button is needed.
//    - The AI Assistant, at the trailing edge of each tab's main screen, when AI is set up.
//

import CoreData
import SwiftUI

/// Tab identifiers, matching the values the TabView uses
enum AppTab {
    static let perform = "perform"
    static let setLists = "setlists"
}

/// Which tab is selected, shared app-wide
@Observable
final class AppNavigation {
    var selectedTab = AppTab.setLists

    func showPerform() { selectedTab = AppTab.perform }
}

// MARK: - Icon + title label

/// An icon followed by its title. iOS 26 toolbars draw a Label icon-only whatever its
/// label style, so buttons that need their words use this instead.
struct IconTitleLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(title)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

// MARK: - Perform button label

private struct PerformShortcutLabel: View {
    @Environment(PerformanceSession.self) private var performance
    var showsTitle: Bool

    var body: some View {
        let title = performance.isPlaying ? "Now Playing" : "Perform"
        let icon = performance.isPlaying ? "waveform" : "play.fill"
        HStack(spacing: 6) {
            Image(systemName: icon)
                .symbolEffect(.variableColor.iterative, isActive: performance.isPlaying)
            if showsTitle { Text(title) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

// MARK: - Play a set list

/// On a set list's screen: plays that set and opens Perform in one tap. While it's the set
/// playing, it reads Now Playing and just opens Perform; replacing another set asks first.
struct PlaySetButton: View {
    @ObservedObject var setList: SetList
    @Environment(PerformanceSession.self) private var performance
    @Environment(AppNavigation.self) private var navigation: AppNavigation?
    @State private var confirmingSwitch = false

    private var isThisSetPlaying: Bool {
        performance.isPlaying && performance.setList?.objectID == setList.objectID
    }

    var body: some View {
        Button {
            if isThisSetPlaying {
                navigation?.showPerform()
            } else if performance.isPlaying {
                confirmingSwitch = true
            } else {
                play()
            }
        } label: {
            IconTitleLabel(isThisSetPlaying ? "Now Playing" : "Play Set",
                           systemImage: isThisSetPlaying ? "waveform" : "play.fill")
                .font(.subheadline.weight(.semibold))
        }
        .tint(.green)
        .disabled(setList.songs.isEmpty)
        .accessibilityHint("Plays this set list in Perform")
        .confirmationDialog("Play \(setList.name) instead?", isPresented: $confirmingSwitch,
                            titleVisibility: .visible) {
            Button("Play \(setList.name)") { play() }
        } message: {
            Text("\(performance.setList?.name ?? "Another set") is playing. It will stop.")
        }
    }

    private func play() {
        performance.play(setList)
        navigation?.showPerform()
    }
}

// MARK: - Assistant button

/// Opens the app-wide AI Assistant. Shown only when an AI provider is available.
struct AssistantToolbarButton: View {
    @Environment(AppNavigation.self) private var navigation: AppNavigation?
    @State private var showingSheet = false

    var body: some View {
        Button {
            showingSheet = true
        } label: {
            Label("Assistant", systemImage: "wand.and.stars")
        }
        .accessibilityLabel("AI Assistant")
        .sheet(isPresented: $showingSheet) {
            AssistantSheet(currentTab: navigation?.selectedTab ?? "")
        }
    }
}

// MARK: - Tab main screens

private struct PerformShortcutToolbar: ViewModifier {
    @Environment(AppNavigation.self) private var navigation: AppNavigation?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var ai = AISettings.shared

    func body(content: Content) -> some View {
        content
            .toolbar {
                if sizeClass == .regular, let navigation {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            navigation.showPerform()
                        } label: {
                            PerformShortcutLabel(showsTitle: true)
                                .font(.subheadline.weight(.semibold))
                        }
                        .tint(.green)
                        .accessibilityHint("Opens the Perform tab")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                if ai.anyAIAvailable {
                    ToolbarItem(placement: .topBarTrailing) {
                        AssistantToolbarButton()
                    }
                }
            }
    }
}

// MARK: - Detail / pushed screens (icon only, right of back button)

private struct PerformShortcutDetailToolbar: ViewModifier {
    @Environment(AppNavigation.self) private var navigation: AppNavigation?
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        content
            .toolbar {
                if sizeClass == .regular, let navigation,
                   navigation.selectedTab != AppTab.perform {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            navigation.showPerform()
                        } label: {
                            PerformShortcutLabel(showsTitle: false)
                        }
                        .tint(.green)
                        .accessibilityHint("Opens the Perform tab")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
    }
}

// MARK: - Public API

extension View {
    /// Adds the iPad Perform button (icon + title) and the AI Assistant to a tab's main
    /// screen. Apply to the root view inside each tab's NavigationStack.
    func performShortcut() -> some View {
        modifier(PerformShortcutToolbar())
    }

    /// Adds the iPad Perform button (icon only) to a pushed detail screen,
    /// positioned immediately to the right of the back button.
    func performShortcutDetail() -> some View {
        modifier(PerformShortcutDetailToolbar())
    }
}
