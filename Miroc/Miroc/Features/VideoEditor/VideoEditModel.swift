import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

@MainActor
final class VideoEditModel: ObservableObject {
    @Published private(set) var project: VideoEditProject
    @Published private(set) var player: AVPlayer?
    @Published private(set) var playhead = 0.0
    @Published private(set) var isPlaying = false
    @Published private(set) var thumbnails: [CGImage] = []
    @Published private(set) var waveform: [Float] = []
    @Published private(set) var cues: [EditSubtitle] = []
    @Published private(set) var busy = false
    @Published private(set) var exporting = false
    @Published private(set) var progress = 0.0
    @Published private(set) var preparingPreview = false
    @Published private(set) var trimming = false
    @Published var loops = false
    @Published var error: String?
    @Published var notice: String?
    @Published var exportSaveFailureURL: URL?
    @Published private(set) var exportSaveFailureReason = ""
    @Published var exportReplacementURL: URL?
    var onChange: ((VideoEditProject) -> Void)?
    let cache: URL
    private let service = VideoEditService()
    private var operation: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var imagesTask: Task<Void, Never>?
    private var observer: Any?
    private var granted: [(URL, Bool)] = []
    private var revision = UUID()
    private var stopped = false
    private var selectedOutput: URL?

    init(project: VideoEditProject, cache: URL) {
        self.project = project; self.cache = cache
        playhead = project.playhead
        cues = (try? EditFiles.parseSRT(project.srt)) ?? []
        grantMedia()
        if project.source != nil && !missing { rebuildPreview(); makePreviews() }
    }
    var settings: VideoEditSettings { project.settings }
    var source: EditMedia? { project.source }
    var missing: Bool { source.map { !FileManager.default.fileExists(atPath: $0.resolvedURL.path) } ?? false }
    var audioMissing: Bool { project.audio.map { !FileManager.default.fileExists(atPath: $0.resolvedURL.path) } ?? false }
    var canExport: Bool { source != nil && !missing && !audioMissing && !busy && !exporting && !preparingPreview && !trimming && !stopped }
    var outputName: String { project.outputName ?? (source?.url.deletingPathExtension().lastPathComponent ?? project.name) + "-edited.mp4" }
    var outputNameIsValid: Bool {
        let name = outputName.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = name.lowercased().hasSuffix(".mp4") ? String(name.dropLast(4)) : name
        return !stem.isEmpty && stem != "." && stem != ".." && !name.contains("/") && !name.contains(":") && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    var outputFilename: String {
        let name = outputName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.lowercased().hasSuffix(".mp4") ? String(name.dropLast(4)) + ".mp4" : name + ".mp4"
    }
    var outputDirectory: URL {
        project.outputURL.map { EditFiles.resolve($0, bookmark: project.outputBookmark).deletingLastPathComponent() }
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }
    func setOutputName(_ name: String) {
        guard !exporting, !stopped else { return }
        project.outputName = name; changed()
    }
    func normalizeOutputName() { if outputNameIsValid { setOutputName(outputFilename) } }
    func configureOutput(_ url: URL) {
        guard !exporting, !stopped else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        selectedOutput = url
        project.outputURL = url; project.outputName = url.lastPathComponent
        project.outputBookmark = try? EditFiles.bookmark(url, readOnly: false)
        changed()
    }
    func exportConfiguredOutput() {
        guard canExport, outputNameIsValid else { return }
        normalizeOutputName()
        let granted = selectedOutput ?? project.outputURL.flatMap { url in
            project.outputBookmark.map { EditFiles.resolve(url, bookmark: $0) }
        }
        guard let destination = granted, destination.lastPathComponent == outputFilename else {
            chooseExport(); return
        }
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() } }
        if FileManager.default.fileExists(atPath: destination.path) { exportReplacementURL = destination }
        else { export(to: destination) }
    }
    var outputRect: CGRect { source.map { settings.crop.pixels(width: $0.width, height: $0.height) } ?? .zero }
    var estimatedBytes: Int64 {
        let area = max(0.05, settings.crop.width * settings.crop.height)
        let bitrate = min(35_000_000, max(1_000_000, (source?.bitrate ?? 8_000_000) * area))
        let audio = project.audio != nil || (source?.hasAudio == true && !settings.muteOriginal) ? 192_000.0 : 0
        return Int64((bitrate + audio) * settings.duration / 8 * 1.03)
    }
    var currentSubtitle: String { cues.filter { $0.start <= playhead && $0.end > playhead }.map(\.text).joined(separator: "\n") }
    private var meter: EditAudioMeter?
    var level: Double { isPlaying ? min(1, meter?.peak ?? 0) : 0 }
    func snapshot() -> VideoEditProject { var value = project; value.playhead = playhead; return value }
    private func changed() {
        project.modifiedAt = Date(); project.playhead = playhead
        onChange?(project)
    }
    func rename(_ name: String) { project.name = name; changed() }
    func setZoom(canvas: Double? = nil, timeline: Double? = nil) {
        if let canvas { project.canvasZoom = canvas }
        if let timeline { project.timelineZoom = timeline }
        changed()
    }
    func update(_ edit: (inout VideoEditSettings) -> Void, rebuild: Bool = true) {
        guard !exporting else { return }
        var next = settings
        edit(&next)
        if let source {
            next.start = min(max(0, next.start), max(0, source.duration - 1 / source.fps))
            next.end = min(source.duration, max(next.start + 1 / source.fps, next.end))
            playhead = min(next.end, max(next.start, playhead))
        }
        project.settings = next
        // Interactive trim updates only change geometry and duration. Save and rebuild once
        // on mouse-up, retaining the current player throughout the drag.
        guard !trimming else { return }
        changed()
        if rebuild { rebuildPreview() }
    }
    @discardableResult
    func beginTrimming() -> Bool {
        guard source != nil, !busy, !exporting, !stopped else { return false }
        if trimming { return true }
        pause()
        previewTask?.cancel()
        revision = UUID()
        preparingPreview = false
        trimming = true
        return true
    }
    func trim(start: Bool, to time: Double) {
        guard trimming, time.isFinite, let source else { return }
        update({ settings in
            if start { settings.start = min(max(0, time), settings.end - 1 / source.fps) }
            else { settings.end = min(source.duration, max(settings.start + 1 / source.fps, time)) }
        }, rebuild: false)
    }
    func endTrimming() {
        guard trimming else { return }
        trimming = false
        changed()
        rebuildPreview()
    }
    func setAspect(_ aspect: String) {
        guard let source else { return }
        let ratios = ["16:9": 16.0 / 9, "9:16": 9.0 / 16, "1:1": 1.0, "4:3": 4.0 / 3]
        update({ $0.aspect = aspect; $0.crop = ratios[aspect].map { EditCrop.fitted(ratio: $0, sourceWidth: source.width, sourceHeight: source.height) } ?? EditCrop() }, rebuild: false)
    }
    func load(_ url: URL, relocating: Bool = false) {
        guard !busy && !exporting else { return }
        busy = true
        operation = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; operation = nil }
            do {
                let media = try await service.inspect(url, video: true)
                try Task.checkCancellation()
                if relocating, let previous = source {
                    guard previous.width == media.width, previous.height == media.height, abs(previous.duration - media.duration) < 0.1 else {
                        throw VideoEditError.message(String(localized: "This video does not match the saved source. Use Import to replace the video."))
                    }
                }
                pause(); clearPlayer()
                project.source = media
                if !relocating {
                    project.settings = VideoEditSettings(); project.settings.end = media.duration
                    project.audio = nil; project.srt = ""; project.subtitleName = nil; cues = []
                    playhead = 0; project.resultURL = nil; project.resultBookmark = nil
                }
                thumbnails = []; waveform = []
                grantMedia(); changed(); rebuildPreview(); makePreviews()
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
    func importAudio(_ url: URL) {
        guard !busy && !exporting else { return }
        busy = true
        operation = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; operation = nil }
            do {
                let media = try await service.inspect(url, video: false)
                try Task.checkCancellation()
                project.audio = media; grantMedia(); changed(); rebuildPreview(); makePreviews()
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
    func removeAudio() { pause(); project.audio = nil; grantMedia(); changed(); rebuildPreview(); makePreviews() }
    func importSRT(_ url: URL) {
        let grant = url.startAccessingSecurityScopedResource(); defer { if grant { url.stopAccessingSecurityScopedResource() } }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            try saveSRT(text)
            project.subtitleName = url.lastPathComponent; changed()
        } catch { self.error = error.localizedDescription }
    }
    func saveSRT(_ text: String) throws {
        let parsed = try EditFiles.parseSRT(text)
        project.srt = text; cues = parsed; changed()
    }
    func removeSRT() { project.srt = ""; project.subtitleName = nil; cues = []; changed() }
    func seek(_ sourceTime: Double) {
        pause()
        playhead = max(settings.start, min(settings.end, sourceTime))
        player?.seek(to: CMTime(seconds: (playhead - settings.start) / settings.speed, preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func frame(_ direction: Double) { seek(playhead + direction / (source?.fps ?? 30)) }
    func togglePlayback() {
        if isPlaying { pause(); changed(); return }
        guard let player, !preparingPreview, !trimming else { return }
        if playhead >= settings.end - 0.02 { seek(settings.start) }
        isPlaying = true; player.play()
    }
    func pause() { player?.pause(); isPlaying = false }
    private func rebuildPreview() {
        previewTask?.cancel(); pause()
        guard source != nil, !missing, !stopped else { return }
        preparingPreview = true
        let snapshot = project, token = UUID(); revision = token
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(160))
                let composition = try await service.compose(snapshot, cropped: false)
                try Task.checkCancellation()
                guard token == revision, !stopped else { return }
                clearPlayer()
                let item = AVPlayerItem(asset: composition.asset)
                item.videoComposition = composition.video; item.audioMix = composition.audio
                meter = composition.meter
                item.audioTimePitchAlgorithm = snapshot.settings.preservePitch ? .spectral : .varispeed
                let player = AVPlayer(playerItem: item)
                player.actionAtItemEnd = .pause
                self.player = player
                player.seek(to: CMTime(seconds: max(0, (playhead - settings.start) / settings.speed), preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: { _ in })
                observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1 / 30.0, preferredTimescale: 60000), queue: .main) { [weak self] time in
                    Task { @MainActor [weak self] in
                        guard let self, isPlaying, time.seconds.isFinite else { return }
                        playhead = min(settings.end, settings.start + time.seconds * settings.speed)
                        if time.seconds >= settings.duration - 0.025 {
                            if loops { seek(settings.start); isPlaying = true; self.player?.play() }
                            else { pause(); playhead = settings.end; changed() }
                        }
                    }
                }
                preparingPreview = false
            } catch is CancellationError {} catch { if token == revision { preparingPreview = false; self.error = error.localizedDescription } }
        }
    }
    private func makePreviews() {
        imagesTask?.cancel()
        guard let source else { return }
        let audio = project.audio
        imagesTask = Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await service.previews(source, audio: audio)
                try Task.checkCancellation()
                thumbnails = data.thumbnails; waveform = data.waveform
            } catch is CancellationError {} catch { notice = String(localized: "Timeline previews could not be generated. Editing and export are still available.") }
        }
    }
    func export(to url: URL) {
        guard canExport else { return }
        pause(); exporting = true; progress = 0; exportSaveFailureURL = nil; notice = nil
        let snapshot = project
        operation = Task { [weak self] in
            guard let self else { return }
            defer { exporting = false; operation = nil }
            do {
                try await service.export(snapshot, to: url, cache: cache) { [weak self] fraction in
                    await self?.reportProgress(fraction)
                }
                project.resultURL = url; project.resultBookmark = try? EditFiles.bookmark(url, readOnly: false)
                selectedOutput = url
                project.outputURL = url; project.outputName = url.lastPathComponent; project.outputBookmark = project.resultBookmark
                changed(); notice = String(localized: "Video exported successfully.")
            } catch is CancellationError {
            } catch VideoEditError.saveExportFailed(let destination, let message) {
                exportSaveFailureReason = message; exportSaveFailureURL = destination
            } catch { self.error = error.localizedDescription }
        }
    }
    func chooseExport() {
        chooseExport(suggesting: exportSaveFailureURL)
    }
    func chooseOutput() { chooseExport(suggesting: nil, exportAfterSelection: false) }
    func chooseExport(suggesting previous: URL?, exportAfterSelection: Bool = true) {
        guard !busy, !exporting, !stopped, !exportAfterSelection || canExport else { return }
        exportSaveFailureURL = nil
        let panel = NSSavePanel(); panel.allowedContentTypes = [.mpeg4Movie]
        panel.directoryURL = previous?.deletingLastPathComponent() ?? outputDirectory
        panel.nameFieldStringValue = previous?.lastPathComponent ?? (outputNameIsValid ? outputFilename : "Untitled-edited.mp4")
        if !exportAfterSelection { panel.title = String(localized: "Output Destination"); panel.prompt = String(localized: "Choose…") }
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.configureOutput(url)
                if exportAfterSelection { self.export(to: url) }
            }
        }
    }
    func reveal() {
        guard let url = project.resultURL else { return }
        let resolved = EditFiles.resolve(url, bookmark: project.resultBookmark)
        let access = resolved.startAccessingSecurityScopedResource(); defer { if access { resolved.stopAccessingSecurityScopedResource() } }
        NSWorkspace.shared.activateFileViewerSelecting([resolved])
    }
    private func reportProgress(_ value: Double) { progress = value }
    func cancel() { operation?.cancel(); Task { await service.discardCachedExport() } }
    private func grantMedia() {
        let next = ([project.source, project.audio].compactMap { $0 }).map { media -> (URL, Bool) in let url = media.resolvedURL; return (url, url.startAccessingSecurityScopedResource()) }
        for (url, grant) in granted where grant { url.stopAccessingSecurityScopedResource() }
        granted = next
    }
    private func clearPlayer() {
        if let observer { player?.removeTimeObserver(observer); self.observer = nil }
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
    }
    func stop() -> Task<Void, Never> {
        stopped = true; pause(); clearPlayer()
        project.playhead = playhead
        let tasks = [operation, previewTask, imagesTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        let grants = granted; granted = []
        return Task {
            for task in tasks { await task.value }
            await service.discardCachedExport()
            for (url, grant) in grants where grant { url.stopAccessingSecurityScopedResource() }
        }
    }
}
