//
//  SampleSetList.swift
//  Midi Set List
//
//  A ready-made set list for trying the app before entering your own songs: three songs
//  with tempos, keys and named snapshots, and a chart on the first. Offered from the
//  empty Set Lists screen. Everything it makes is ordinary data the user can edit or delete.
//

import CoreData

enum SampleSetList {
    static let name = "Sample Set"

    private struct SampleSong {
        let name: String
        let bpm: Int
        let timeSignature: String
        let key: MusicalKey
        let notes: String?
        let lyrics: String?
        /// Snapshot names; each sends a Program Change on channel 1 (1, 2, 3 …)
        let snapshots: [String]
    }

    private static let songs: [SampleSong] = [
        SampleSong(
            name: "Midnight Drive", bpm: 120, timeSignature: "4/4",
            key: MusicalKey(root: "G", scale: .major),
            notes: "Count in 4. Big ending on the last chorus.",
            // The app's chart format: [Section] headers, chord lines over the words
            lyrics: """
                [Verse]
                G                D
                Headlights on the empty road
                Em          C
                Radio low, taking it slow

                [Chorus]
                C          G
                Drive on, drive on
                D                 G
                Till the morning comes
                """,
            snapshots: ["Intro", "Verse", "Chorus", "Solo"]),
        SampleSong(
            name: "Paper Lanterns", bpm: 92, timeSignature: "6/8",
            key: MusicalKey(root: "D", scale: .minor),
            notes: nil, lyrics: nil,
            snapshots: ["Clean", "Ambient", "Lead"]),
        SampleSong(
            name: "Last Call", bpm: 140, timeSignature: "4/4",
            key: MusicalKey(root: "E", scale: .major),
            notes: "Segue straight from the previous song.", lyrics: nil,
            snapshots: ["Rhythm", "Drive", "Breakdown", "Outro"]),
    ]

    /// Makes the sample songs and the set list holding them, and saves.
    @discardableResult
    static func create(in context: NSManagedObjectContext) -> SetList {
        let setList = SetList.create(
            name: name,
            notes: "A sample to try Perform with. Edit or delete it any time.",
            in: context)

        for sample in songs {
            let song = Song.create(name: sample.name, notes: sample.notes, lyrics: sample.lyrics,
                                   bpm: sample.bpm, timeSignature: sample.timeSignature, in: context)
            song.originalKey = sample.key
            for (index, _) in sample.snapshots.enumerated() {
                let command = MIDICommand.create(commandType: .programChange, channel: 1,
                                                 value1: index, in: context)
                command.snapshotIndex = index
                command.orderIndex = 0
                song.addToCommandsRaw(command)
            }
            // Names after the commands, which is what makes the snapshots exist
            for (index, name) in sample.snapshots.enumerated() {
                song.renameSnapshot(index, to: name)
            }
            setList.addSong(song)
        }

        try? context.save()
        return setList
    }
}
