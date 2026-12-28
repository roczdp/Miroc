import AppKit
import AVFoundation
import Combine

@MainActor
final class ConversionModel: ObservableObject {
    @Published var project: ConversionProject { didSet { onChange?(project) } }
    @Published private(set) var busy = false
    @Published private(set) var operation = ""
    @Published private(set) var progress = ConversionProgress(fraction: 0, phase: "Ready to convert")
    @Published private(set) var paused = false
    @Published private(set) var imagePreview: ConversionImagePreview?
    @Published private(set) var previewBusy = false
    @Published private(set) var previewError: String?
    @Published private(set) var waveform: [Float] = []
    @Published private(set) var waveformBusy = false
    @Published private(set) var player: AVPlayer?
    @Published private(set) var missing = false
    @Published var error: String?
    let capabilities = ConversionCapabilities.detect()
    let cache: URL
    let service = ConversionService()
    var onChange: ((ConversionProject) -> Void)?
    private var task: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var waveTask: Task<Void, Never>?
    private var control = ConversionControl()
    private var playingURL: URL?
    private var playingGrant = false
    private var revision = UUID()
    private var waveRevision = UUID()
    private var stopped = false
    private var previewRevision = UUID()

    init(project: ConversionProject, cache: URL) {
        self.project = project; self.cache = cache
        if let url = project.workspace.source?.resolvedURL {
            let grant = url.startAccessingSecurityScopedResource()
            missing = !FileManager.default.isReadableFile(atPath: url.path)
            if grant { url.stopAccessingSecurityScopedResource() }
        }
        preparePreview()
    }
    var kind: ConversionKind { project.kind }
    var workspace: ConversionWorkspace { project.workspace }
    var canConvert: Bool { !stopped && !busy && !missing && workspace.source != nil && workspace.outputDirectory != nil && !workspace.outputName.isEmpty }
    var hasResult: Bool { workspace.resultURL != nil }
    var canPause: Bool { busy && operation == "convert" && kind == .audio }

    func update(_ edit: (inout ConversionWorkspace) -> Void) {
        guard !stopped else { return }
        guard !busy else { return }
        var next = workspace; let oldSettings = next.settings; let oldExtension = next.fileExtension(for: kind)
        edit(&next)
        if next.settings.videoCodec == "prores" { next.settings.videoContainer = "mov"; if !["422", "422hq"].contains(next.settings.videoProfile) { next.settings.videoProfile = "422" } }
        else if ["422", "422hq"].contains(next.settings.videoProfile) { next.settings.videoProfile = "main" }
        if next.settings.videoCodec == "h264" { next.settings.videoProfile = "main"; next.settings.hdrMode = "sdr" }
        if next.settings.audioFormat == "opus" { next.settings.sampleRate = 48000 }
        if next.settings.audioFormat == "mp3", next.settings.sampleRate > 48000 { next.settings.sampleRate = 48000 }
        let ext = next.fileExtension(for: kind)
        if oldExtension != ext && !next.outputName.isEmpty { next.outputName = (next.outputName as NSString).deletingPathExtension + "." + ext }
        next.resultURL = nil; next.resultBookmark = nil; next.resultBytes = nil
        project.workspace = next; project.modifiedAt = Date()
        if oldSettings != next.settings && kind == .image { scheduleImagePreview() }
    }
    func rename(_ value: String) { let value = value.trimmingCharacters(in: .whitespacesAndNewlines); guard !value.isEmpty else { return }; project.name = value; project.modifiedAt = Date() }

