import AppKit
import SwiftUI

struct AudiobookProjectListView: View {
    @EnvironmentObject private var store: AudiobookProjectStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.locale) private var locale
    @State private var search = ""
    @State private var deleting: AudiobookProject?
    @State private var renaming: AudiobookProject?
    @State private var name = ""
    private var projects: [AudiobookProject] {
        store.projects.filter { search.isEmpty || $0.name.localizedStandardContains(search) || $0.metadata.title.localizedStandardContains(search) }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Audiobook projects").font(.title2.weight(.semibold))
                    Text("Your projects are saved automatically. Open one to continue editing.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: create) { Label("New project", systemImage: "plus") }.buttonStyle(.borderedProminent)
            }.padding(24)
            if !store.projects.isEmpty {
                HStack {
                    Text("\(store.projects.count) projects").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    TextField("Search projects", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                }.padding(.horizontal, 24).padding(.bottom, 14)
            }
            Divider()
            if store.projects.isEmpty {
                ContentUnavailableView {
                    Label("No audiobook projects yet", systemImage: "book.closed")
                } description: { Text("Create a project to arrange audio, edit chapters and package an audiobook.") }
                actions: { Button("New project", action: create).buttonStyle(.borderedProminent) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if projects.isEmpty {
                ContentUnavailableView.search(text: search).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(projects) { project in
                            HStack(spacing: 16) {
                                if let file = project.coverFile, let paths = store.paths,
                                   let image = NSImage(contentsOf: paths.directory(project.id).appendingPathComponent(file)) {
                                    Image(nsImage: image).resizable().scaledToFill().frame(width: 62, height: 62).clipShape(RoundedRectangle(cornerRadius: 12))
                                } else {
                                    Image(systemName: "book.closed").font(.system(size: 26, weight: .light)).foregroundStyle(.tint)
                                        .frame(width: 62, height: 62).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                                }
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: project.name).font(.headline).lineLimit(1)
                                    Text("\(project.sources.count) audio files · \(audiobookTime(project.duration))").font(.caption).foregroundStyle(.secondary)
                                    Text(project.modifiedAt, format: .dateTime.year().month().day().hour().minute()).font(.caption).foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Text(LocalizedStringKey(project.result != nil ? "Exported" : ["Import & Sort", "Chapters & Preview", "Metadata & Package"][max(0, min(2, project.step - 1))]))
                                    .font(.caption).foregroundStyle(.secondary)
                                Button("Open project") { open(project) }
                                Menu {
                                    Button("Rename…") { name = project.name; renaming = project }
                                    Button("Delete…", role: .destructive) { deleting = project }
                                } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize()
                            }
                            .padding(16).background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
                            .contentShape(Rectangle()).onTapGesture(count: 2) { open(project) }
                            .contextMenu {
                                Button("Open project") { open(project) }
                                Button("Rename…") { name = project.name; renaming = project }
                                Button("Delete…", role: .destructive) { deleting = project }
                            }
                        }
                    }.padding(24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(.background)
        .alert("Delete this project?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete project", role: .destructive) {
                guard let project = deleting else { return }
                Task {
                    do { try await store.delete(project.id); dismissWindow(id: "audiobook-project", value: project.id) }
                    catch { store.error = error.localizedDescription }
                    deleting = nil
                }
            }
        } message: { Text("This deletes the project, cover copy, waveforms and temporary files. Original audio and exported audiobooks are kept.") }
        .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Project name", text: $name)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                if let project = renaming { do { try store.rename(project.id, name: name) } catch { store.error = error.localizedDescription } }
                renaming = nil
            }
        }
        .alert("Unable to complete", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
    }
    private func open(_ project: AudiobookProject) { openWindow(id: "audiobook-project", value: project.id) }
    private func create() {
        do { open(try store.create(name: AppLocalization.string("Untitled audiobook project", locale: locale))) }
        catch { store.error = error.localizedDescription }
    }
}

struct AudiobookProjectWindow: View {
    let projectID: UUID?
    @EnvironmentObject private var store: AudiobookProjectStore
    @State private var model: AudiobookModel?
    var body: some View {
        Group {
            if let projectID, store.projects.contains(where: { $0.id == projectID }) {
                if let model {
                    AudiobookView(model: model).navigationTitle(model.project.name)
                        .focusedSceneValue(\.audiobookSession, model)
                } else { ProgressView().task { model = await store.model(projectID) } }
            } else { ContentUnavailableView("Project unavailable", systemImage: "folder.badge.questionmark") }
        }
        .frame(minWidth: 960, minHeight: 700)
        .onDisappear { if let projectID { store.close(projectID) }; model = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in store.flush() }
        .alert("Unable to save project", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
    }
}

struct AudiobookSessionKey: FocusedValueKey { typealias Value = AudiobookModel }
extension FocusedValues {
    var audiobookSession: AudiobookModel? {
        get { self[AudiobookSessionKey.self] }
        set { self[AudiobookSessionKey.self] = newValue }
    }
}

struct AudiobookCommands: Commands {
    @ObservedObject var store: AudiobookProjectStore
    @FocusedValue(\.audiobookSession) private var session
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New audiobook project") {
                do {
                    let project = try store.create(name: AppLocalization.string("Untitled audiobook project", locale: language.locale))
                    openWindow(id: "audiobook-project", value: project.id)
                } catch { store.error = error.localizedDescription }
            }.keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save project") { store.flush() }.keyboardShortcut("s").disabled(session == nil)
        }
        CommandGroup(after: .undoRedo) {
            Button("Undo audiobook edit") { session?.undo() }.keyboardShortcut("z").disabled(session?.canUndo != true)
        }
    }
}

func audiobookTime(_ seconds: Double) -> String {
    let value = Int(max(0, seconds.isFinite ? seconds : 0))
    return String(format: "%02d:%02d:%02d", value / 3600, (value % 3600) / 60, value % 60)
}
