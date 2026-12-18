//
//  ContentView.swift
//  Midi Set List
//
//  Created by Patrick Downey on 9/25/26.
//

import SwiftUI
import CoreData

struct ContentView: View {
    @State private var navigation = AppNavigation()
    @State private var pendingImport: PendingImport?
    @State private var importError: String?
    // Observed so the Routing tab appears/disappears as the interface connects/disconnects
    private let routingStore = AudioRoutingStore.shared

    @AppStorage("showTabDevices")     private var showTabDevices     = true
    @AppStorage("showTabConnections") private var showTabConnections = true
    @AppStorage("showTabActivity")    private var showTabActivity    = true
    @AppStorage("showTabHelp")        private var showTabHelp        = true
    /// CPU / RAM readout, for diagnosing audio dropouts. Off unless turned on in Settings.
    @AppStorage("showSystemStats")    private var showSystemStats    = false
    /// The user's own arrangement of the iPad sidebar and tab bar
    @AppStorage("tabViewCustomization") private var tabCustomization: TabViewCustomization
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The tab open when the app last closed, reopened at launch
    @SceneStorage("selectedTab") private var savedTab = AppTab.setLists

    private struct PendingImport: Identifiable {
        let id = UUID()
        let archive: DataArchive
    }

    /// iPad's floating tab bar fits about five tabs, so setup and reference tabs live in the
    /// sidebar there (the user can drag them into the bar). iPhone shows every tab as before.
    private var setupTabVisibility: Visibility {
        sizeClass == .regular ? .hidden : .automatic
    }

    var body: some View {
        TabView(selection: $navigation.selectedTab) {
            Tab("Perform", systemImage: "play.circle", value: "perform") {
                PerformView()
            }
            .customizationID("tab.perform")
            .customizationBehavior(.disabled, for: .sidebar, .tabBar)
            .accessibilityIdentifier("tab-perform")

            if routingStore.isExternalInterfaceConnected {
                Tab("Routing", systemImage: "slider.horizontal.3", value: "routing") {
                    RoutingView()
                }
                .customizationID("tab.routing")
                .accessibilityIdentifier("tab-routing")
            }

            Tab("Set Lists", systemImage: "list.bullet", value: "setlists") {
                SetListsView()
            }
            .customizationID("tab.setlists")
            .accessibilityIdentifier("tab-set-lists")

            Tab("Songs", systemImage: "music.note.list", value: "songs") {
                SongsLibraryView()
            }
            .customizationID("tab.songs")
            .accessibilityIdentifier("tab-songs")

            TabSection("Setup") {
                if showTabDevices {
                    Tab("Devices", systemImage: "pianokeys", value: "devices") {
                        DeviceLibraryView()
                    }
                    .customizationID("tab.devices")
                    .defaultVisibility(setupTabVisibility, for: .tabBar)
                    .accessibilityIdentifier("tab-devices")
                }

                if showTabConnections {
                    Tab("Connections", systemImage: "cable.connector", value: "connections") {
                        ConnectionsView()
                    }
                    .customizationID("tab.connections")
                    .defaultVisibility(setupTabVisibility, for: .tabBar)
                    .accessibilityIdentifier("tab-connections")
                }

                if showTabActivity {
                    Tab("Activity", systemImage: "waveform", value: "activity") {
                        ActivityLogView()
                    }
                    .customizationID("tab.activity")
                    .defaultVisibility(setupTabVisibility, for: .tabBar)
                    .accessibilityIdentifier("tab-activity")
                }

                if showTabHelp {
                    Tab("Help", systemImage: "questionmark.circle", value: "help") {
                        HelpView()
                    }
                    .customizationID("tab.help")
                    .defaultVisibility(setupTabVisibility, for: .tabBar)
                    .accessibilityIdentifier("tab-help")
                }
            }
            .customizationID("section.setup")

            Tab("Settings", systemImage: "gear", value: "settings") {
                SettingsView()
            }
            .customizationID("tab.settings")
            .accessibilityIdentifier("tab-settings")
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabViewCustomization($tabCustomization)
        .overlay(alignment: .bottomLeading) {
            if showSystemStats {
                SystemStatsView()
                    .padding(.leading, 8)
                    .padding(.bottom, 60)   // clear tab bar + latency bar
            }
        }
        .onAppear {
            // Test runs always start on the default tab
            if !PersistenceController.isTestRun { navigation.selectedTab = savedTab }
        }
        .onChange(of: navigation.selectedTab) { _, tab in savedTab = tab }
        .liveFollowPrompts()
        .environment(navigation)
        .onOpenURL { url in
            Task {
                do {
                    pendingImport = PendingImport(archive: try await DataArchiveImporter.readShowingProgress(url))
                } catch {
                    importError = error.localizedDescription
                }
            }
        }
        .sheet(item: $pendingImport) { ImportReviewSheet(archive: $0.archive) }
        .alert("Couldn't Open File", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            if let importError { Text(importError) }
        }
    }
}

#Preview {
    ContentView()
        .environment(MIDIManager())
        .environment(OSCManager())
        .environment(ActivityLog())
        .environment(PerformanceSession())
        .environment(\.managedObjectContext, PersistenceController.preview.viewContext)
}