    func load(_ url: URL, relocating: Bool = false) {
        guard !stopped else { return }
        guard !busy else { return }
        busy = true; operation = "import"; error = nil
        progress = .init(fraction: 0, phase: "Inspecting source…")
        let targetKind = kind; let ticket = UUID(); revision = ticket
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await service.inspect(url, kind: targetKind)
                try Task.checkCancellation()
                guard revision == ticket else { return }
                if relocating, let old = project.workspace.source {
                    let matching = old.bytes == source.bytes && old.width == source.width && old.height == source.height && abs(old.duration - source.duration) < 0.05
                    guard matching else { throw ConversionError.message("This file does not match the missing source. Use Replace File to import a different file.") }
                }
                var next = project.workspace; next.source = source
                if !relocating {
                    next.resultURL = nil; next.resultBookmark = nil; next.resultBytes = nil
                    next.outputName = source.url.deletingPathExtension().lastPathComponent + "_converted." + next.fileExtension(for: targetKind)
                    if source.channels > 2 { next.settings.channels = 2 }
                    if source.hdr && next.settings.videoCodec != "h264" && next.settings.videoCodec != "prores" { next.settings.videoProfile = "main10" }
                }
                project.workspace = next; project.modifiedAt = Date(); missing = false
                try? FileManager.default.removeItem(at: cache.appendingPathComponent("audio-wave.json"))
                progress = .init(fraction: 0, phase: "Ready to convert")
                busy = false; operation = ""; preparePreview()
            } catch is CancellationError { if revision == ticket { busy = false; operation = ""; progress = .init(fraction: 0, phase: "Cancelled") } }
            catch { if revision == ticket { self.error = error.localizedDescription; busy = false; operation = "" } }
        }
    }

    func chooseOutput() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose output folder")
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                do { let bookmark = try ConversionFiles.bookmark(url, readOnly: false); self.update { $0.outputDirectory = url; $0.outputBookmark = bookmark } }
                catch { self.error = error.localizedDescription }
            }
        }
    }

    func convert(replace: Bool = false) {
        guard canConvert else { return }
        busy = true; operation = "convert"; paused = false; error = nil; player?.pause()
        previewTask?.cancel(); waveTask?.cancel(); previewBusy = false; waveformBusy = false
        control = ConversionControl()
        let workspace = workspace, kind = kind, control = control
        let ticket = UUID(); revision = ticket
        progress = .init(fraction: 0, phase: "Preparing conversion…")
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await service.export(workspace, kind: kind, replace: replace, control: control) { [weak model = self] state in
                    await model?.receiveProgress(state, ticket: ticket)
                }
                guard revision == ticket else { return }
                var next = project.workspace; next.resultURL = result.url; next.resultBytes = result.bytes
                let resultFolder = workspace.outputDirectory.map { ConversionFiles.resolve($0, bookmark: workspace.outputBookmark) }
                let grant = resultFolder?.startAccessingSecurityScopedResource() ?? false; defer { if grant { resultFolder?.stopAccessingSecurityScopedResource() } }
                next.resultBookmark = try? ConversionFiles.bookmark(result.url, readOnly: false)
                project.workspace = next; project.modifiedAt = Date()
                progress = .init(fraction: 1, phase: "Conversion complete")
            } catch is CancellationError { if revision == ticket { progress = .init(fraction: 0, phase: "Cancelled") } }
            catch { if revision == ticket { self.error = error.localizedDescription; progress.phase = "Conversion failed" } }
            if revision == ticket { busy = false; operation = ""; paused = false; if kind == .image { scheduleImagePreview() } }
        }
    }
    private func receiveProgress(_ state: ConversionProgress, ticket: UUID) { if revision == ticket { progress = state } }
    func cancel() { task?.cancel(); paused = false }
    func togglePause() { guard canPause else { return }; paused.toggle(); let value = paused; Task { await control.setPaused(value) } }
    func stop() -> Task<Void, Never> {
        stopped = true; revision = UUID(); previewRevision = UUID(); waveRevision = UUID()
        task?.cancel(); previewTask?.cancel(); waveTask?.cancel(); player?.pause(); releasePlayer()
        let tasks = [task, previewTask, waveTask].compactMap { $0 }
        return Task { for task in tasks { await task.value } }
    }
    private func releasePlayer() { player?.pause(); player = nil; if playingGrant { playingURL?.stopAccessingSecurityScopedResource() }; playingURL = nil; playingGrant = false }
    func preparePreview() {
        releasePlayer(); previewTask?.cancel(); waveTask?.cancel(); waveRevision = UUID(); imagePreview = nil; waveform = []; previewError = nil
        previewBusy = false; waveformBusy = false
        guard let source = workspace.source, !missing else { return }
        if kind == .image { scheduleImagePreview(); return }
        let url = source.resolvedURL; playingURL = url; playingGrant = url.startAccessingSecurityScopedResource(); player = AVPlayer(url: url)
        if kind == .audio {
            waveformBusy = true
            let waveTicket = waveRevision
            waveTask = Task { [weak self] in
                guard let self else { return }
                do { let values = try await service.waveform(source, cache: cache.appendingPathComponent("audio-wave.json")); try Task.checkCancellation(); waveform = values }
                catch is CancellationError { }
                catch { if waveRevision == waveTicket { previewError = error.localizedDescription } }
                if waveRevision == waveTicket { waveformBusy = false }
            }
        }
    }
    func scheduleImagePreview() {
        previewTask?.cancel(); imagePreview = nil; previewError = nil
        guard kind == .image, let source = workspace.source, !missing else { return }
        previewBusy = true
        let settings = workspace.settings; let ticket = UUID(); previewRevision = ticket
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let preview = try await service.imagePreview(source, settings: settings)
                try Task.checkCancellation()
                if previewRevision == ticket { imagePreview = preview }
            } catch is CancellationError { }
            catch { if previewRevision == ticket { previewError = error.localizedDescription } }
            if previewRevision == ticket { previewBusy = false }
        }
    }
    func reveal() {
        guard let url = workspace.resultURL else { return }
        let directory = workspace.outputDirectory.map { ConversionFiles.resolve($0, bookmark: workspace.outputBookmark) }
        let access = directory?.startAccessingSecurityScopedResource() ?? false
        defer { if access { directory?.stopAccessingSecurityScopedResource() } }
        NSWorkspace.shared.activateFileViewerSelecting([ConversionFiles.resolve(url, bookmark: workspace.resultBookmark)])
    }
    var estimate: String? {
        guard let source = workspace.source else { return nil }
        let settings = workspace.settings
        let bytes: Double
        switch kind {
        case .video:
            if settings.videoCodec == "prores" { return nil }
            let plan = VideoConversionPlan(source: source, settings: settings)
            bytes = source.duration * (Double(plan.bitrate!) + (settings.videoAudio == "none" ? 0 : Double(settings.audioKbps * 1000))) / 8
        case .audio:
            if ["mp3", "aac", "opus"].contains(settings.audioFormat) { bytes = source.duration * Double(settings.audioKbps * 1000) / 8 }
            else if ["wav", "aiff"].contains(settings.audioFormat) { bytes = source.duration * (settings.sampleRate > 0 ? settings.sampleRate : source.sampleRate) * Double(settings.channels > 0 ? settings.channels : source.channels) * Double(settings.bitDepth) / 8 }
            else { return nil }
        case .image:
            guard let preview = imagePreview else { return nil }
            bytes = Double(preview.encodedBytes) * Double(source.width * source.height) / Double(preview.before.width * preview.before.height)
        }
        guard bytes.isFinite, bytes >= 0, bytes < Double(Int64.max) else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
