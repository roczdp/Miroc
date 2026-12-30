import Foundation
import Combine

@MainActor
final class SizeExportProjectStore: ObservableObject {
    @Published private(set) var projects: [SizeExportProject] = []
    @Published var error: String?
    private(set) var paths: SizeExportPaths?
    private var sessions: [UUID: SizeExportModel] = [:]
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var finishing: [UUID: [Task<Void, Never>]] = [:]
    private var deleting: Set<UUID> = []
    init(paths: SizeExportPaths? = nil) {
        do { self.paths = try paths ?? .application(); try reload() } catch { self.error = error.localizedDescription }
    }
    func reload() throws {
        guard let paths else { return }
        try FileManager.default.createDirectory(at: paths.projects, withIntermediateDirectories: true)
        var loaded: [SizeExportProject] = []
        for directory in try FileManager.default.contentsOfDirectory(at: paths.projects, includingPropertiesForKeys: nil) where UUID(uuidString: directory.lastPathComponent) != nil {
            do {
                let project = try JSONDecoder().decode(SizeExportProject.self, from: Data(contentsOf: directory.appendingPathComponent("project.json")))
                guard project.version == 1, project.id.uuidString == directory.lastPathComponent else { throw CocoaError(.fileReadCorruptFile) }
                loaded.append(project)
            } catch { self.error = String(localized: "Some projects could not be loaded. Their files have been kept.") }
        }
        projects = loaded.sorted { $0.modifiedAt > $1.modifiedAt }
    }
    func write(_ project: SizeExportProject) throws {
        guard let paths else { throw CocoaError(.fileWriteUnknown) }
        let folder = paths.directory(project.id); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(project).write(to: folder.appendingPathComponent("project.json"), options: .atomic)
    }
    @discardableResult func create(name: String) throws -> SizeExportProject {
        var project = SizeExportProject(name: name)
        project.settings.safetyPercent = SizeExportPreferences.safetyPercent
        project.outputDirectory = SizeExportPreferences.directory
        project.outputBookmark = UserDefaults.standard.data(forKey: SizeExportPreferences.bookmarkKey)
        try write(project)
        projects.insert(project, at: 0)
        return project
    }
    func model(for id: UUID) -> SizeExportModel? {
        guard !deleting.contains(id) else { return nil }
        if let model = sessions[id] { return model }
        guard let project = projects.first(where: { $0.id == id }), let paths else { return nil }
        let model = SizeExportModel(project: project, cache: paths.cache(id)); sessions[id] = model
        model.onChange = { [weak self] snapshot in
            guard let self, !deleting.contains(id) else { return }
            if let index = projects.firstIndex(where: { $0.id == id }) { projects[index] = snapshot }
            pending[id]?.cancel()
            pending[id] = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)); try Task.checkCancellation() } catch { return }
                guard let self, !deleting.contains(id) else { return }
                do { try write(snapshot) } catch { self.error = error.localizedDescription }
            }
        }
        return model
    }
    func rename(_ id: UUID, to value: String) throws {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines); guard !name.isEmpty else { return }
        if let model = sessions[id] { model.rename(name); try write(model.snapshot()) }
        else if let index = projects.firstIndex(where: { $0.id == id }) { var p = projects[index]; p.name = name; p.modifiedAt = Date(); try write(p); projects[index] = p }
    }
    func flush() { for project in projects { do { try write(sessions[project.id]?.snapshot() ?? project) } catch { self.error = error.localizedDescription } } }
    func close(_ id: UUID) {
        pending.removeValue(forKey: id)?.cancel()
        guard let model = sessions.removeValue(forKey: id) else { return }
        model.onChange = nil
        finishing[id, default: []].append(model.stop())
        do { try write(model.snapshot()) } catch { self.error = error.localizedDescription }
    }
    func delete(_ id: UUID) async throws {
        guard deleting.insert(id).inserted, let paths else { return }; defer { deleting.remove(id) }
        close(id)
        for task in finishing.removeValue(forKey: id) ?? [] { await task.value }
        for url in [paths.directory(id), paths.cache(id)] where FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        projects.removeAll { $0.id == id }
    }
}
