import SwiftUI

struct SettingsView: View {
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system

    var body: some View {
        Form {
            Section {
                Picker(selection: $language) {
                    Text("Follow System").tag(AppLanguage.system)
                    Text(verbatim: "English").tag(AppLanguage.english)
                    Text(verbatim: "简体中文").tag(AppLanguage.chinese)
                } label: {
                    Label("Language", systemImage: "globe")
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.language")
            } header: {
                Text("General")
            } footer: {
                Text("Language changes apply immediately to all windows. Unsupported system languages use English.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
