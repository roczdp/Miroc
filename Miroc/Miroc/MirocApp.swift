//
//  MirocApp.swift
//  Miroc
//
//  Created by Roc Zhao on 2026/12/22.
//

import SwiftUI

@main
struct MirocApp: App {
    var body: some Scene {
        WindowGroup {
            LanguageScope {
                ContentView()
            }
        }
        .defaultSize(width: 1080, height: 780)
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
