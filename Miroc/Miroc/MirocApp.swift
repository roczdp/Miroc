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
    var body: some Scene {
        Window("Miroc", id: "project-library") {
            LanguageScope {
                ContentView()
                    .environmentObject(projects)
                    .environmentObject(audiobooks)
            }
        }
        .defaultSize(width: 1080, height: 780)
        .windowToolbarStyle(.unified)

        .commands { GIFProjectCommands(store: projects) }
        .commands { AudiobookCommands(store: audiobooks) }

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

        Settings {
            LanguageScope {
                SettingsView()
                    .frame(width: 480, height: 240)
                    .navigationTitle(Text("Settings"))
            }
        }
    }
}
