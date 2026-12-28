import SwiftUI

struct ConversionProjectListView: View {
    let kind: ConversionKind
    @EnvironmentObject private var store: ConversionProjectStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.locale) private var locale
    @State private var search = ""
    @State private var deleting: ConversionProject?
    @State private var renaming: ConversionProject?
    @State private var name = ""

    private var kindProjects: [ConversionProject] { store.projects(for: kind) }

    private var projects: [ConversionProject] {
        kindProjects.filter {
            search.isEmpty || $0.name.localizedStandardContains(search)
                || ($0.workspace.source?.url.lastPathComponent.localizedStandardContains(search) ?? false)
        }.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(LocalizedStringKey(kind.projectsTitle)).font(.title2.weight(.semibold))
                    Text("Your projects are saved automatically. Open one to continue editing.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: create) { Label("New project", systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
            }
            .padding(24)
            if !kindProjects.isEmpty {
                HStack {
                    Text("\(kindProjects.count) projects").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    TextField("Search projects", text: $search)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                }
                .padding(.horizontal, 24).padding(.bottom, 14)
            }
            Divider()
            if kindProjects.isEmpty {
                ContentUnavailableView {
                    Label(LocalizedStringKey(kind.emptyTitle), systemImage: kind.symbol)
                } description: {
                    Text(LocalizedStringKey(kind.emptyDescription))
                } actions: {
                    Button("New project", action: create).buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if projects.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(projects) { project in
                            row(project)
                                .contextMenu {
                                    Button("Open project") { open(project) }
                                    Button("Rename…") { name = project.name; renaming = project }
                                    Divider()
                                    Button("Delete…", role: .destructive) { deleting = project }
                                }
                        }
                    }
                    .padding(24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background)
        .alert("Delete this project?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete project", role: .destructive) {
                guard let project = deleting else { return }
                Task {
                    do {
                        try await store.delete(project.id)
                        dismissWindow(id: project.kind.windowID, value: project.id)
                    } catch { store.error = error.localizedDescription }
                    deleting = nil
                }
            }
        } message: {
            Text("This deletes the project, its intermediate files, and its cached previews. Original media and exported files are kept.")
        }
        .alert("Rename project", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Project name", text: $name)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                if let project = renaming {
                    do { try store.rename(project.id, to: name) } catch { store.error = error.localizedDescription }
                }
                renaming = nil
            }
        }
        .alert("Unable to complete", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
    }

    private func row(_ project: ConversionProject) -> some View {
        HStack(spacing: 16) {
            Image(systemName: project.kind.symbol)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tint)
                .frame(width: 62, height: 62)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: project.name).font(.headline).lineLimit(1)
                if let source = project.workspace.source?.url {
                    Text(verbatim: source.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text("No source selected").font(.caption).foregroundStyle(.secondary)
                }
                Text(project.modifiedAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            Text(LocalizedStringKey(project.kind.title)).font(.caption).foregroundStyle(.secondary)
            Button("Open project") { open(project) }
            Menu {
                Button("Rename…") { name = project.name; renaming = project }
                Button("Delete…", role: .destructive) { deleting = project }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel(Text("Project actions"))
        }
        .padding(16)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { open(project) }
        .accessibilityElement(children: .contain)
    }

    private func open(_ project: ConversionProject) { openWindow(id: project.kind.windowID, value: project.id) }

    private func create() {
        do { open(try store.create(name: AppLocalization.string(kind.untitledProject, locale: locale), kind: kind)) }
        catch { store.error = error.localizedDescription }
    }
}

struct ConversionProjectWindow: View {
    let projectID: UUID?
    let kind: ConversionKind
    @EnvironmentObject private var store: ConversionProjectStore
    @State private var model: ConversionModel?

    var body: some View {
        Group {
            if let projectID, let project = store.projects.first(where: { $0.id == projectID && $0.kind == kind }) {
                if let model {
                    FormatConverterView(model: model)
                        .navigationTitle(project.name)
                } else {
                    ProgressView().task { model = store.model(for: projectID) }
                }
            } else {
                ContentUnavailableView("Project unavailable", systemImage: "folder.badge.questionmark")
            }
        }
        .frame(minWidth: 980, minHeight: 700)
        .onDisappear {
            if let projectID { store.close(projectID) }
            model = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            store.flush()
        }
        .alert("Unable to save project", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
    }
}

struct ConversionProjectCommands: Commands {
    @ObservedObject var store: ConversionProjectStore
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Menu("Format Converter") {
                ForEach(ConversionKind.allCases) { kind in
                    Button(LocalizedStringKey(kind.newProjectTitle)) {
                        do {
                            let project = try store.create(name: AppLocalization.string(kind.untitledProject, locale: language.locale), kind: kind)
                            openWindow(id: kind.windowID, value: project.id)
                        } catch { store.error = error.localizedDescription }
                    }
                }
            }
        }
    }
}
