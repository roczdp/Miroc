import AppKit
import AVFoundation
import Combine

@MainActor
final class AudioExtractionModel: ObservableObject {
    @Published private(set) var project: AudioExtractionProject
    @Published private(set) var waveform: [[Float]] = []
    @Published private(set) var busy = false
    @Published private(set) var preparingPreview = false
    @Published private(set) var loadingWaveform = false
    @Published private(set) var exporting = false
    @Published private(set) var progress = 0.0
    @Published private(set) var playhead: Double
    @Published private(set) var isPlaying = false
    @Published private(set) var player: AVPlayer?
    @Published var error: String?
    @Published var notice: String?
    @Published var replacementURLs: [URL] = []
    var onChange: ((AudioExtractionProject) -> Void)?
    let cache: URL
    private let service = AudioExtractionService()
    private var operation: Task<Void, Never>?
    private var waveTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var meter: EditAudioMeter?
    private var grant: (URL, Bool)?
    private var stopped = false
    private var previewOffset = 0.0
    private var trimActive = false
    private var previewFile: URL?

    init(project: AudioExtractionProject, cache: URL) {
        self.project = project; self.cache = cache; playhead = project.playhead
        grantSource()
        if source != nil, !missing { rebuildMedia() }
    }
    var source: ExtractionSource? { project.source }
    var settings: ExtractionSettings { project.settings }
    var selectedTracks: [ExtractionTrack] { source?.tracks.filter { project.selectedTrackIDs.contains($0.id) } ?? [] }
    var previewTrack: ExtractionTrack? { source?.tracks.first { $0.id == project.previewTrackID } }
    var missing: Bool { source.map { !FileManager.default.fileExists(atPath: $0.resolvedURL.path) } ?? false }
    var canExtract: Bool { source != nil && !missing && !selectedTracks.isEmpty && settings.duration > 0 && ExtractionFiles.validName(project.outputName) && !busy && !exporting && !stopped }
    var level: Double { isPlaying ? min(1, (meter?.peak ?? 0) * project.volume) : 0 }
    var directory: URL? { project.outputDirectory.map { EditFiles.resolve($0, bookmark: project.outputBookmark) } }
    var estimatedBytes: Int64 {
        selectedTracks.reduce(0) { sum, track in
            let rate = settings.sampleRate > 0 ? settings.sampleRate : track.sampleRate
            let channels = settings.channels > 0 ? settings.channels : min(2, track.channels)
            let bitrate: Double = switch settings.effectiveFormat {
            case .copy: track.bitrate > 0 ? track.bitrate : track.sampleRate * Double(track.channels) * 16
            case .aac, .mp3: Double(settings.bitrate * 1000)
            case .alac: rate * Double(channels) * 24 * 0.6
            case .wav: rate * Double(channels) * 24
            }
            return sum + Int64(bitrate * settings.duration / 8 * 1.02)
        }
    }
    var outputSummary: String {
        guard let track = selectedTracks.first else { return "—" }
        let ext = settings.fileExtension(track: track).uppercased()
        return "\(ext) · \(ExtractionFiles.timecode(settings.duration))"
    }
    func snapshot() -> AudioExtractionProject { var value = project; value.playhead = playhead; return value }
    private func changed() {
        guard !stopped else { return }
        project.modifiedAt = Date(); project.playhead = playhead; onChange?(project)
    }
    func rename(_ name: String) { project.name = name; changed() }
    func setOutputName(_ name: String) { guard !exporting else { return }; project.outputName = name; changed() }
    func setZoom(_ value: Double) { project.zoom = min(16, max(1, value)); changed() }
    func setVolume(_ value: Double) { project.volume = value; player?.volume = Float(value); changed() }
    func toggleLoop() { project.loops.toggle(); changed() }
    func update(_ edit: (inout ExtractionSettings) -> Void) {
        guard !exporting, !busy, !stopped else { return }
        let previous = settings
        var next = settings; edit(&next)
        let duration = source?.duration ?? 0
        next.start = min(max(0, next.start), max(0, duration - 0.001))
        next.end = min(duration, max(next.start + 0.001, next.end))
        next.fadeInDuration = min(30, max(0.01, next.fadeInDuration))
        next.fadeOutDuration = min(30, max(0.01, next.fadeOutDuration))
        next.targetLUFS = min(-5, max(-36, next.targetLUFS))
        project.settings = next
        player?.currentItem?.forwardPlaybackEndTime = CMTime(seconds: max(0, next.end - previewOffset), preferredTimescale: 60000)
        playhead = min(next.end, max(next.start, playhead))
        guard !trimActive else { return }
        changed()
        if previous.processesAudio || next.processesAudio { rebuildPreview() }
        else { seek(playhead) }
    }
    func beginTrim() {
        guard !exporting, !busy else { return }
        if !trimActive { trimActive = true; pause(); previewTask?.cancel(); preparingPreview = false }
    }
    func trim(start: Bool, to value: Double) {
        guard trimActive else { return }
        update { s in
            if start { s.start = min(max(0, value), s.end - 0.001) }
            else { s.end = max(s.start + 0.001, min(source?.duration ?? 0, value)) }
        }
    }
    func endTrim() {
        guard trimActive else { return }; trimActive = false; changed()
        if settings.processesAudio { rebuildPreview() } else { seek(playhead) }
    }
    func toggleTrack(_ id: Int32) {
        guard !exporting else { return }
        if project.selectedTrackIDs.contains(id) { project.selectedTrackIDs.remove(id) }
        else { project.selectedTrackIDs.insert(id) }
        if project.previewTrackID == nil || !project.selectedTrackIDs.contains(project.previewTrackID!) {
            project.previewTrackID = selectedTracks.first?.id ?? source?.tracks.first?.id
            rebuildMedia()
        }
        changed()
    }
    func selectPreviewTrack(_ id: Int32) {
        guard !exporting, project.previewTrackID != id else { return }
        project.previewTrackID = id; changed(); rebuildMedia()
    }
    func load(_ url: URL, relocating: Bool = false) {
        guard !busy, !exporting, !stopped else { return }
        busy = true; pause(); notice = nil
        operation = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; operation = nil }
            do {
                let media = try await service.inspect(url)
                try Task.checkCancellation()
                if relocating, let source {
                    guard abs(media.duration - source.duration) < 0.1,
                          media.tracks.map(\.codec) == source.tracks.map(\.codec),
                          media.tracks.map(\.channels) == source.tracks.map(\.channels) else {
                        throw ExtractionError.message(String(localized: "This media does not match the saved source. Use Import to replace it."))
                    }
                    let selectedNumbers = Set(source.tracks.filter { self.project.selectedTrackIDs.contains($0.id) }.map(\.number))
                    let previewNumber = source.tracks.first { $0.id == self.project.previewTrackID }?.number
                    project.selectedTrackIDs = Set(media.tracks.filter { selectedNumbers.contains($0.number) }.map(\.id))
                    project.previewTrackID = media.tracks.first { $0.number == previewNumber }?.id
                } else {
                    project.settings = ExtractionSettings(); project.settings.end = media.duration
                    project.settings.format = ExtractionPreferences.format
                    project.selectedTrackIDs = Set(media.tracks.prefix(1).map(\.id)); project.previewTrackID = media.tracks.first?.id
                    project.outputName = media.url.deletingPathExtension().lastPathComponent + ExtractionPreferences.suffix
                    if project.outputDirectory == nil, let defaultDirectory = ExtractionPreferences.directory {
                        project.outputDirectory = defaultDirectory
                        project.outputBookmark = UserDefaults.standard.data(forKey: ExtractionPreferences.bookmarkKey)
                    }
                    project.zoom = 1; project.resultURLs = []; project.resultBookmarks = []; playhead = 0
                }
                waveTask?.cancel(); previewTask?.cancel(); clearPlayer()
                project.source = media; waveform = []; grantSource(); changed(); rebuildMedia()
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
    func seek(_ value: Double) {
        pause()
        playhead = min(settings.end, max(settings.start, value))
        player?.seek(to: CMTime(seconds: max(0, playhead - previewOffset), preferredTimescale: 60000), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func step(_ direction: Double) { seek(playhead + direction * 0.01); changed() }
    func togglePlayback() {
        if isPlaying { pause(); changed(); return }
        guard let player, !preparingPreview, !busy, !exporting, !trimActive else { return }
        if playhead >= settings.end - 0.005 { seek(settings.start) }
        isPlaying = true; player.play()
    }
    func pause() { player?.pause(); isPlaying = false }
    private func rebuildMedia() { rebuildPreview(); makeWaveform() }
    private func rebuildPreview() {
        previewTask?.cancel(); pause()
        guard let id = project.previewTrackID, !missing, !stopped else { return }
        preparingPreview = true
        let snapshot = project
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let preview = try await service.preview(snapshot, trackID: id, cache: cache)
                do { try Task.checkCancellation() }
                catch { if let url = preview.fileURL { try? FileManager.default.removeItem(at: url) }; throw error }
                clearPlayer()
                previewFile = preview.fileURL
                meter = preview.meter; previewOffset = preview.offset
                let item = AVPlayerItem(asset: preview.asset); item.audioMix = preview.mix
                item.forwardPlaybackEndTime = CMTime(seconds: max(0, settings.end - previewOffset), preferredTimescale: 60000)
                let player = AVPlayer(playerItem: item); player.volume = Float(project.volume); player.actionAtItemEnd = .pause
                self.player = player
                seek(playhead)
                endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reachedEnd() }
                }
                observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1 / 30.0, preferredTimescale: 60000), queue: .main) { [weak self] time in
                    Task { @MainActor [weak self] in
                        guard let self, isPlaying, time.seconds.isFinite else { return }
                        playhead = min(settings.end, max(settings.start, time.seconds + previewOffset))
                        if playhead >= settings.end - 0.005 { reachedEnd() }
                    }
                }
                preparingPreview = false
            } catch is CancellationError {} catch { preparingPreview = false; self.error = error.localizedDescription }
        }
    }
    private func reachedEnd() {
        guard isPlaying else { return }
        if project.loops { seek(settings.start); isPlaying = true; player?.play() }
        else { pause(); playhead = settings.end; changed() }
    }
    private func makeWaveform() {
        waveTask?.cancel()
        guard let id = project.previewTrackID, !missing else { return }
        waveform = []; loadingWaveform = true
        let snapshot = project
        // Source identity prevents stale previews after replacing a file with matching track IDs.
        let filename = "wave-\(source?.identity.uuidString ?? "")-\(id).json"
        waveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let values = try await service.waveform(snapshot, trackID: id, cache: cache.appendingPathComponent(filename))
                try Task.checkCancellation(); waveform = values; loadingWaveform = false
            } catch is CancellationError {} catch { loadingWaveform = false; notice = String(localized: "The waveform could not be generated. Audio extraction is still available.") }
        }
    }
    func chooseDirectory(extractAfter: Bool = false) {
        guard !busy, !exporting, !stopped else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false; panel.title = String(localized: "Output Destination")
        panel.prompt = String(localized: "Choose…"); panel.directoryURL = directory
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                self.project.outputDirectory = url; self.project.outputBookmark = try? EditFiles.bookmark(url, readOnly: false); self.changed()
                if extractAfter { self.requestExtraction() }
            }
        }
    }
    func requestExtraction() {
        guard canExtract else { return }
        guard let directory else { chooseDirectory(extractAfter: true); return }
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        do {
            let destinations = try ExtractionFiles.destinations(project, directory: directory)
            replacementURLs = destinations.filter { FileManager.default.fileExists(atPath: $0.path) }
            if replacementURLs.isEmpty { extract() }
        } catch { self.error = error.localizedDescription }
    }
    func extract() {
        guard canExtract, let directory else { return }
        replacementURLs = []; pause(); exporting = true; progress = 0; notice = nil
        let snapshot = project
        operation = Task { [weak self] in
            guard let self else { return }
            let access = directory.startAccessingSecurityScopedResource()
            defer { if access { directory.stopAccessingSecurityScopedResource() } }
            defer { exporting = false; operation = nil }
            do {
                let results = try await service.extract(snapshot, directory: directory, cache: cache) { [weak self] value in await self?.reportProgress(value) }
                project.resultURLs = results
                project.resultBookmarks = results.map { (try? EditFiles.bookmark($0, readOnly: false)) ?? Data() }
                changed(); notice = String(localized: "Audio extracted successfully.")
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
    private func reportProgress(_ value: Double) { progress = value }
    func cancel() { operation?.cancel() }
    func reveal() {
        let urls = project.resultURLs.enumerated().map { index, url in EditFiles.resolve(url, bookmark: project.resultBookmarks.indices.contains(index) ? project.resultBookmarks[index] : nil) }
        let grants = urls.map { $0.startAccessingSecurityScopedResource() }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        for (url, access) in zip(urls, grants) where access { url.stopAccessingSecurityScopedResource() }
    }
    private func grantSource() {
        let next = source.map { ($0.resolvedURL, $0.resolvedURL.startAccessingSecurityScopedResource()) }
        if let (url, access) = grant, access { url.stopAccessingSecurityScopedResource() }
        grant = next
    }
    private func clearPlayer() {
        if let observer { player?.removeTimeObserver(observer); self.observer = nil }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        if let previewFile { try? FileManager.default.removeItem(at: previewFile); self.previewFile = nil }
    }
    func stop() -> Task<Void, Never> {
        stopped = true; pause(); clearPlayer()
        let tasks = [operation, waveTask, previewTask].compactMap { $0 }; tasks.forEach { $0.cancel() }
        let permission = grant; grant = nil
        return Task {
            for task in tasks { await task.value }
            if let (url, access) = permission, access { url.stopAccessingSecurityScopedResource() }
        }
    }
}
