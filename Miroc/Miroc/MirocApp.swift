//
//  MirocApp.swift
//  Miroc
//
//  Created by Roc Zhao on 2026/12/22.
//

import SwiftUI

@main
struct MirocApp: App {
    @StateObject private var projects = GIFProjectStore()
    @StateObject private var audiobooks = AudiobookProjectStore()
    @StateObject private var conversions = ConversionProjectStore()
    @StateObject private var videoEdits = VideoEditProjectStore()
    var body: some Scene {
        Window("Miroc", id: "project-library") {
            LanguageScope {
                ContentView()
                    .environmentObject(projects)
                    .environmentObject(audiobooks)
                    .environmentObject(conversions)
                    .environmentObject(videoEdits)
            }
        }
        .defaultSize(width: 1080, height: 780)
        .windowToolbarStyle(.unified)

        .commands { GIFProjectCommands(store: projects) }
        .commands { AudiobookCommands(store: audiobooks) }
        .commands { ConversionProjectCommands(store: conversions) }
        .commands { VideoEditProjectCommands(store: videoEdits) }

        WindowGroup("Video to GIF", id: "gif-project", for: UUID.self) { $projectID in
            LanguageScope {
                GIFProjectWindow(projectID: projectID)
                    .environmentObject(projects)
            }
        }
        .defaultSize(width: 1040, height: 820)
        .windowToolbarStyle(.unified)

        WindowGroup("Audiobook Packager", id: "audiobook-project", for: UUID.self) { $projectID in
            LanguageScope {
                AudiobookProjectWindow(projectID: projectID)
                    .environmentObject(audiobooks)
            }
        }
        .defaultSize(width: 1160, height: 820)
        .windowToolbarStyle(.unified)

        WindowGroup("Video Format Converter", id: "video-conversion-project", for: UUID.self) { $projectID in
            LanguageScope {
                ConversionProjectWindow(projectID: projectID, kind: .video)
                    .environmentObject(conversions)
            }
        }
        .defaultSize(width: 1160, height: 820)
        .windowToolbarStyle(.unified)

        WindowGroup("Audio Format Converter", id: "audio-conversion-project", for: UUID.self) { $projectID in
            LanguageScope {
                ConversionProjectWindow(projectID: projectID, kind: .audio)
                    .environmentObject(conversions)
            }
        }
        .defaultSize(width: 1160, height: 820)
        .windowToolbarStyle(.unified)

        WindowGroup("Image Format Converter", id: "image-conversion-project", for: UUID.self) { $projectID in
            LanguageScope {
                ConversionProjectWindow(projectID: projectID, kind: .image)
                    .environmentObject(conversions)
            }
        }
        .defaultSize(width: 1160, height: 820)
        .windowToolbarStyle(.unified)

        WindowGroup("Finished Video Editing", id: "video-edit-project", for: UUID.self) { $projectID in
            LanguageScope {
                VideoEditProjectWindow(projectID: projectID)
                    .environmentObject(videoEdits)
            }
        }
        .defaultSize(width: 1320, height: 860)
        .windowToolbarStyle(.unified)

        Settings {
            LanguageScope {
                SettingsView()
                    .frame(width: 480, height: 240)
                    .navigationTitle(Text("Settings"))
            }
        }
    }
}
