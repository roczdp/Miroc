import SwiftUI
import AppKit

struct SettingsView: View {
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @AppStorage(ExtractionPreferences.formatKey) private var extractionFormat = ExtractionFormat.copy.rawValue
    @AppStorage(ExtractionPreferences.suffixKey) private var extractionSuffix = "_audio"
    @State private var extractionDirectory = ExtractionPreferences.directory
    @AppStorage(SizeExportPreferences.safetyKey) private var exportSafety = 5.0
    @State private var exportDirectory = SizeExportPreferences.directory
    @State private var error: String?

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
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Default output folder")
                        Text(extractionDirectory?.path ?? String(localized: "Choose when extracting"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                    Spacer()
                    Button("Browse…") { chooseExtractionDirectory() }
                }
                Picker("Default format", selection: $extractionFormat) {
                    ForEach(ExtractionFormat.allCases) { Text(LocalizedStringKey($0.title)).tag($0.rawValue) }
                }
                TextField("Filename suffix", text: $extractionSuffix)
            } header: {
                Text("Audio Extraction")
            } footer: {
                Text("Applied when importing new media. Audio processing automatically switches stream copy to AAC.")
            }
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Default output folder")
                        Text(exportDirectory?.path ?? String(localized: "Choose when exporting"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                    Spacer()
                    Button("Browse…") { chooseExportDirectory() }
                }
                HStack {
                    Text("Default safety margin")
                    Slider(value: $exportSafety, in: 0...20, step: 1)
                    Text(verbatim: "\(Int(exportSafety))%").monospacedDigit().frame(width: 34)
                }
            } header: {
                Text("Export & Size Control")
            } footer: {
                Text("Applied to new export projects. Safety margin reserves space for container metadata.")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("Unable to complete", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func chooseExportDirectory() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false; panel.directoryURL = exportDirectory
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try SizeExportPreferences.setDirectory(url); exportDirectory = url }
            catch { self.error = error.localizedDescription }
        }
    }

    private func chooseExtractionDirectory() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false; panel.directoryURL = extractionDirectory
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do { try ExtractionPreferences.setDirectory(url); extractionDirectory = url }
            catch { self.error = error.localizedDescription }
        }
    }
}
