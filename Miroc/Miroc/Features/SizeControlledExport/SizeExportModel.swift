import AppKit
import AVFoundation
import Combine

@MainActor
final class SizeExportModel: ObservableObject {
    @Published private(set) var project: SizeExportProject
    @Published private(set) var thumbnail: CGImage?
    @Published private(set) var busy = false
    @Published private(set) var exporting = false
    @Published private(set) var progress = ConversionProgress(fraction: 0, phase: "Ready to export")
    @Published private(set) var notice: String?
    @Published var error: String?
    @Published var replacementURL: URL?
    var onChange: ((SizeExportProject) -> Void)?
    let cache: URL
    private let inspector = ConversionService()
    private let service = SizeExportService()
    private var operation: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var stopped = false
    private var sourceGrant: (URL, Bool)?

    init(project: SizeExportProject, cache: URL) {
        self.project = project; self.cache = cache
        if let bytes = project.resultBytes, project.resultURL != nil {
            notice = Double(bytes) <= project.settings.targetMB * 1_000_000 ? "Export verified within target." : "Export exceeds the target. Use 2-pass for strict size control."
            progress = .init(fraction: 1, phase: "Export complete")
        }
        grantSource(); makePreview()
    }
    var settings: SizeExportSettings { project.settings }
    var plan: SizeExportPlan { SizeExportPlan(source: project.source, settings: settings) }
    var missing: Bool { project.source.map { !FileManager.default.fileExists(atPath: $0.resolvedURL.path) } ?? false }
    var outputName: String {
        project.outputName ?? (project.source?.url.deletingPathExtension().lastPathComponent ?? project.name) + "_target_\(settings.targetMB.formatted(.number.grouping(.never)))MB.mp4"
    }
    var outputDirectory: URL {
        project.outputDirectory.map { EditFiles.resolve($0, bookmark: project.outputBookmark) }
            ?? SizeExportPreferences.directory ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }
    var outputNameIsValid: Bool {
        let name = outputName.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = name.lowercased().hasSuffix(".mp4") ? String(name.dropLast(4)) : name
        return !stem.isEmpty && stem != "." && stem != ".." && !name.contains("/") && !name.contains(":") && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    var canExport: Bool { !stopped && !busy && !exporting && !missing && plan.feasible && outputNameIsValid }
    func snapshot() -> SizeExportProject { project }
    private func changed() { project.modifiedAt = Date(); onChange?(project) }
    func rename(_ name: String) { project.name = name; changed() }
    func update(_ change: (inout SizeExportSettings) -> Void) {
        guard !stopped, !exporting else { return }
        change(&project.settings)
        if !project.settings.targetMB.isFinite { project.settings.targetMB = 50 }
        if !project.settings.safetyPercent.isFinite { project.settings.safetyPercent = 5 }
        project.settings.targetMB = min(500, max(5, project.settings.targetMB))
        project.settings.safetyPercent = min(20, max(0, project.settings.safetyPercent))
        clearResult(); changed()
    }
    func setOutputName(_ name: String) { guard !exporting, !stopped else { return }; project.outputName = name; changed() }
    private func clearResult() { project.resultURL = nil; project.resultBookmark = nil; project.resultBytes = nil; notice = nil; progress = .init(fraction: 0, phase: "Ready to export") }
    func load(_ url: URL) {
        guard !busy, !exporting, !stopped else { return }
        busy = true
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                let source = try await inspector.inspect(url, kind: .video)
                try Task.checkCancellation()
                project.source = source; project.outputName = nil
                clearResult(); grantSource(); makePreview(); changed()
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
    private func grantSource() {
        let next = project.source.map { source -> (URL, Bool) in
            let url = source.resolvedURL; return (url, url.startAccessingSecurityScopedResource())
        }
        if let (url, grant) = sourceGrant, grant { url.stopAccessingSecurityScopedResource() }
        sourceGrant = next
    }
    private func makePreview() {
        previewTask?.cancel(); thumbnail = nil
        guard let source = project.source, !missing else { return }
        previewTask = Task {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source.resolvedURL))
            generator.maximumSize = CGSize(width: 400, height: 240); generator.appliesPreferredTrackTransform = true
            if let image = try? await generator.image(at: .zero).image, !Task.isCancelled { thumbnail = image }
        }
    }
    func chooseOutput() { chooseOutput(exportAfterSelection: false) }
    private func chooseOutput(exportAfterSelection: Bool) {
        guard !exporting, !busy, !stopped else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false; panel.directoryURL = outputDirectory
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self, !stopped, !exporting else { return }
            do {
                let grant = url.startAccessingSecurityScopedResource()
                defer { if grant { url.stopAccessingSecurityScopedResource() } }
                project.outputBookmark = try EditFiles.bookmark(url, readOnly: false)
                project.outputDirectory = url; changed()
                if exportAfterSelection { startExport() }
            } catch { self.error = error.localizedDescription }
        }
    }
    func startExport() {
        guard canExport else { return }
        guard project.outputDirectory != nil || SizeExportPreferences.directory != nil else { chooseOutput(exportAfterSelection: true); return }
        do {
            var workspace = ConversionWorkspace(); workspace.source = project.source
            workspace.outputDirectory = outputDirectory; workspace.outputName = outputName
            let destination = try ConversionFiles.destination(workspace: workspace, kind: .video)
            let grant = outputDirectory.startAccessingSecurityScopedResource()
            defer { if grant { outputDirectory.stopAccessingSecurityScopedResource() } }
            if FileManager.default.fileExists(atPath: destination.path) { replacementURL = destination }
            else { export(to: destination) }
        } catch { self.error = error.localizedDescription }
    }
    func export(to destination: URL) {
        guard canExport else { return }
        clearResult(); exporting = true
        let snapshot = project, directory = outputDirectory
        let grant = directory.startAccessingSecurityScopedResource()
        operation = Task {
            defer { exporting = false; operation = nil; if grant { directory.stopAccessingSecurityScopedResource() } }
            do {
                let bytes = try await service.export(snapshot, to: destination, cache: cache) { [weak self] value in
                    await self?.report(value)
                }
                project.resultURL = destination; project.resultBytes = bytes
                project.resultBookmark = try? EditFiles.bookmark(destination, readOnly: false)
                notice = Double(bytes) <= settings.targetMB * 1_000_000 ? "Export verified within target." : "Export exceeds the target. Use 2-pass for strict size control."
                changed()
            } catch is CancellationError {
                progress = .init(fraction: 0, phase: "Export cancelled")
            } catch { self.error = error.localizedDescription; progress = .init(fraction: 0, phase: "Export failed") }
        }
    }
    private func report(_ value: ConversionProgress) { progress = value }
    func cancel() { operation?.cancel() }
    func reveal() {
        guard let url = project.resultURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([EditFiles.resolve(url, bookmark: project.resultBookmark)])
    }
    func stop() -> Task<Void, Never> {
        stopped = true
        let tasks = [operation, previewTask].compactMap { $0 }; tasks.forEach { $0.cancel() }
        let granted = sourceGrant; sourceGrant = nil
        return Task {
            for task in tasks { await task.value }
            if let (url, grant) = granted, grant { url.stopAccessingSecurityScopedResource() }
        }
    }
}
