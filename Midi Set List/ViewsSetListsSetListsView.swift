//
//  SetListsView.swift
//  Midi Set List
//
//  Created by Patrick Downey on 9/25/26.
//

import SwiftUI
import CoreData

struct SetListsView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @FetchRequest(sortDescriptors: [SortDescriptor(\.dateModified, order: .reverse)]) private var setLists: FetchedResults<SetList>
    
    @ObservedObject private var ai = AISettings.shared
    @State private var showingAddSetList = false
    /// A set list just created, opened straight away so songs can go in
    @State private var openedSetList: SetList?
    @State private var showingAssistant = false
    @State private var searchText = ""
    
    private var persistence: PersistenceController { .shared }

    var filteredSetLists: [SetList] {
        if searchText.isEmpty {
            return Array(setLists)
        }
        return setLists.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var ownedSetLists: [SetList] { filteredSetLists.filter { persistence.isOwned($0) } }
    var sharedSetLists: [SetList] { filteredSetLists.filter { persistence.isSharedByOther($0) } }

    var body: some View {
        NavigationStack {
            List {
                if sharedSetLists.isEmpty {
                    ForEach(ownedSetLists) { setList in
                        NavigationLink {
                            SetListDetailView(setList: setList)
                        } label: {
                            SetListRowView(setList: setList)
                        }
                    }
                    .onDelete(perform: deleteSetLists)
                } else {
                    Section("My Set Lists") {
                        ForEach(ownedSetLists) { setList in
                            NavigationLink {
                                SetListDetailView(setList: setList)
                            } label: {
                                SetListRowView(setList: setList)
                            }
                        }
                        .onDelete(perform: deleteSetLists)
                    }
                    Section {
                        ForEach(sharedSetLists) { setList in
                            NavigationLink {
                                SetListDetailView(setList: setList)
                            } label: {
                                SetListRowView(setList: setList)
                            }
                        }
                    } header: {
                        Text("Shared With Me")
                    } footer: {
                        Text("Songs from shared set lists are available while sharing is active. To keep a song permanently, open it and add it to one of your own set lists — your copy stays even if sharing is revoked.")
                    }
                }
            }
            .navigationTitle("Set Lists")
            .offlineStatusBadge()
            .performShortcut()
            .searchable(text: $searchText, prompt: "Search set lists")
            .toolbar {
                // Edit: always top right, first of the buttons there, on every screen
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingAddSetList = true
                    } label: {
                        Label("Add Set List", systemImage: "plus")
                    }
                }
                
                // Hidden when no AI is available
                if ai.isAvailable(.setListAssistant) {
                    ToolbarItem(placement: .primaryAction) {
                        Button { showingAssistant = true } label: {
                            Label("New Set List with AI", systemImage: "sparkles")
                                .foregroundStyle(ai.offlineMode ? Color.offlineMode : .accentColor)
                                .offlineModeDot(ai.offlineMode)
                        }
                    }
                }

            }
            .sheet(isPresented: $showingAddSetList) {
                AddSetListView { openedSetList = $0 }
            }
            .sheet(isPresented: $showingAssistant) {
                SetListAssistantView(setList: nil)
            }
            .navigationDestination(item: $openedSetList) { setList in
                SetListDetailView(setList: setList)
            }
            .overlay {
                if setLists.isEmpty {
                    ContentUnavailableView {
                        Label("No Set Lists", systemImage: "list.bullet")
                    } description: {
                        Text("Create your first set list to organize songs for performances")
                    } actions: {
                        Button("Create Set List") {
                            showingAddSetList = true
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Try a Sample Set") {
                            openedSetList = SampleSetList.create(in: viewContext)
                        }
                        .accessibilityHint("Adds three example songs with snapshots, ready to perform")
                    }
                }
            }
        }
    }
    
    private func deleteSetLists(at offsets: IndexSet) {
        for index in offsets {
            viewContext.delete(ownedSetLists[index])
        }
        try? viewContext.save()
    }
}

struct SetListRowView: View {
    let setList: SetList
    
    var body: some View {
        let songs = setList.songs
        let commandCount = songs.reduce(0) { $0 + $1.commands.count }

        VStack(alignment: .leading, spacing: 6) {
            Text(setList.name)
                .font(.headline)

            HStack(spacing: 12) {
                Text(songs.count == 1 ? "1 song" : "\(songs.count) songs")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if commandCount > 0 {
                    Text("•")
                        .foregroundStyle(.secondary)

                    Text(commandCount == 1 ? "1 command" : "\(commandCount) commands")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                if let notes = setList.notes, !notes.isEmpty {
                    Text("•")
                        .foregroundStyle(.secondary)
                    
                    Text(notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            
            Text("Modified \(setList.dateModified.formatted(date: .abbreviated, time: .omitted))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

#Preview {
    let ctx = PersistenceController.preview.viewContext
    let s1 = Song.create(name: "Sweet Home Alabama", artist: "Lynyrd Skynyrd", in: ctx)
    let s2 = Song.create(name: "Wonderwall", artist: "Oasis", in: ctx)
    let sl = SetList.create(name: "Friday Night Gig", notes: "Downtown venue", in: ctx)
    sl.addSong(s1); sl.addSong(s2)
    try? ctx.save()
    return NavigationStack { SetListsView() }
        .environment(\.managedObjectContext, ctx)
}
