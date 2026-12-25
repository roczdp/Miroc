import AVFoundation
import Combine
import Foundation

@MainActor
final class GIFProjectStore: ObservableObject {
    @Published private(set) var projects: [GIFProject] = []
    @Published var error: String?
    private(set) var paths: GIFProjectPaths?
    private var deletingIDs: Set<UUID> = []
    private var sessions: [UUID: VideoToGIFModel] = [:]
    private var subscriptions: [UUID: AnyCancellable] = [:]
    private var finishingTasks: [UUID: [Task<Void, Never>]] = [:]
    private var pendingSaves: [UUID: Task<Void, Never>] = [:]

    init(paths: GIFProjectPaths? = nil) {
        do {
            self.paths = try paths ?? GIFProjectPaths.application()
            try reload()
        } catch { self.error = error.localizedDescription }
    }

    func reload() throws {
        guard let paths else { return }
        try FileManager.default.createDirectory(at: paths.projects, withIntermediateDirectories: true)
        let directories = try FileManager.default.contentsOfDirectory(at: paths.projects, includingPropertiesForKeys: nil)
        var loaded: [GIFProject] = []
        for directory in directories where UUID(uuidString: directory.lastPathComponent) != nil {
            do {
                let project = try JSONDecoder().decode(GIFProject.self,
                    from: Data(contentsOf: directory.appendingPathComponent("project.json")))
                guard project.version == 1, project.id.uuidString == directory.lastPathComponent else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                loaded.append(project)
            } catch {
                self.error = String(localized: "Some projects could not be loaded. Their files have been kept.")
            }
        }
        projects = loaded.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    @discardableResult
    func create(name: String) throws -> GIFProject {
        let project = GIFProject(name: name)
        try write(project)
        projects.insert(project, at: 0)
        return project
    }

    func rename(_ id: UUID, to name: String) throws {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var project = projects[index]
        project.name = trimmed
        project.modifiedAt = Date()
        try write(project)
        projects[index] = project
    }

    func model(for id: UUID) -> VideoToGIFModel? {
        guard !deletingIDs.contains(id) else { return nil }
        if let existing = sessions[id] { return existing }
        guard let project = projects.first(where: { $0.id == id }), let paths else { return nil }
        let model = VideoToGIFModel(projectID: id, cacheDirectory: paths.cache(id))
        sessions[id] = model
        model.restore(project)
        subscriptions[id] = model.objectWillChange.sink { [weak self, weak model] in
            guard let self, let model else { return }
            self.pendingSaves[id]?.cancel()
            self.pendingSaves[id] = Task { [weak self, weak model] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, let model, !model.isRestoring, !model.isBusy else { return }
                self.save(model, id: id)
            }
        }
        return model
    }

    func flush() {
        for (id, model) in sessions where !model.isRestoring { save(model, id: id) }
    }

    func close(_ id: UUID) {
        pendingSaves.removeValue(forKey: id)?.cancel()
        guard let model = sessions.removeValue(forKey: id) else { return }
        subscriptions.removeValue(forKey: id)?.cancel()
        finishingTasks[id, default: []].append(model.stop())
        if !model.isRestoring { save(model, id: id) }
    }

    func delete(_ id: UUID) async throws {
        guard let paths else { throw CocoaError(.fileNoSuchFile) }
        guard deletingIDs.insert(id).inserted else { return }
        defer { deletingIDs.remove(id) }
        pendingSaves.removeValue(forKey: id)?.cancel()
        subscriptions.removeValue(forKey: id)?.cancel()
        if let model = sessions.removeValue(forKey: id) { finishingTasks[id, default: []].append(model.stop()) }
        for task in finishingTasks.removeValue(forKey: id) ?? [] { await task.value }
        // Wait for encoding and thumbnail writes before removing their directory.
        for url in [paths.cache(id), paths.directory(id)] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        projects.removeAll { $0.id == id }
    }

    private func save(_ model: VideoToGIFModel, id: UUID) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        var project = projects[index]
        project.state = model.projectState()
        if let source = model.source {
            project.sourceURL = source.url
            project.sourceBookmark = model.sourceBookmark
        }
        project.modifiedAt = Date()
        let thumbnailsChanged = projects[index].state.thumbnailCacheID != project.state.thumbnailCacheID
        do {
            try write(project)
            projects[index] = project
            if thumbnailsChanged { removeUnusedThumbnails(for: project) }
        } catch { self.error = error.localizedDescription }
    }

    private func removeUnusedThumbnails(for project: GIFProject) {
        guard let paths else { return }
        let manager = FileManager.default
        let keep = "Frames-\(project.state.thumbnailCacheID)"
        let files = (try? manager.contentsOfDirectory(at: paths.cache(project.id), includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("Frames-") && file.lastPathComponent != keep {
            try? manager.removeItem(at: file)
        }
    }

    private func write(_ project: GIFProject) throws {
        guard let paths else { throw CocoaError(.fileWriteUnknown) }
        let manager = FileManager.default
        try manager.createDirectory(at: paths.directory(project.id), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(project).write(to: paths.document(project.id), options: .atomic)
    }
}
