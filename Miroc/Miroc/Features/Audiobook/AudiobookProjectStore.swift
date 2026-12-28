import Combine
import Foundation

@MainActor
final class AudiobookProjectStore: ObservableObject {
    @Published private(set) var projects: [AudiobookProject] = []
    @Published var error: String?
    private(set) var paths: AudiobookPaths?
    private var sessions: [UUID: AudiobookModel] = [:]
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var finishing: [UUID: Task<Void, Never>] = [:]
    private var deleting: Set<UUID> = []
    init(paths: AudiobookPaths? = nil) {
        do {
            let paths = try paths ?? .application(); self.paths = paths
            try FileManager.default.createDirectory(at: paths.projects, withIntermediateDirectories: true)
            for folder in try FileManager.default.contentsOfDirectory(at: paths.projects, includingPropertiesForKeys: nil) where UUID(uuidString: folder.lastPathComponent) != nil {
                do {
                    let project = try JSONDecoder().decode(AudiobookProject.self, from: Data(contentsOf: folder.appendingPathComponent("project.json")))
                    guard project.version == 1, project.id.uuidString == folder.lastPathComponent else { throw CocoaError(.fileReadCorruptFile) }
                    projects.append(project)
                } catch { self.error = String(localized: "Some projects could not be loaded. Their files have been kept.") }
            }
            projects.sort { $0.modifiedAt > $1.modifiedAt }
        } catch { self.error = error.localizedDescription }
    }
    func write(_ project: AudiobookProject) throws {
        guard let paths else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: paths.directory(project.id), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(project).write(to: paths.directory(project.id).appendingPathComponent("project.json"), options: .atomic)
    }
    @discardableResult func create(name: String) throws -> AudiobookProject {
        let project = AudiobookProject(name: name); try write(project); projects.insert(project, at: 0); return project
    }
    func model(_ id: UUID) async -> AudiobookModel? {
        if let task = finishing[id] { await task.value; finishing[id] = nil }
        guard !deleting.contains(id) else { return nil }
        if let model = sessions[id] { return model }
        guard let project = projects.first(where: { $0.id == id }), let paths else { return nil }
        let model = AudiobookModel(project: project, directory: paths.directory(id), cache: paths.cache(id))
        model.onChange = { [weak self] snapshot in
            guard let self, !deleting.contains(id) else { return }
            if let index = projects.firstIndex(where: { $0.id == id }) { projects[index] = snapshot }
            pending[id]?.cancel()
            pending[id] = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, !deleting.contains(id) else { return }
                do { try write(snapshot) } catch { self.error = error.localizedDescription }
            }
        }
        sessions[id] = model; return model
    }
    func rename(_ id: UUID, name: String) throws {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines); guard !value.isEmpty else { return }
        if let model = sessions[id] { model.project.name = value; model.changed(); try write(model.project) }
        else if let index = projects.firstIndex(where: { $0.id == id }) {
            var project = projects[index]; project.name = value; project.modifiedAt = Date(); try write(project); projects[index] = project
        }
    }
    func flush() {
        for project in projects where !deleting.contains(project.id) {
            do { try write(sessions[project.id]?.project ?? project) } catch { self.error = error.localizedDescription }
        }
    }
    func close(_ id: UUID) {
        pending.removeValue(forKey: id)?.cancel()
        guard let model = sessions.removeValue(forKey: id) else { return }
        model.onChange = nil; finishing[id] = model.stop()
        do { try write(model.project) } catch { self.error = error.localizedDescription }
    }
    func delete(_ id: UUID) async throws {
        guard let paths else { throw CocoaError(.fileNoSuchFile) }
        guard deleting.insert(id).inserted else { return }
        defer { deleting.remove(id) }
        pending.removeValue(forKey: id)?.cancel()
        if let model = sessions.removeValue(forKey: id) { model.onChange = nil; await model.stop().value }
        await finishing.removeValue(forKey: id)?.value
        for folder in [paths.cache(id), paths.directory(id)] where FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        projects.removeAll { $0.id == id }
    }
}
