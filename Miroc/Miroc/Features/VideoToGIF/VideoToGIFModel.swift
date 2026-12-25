import AppKit
import AVFoundation
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor
final class VideoToGIFModel: ObservableObject {
    @Published private(set) var source: VideoSource?
    @Published private(set) var metadata: VideoMetadata?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var frames: [GIFFrame] = []
    @Published private(set) var selectedIDs: Set<Int> = []
    @Published private(set) var sampledClip: GIFClip?
    @Published private(set) var appliedFrames: [GIFFrame] = []
    @Published private(set) var appliedMode: GIFPlaybackMode = .fixed
    @Published private(set) var result: GIFResult?
    @Published private(set) var savedURL: URL?
    @Published private(set) var phase: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var selectionRevision = 0
    @Published private(set) var outputRevision = 0
    @Published private(set) var undoSelection: Set<Int>?
    @Published private(set) var choosingDestination = false
    @Published private(set) var isRestoring = false
    @Published private(set) var needsSource = false
    private(set) var sourceBookmark: Data?
    let projectID: UUID?
    private let cacheDirectory: URL?
    private var retainedState: GIFProjectState?
    private var restoringProject: GIFProject?
    private var savedFrameRecords: [GIFProjectFrame] = []
    private var thumbnailCacheID = UUID()
    private var suppressDiscard = false
    private var isStopped = false

    @Published var errorKey: String?
    @Published var errorDetail: String?
    @Published var step = 1
    @Published var focusedIndex = 0
    @Published var selectionInterval = 2
    @Published var start = 0.0
    @Published var end = 5.0
    @Published var fps = 10.0
    @Published var playbackMode: GIFPlaybackMode = .fixed
    @Published var crop = GIFCrop(x: 0, y: 0, width: 1, height: 1) {
        didSet { if oldValue != crop && !suppressDiscard { discardResult() } }
    }
    @Published var scale = 100.0 {
        didSet { if oldValue != scale && !suppressDiscard { discardResult() } }
    }
    @Published var locksAspectRatio = false

    private let service = VideoGIFService()
    private var task: Task<Void, Never>?
    private var operationID: UUID?
    private var cancelledTasks: [Task<Void, Never>] = []

    init(projectID: UUID? = nil, cacheDirectory: URL? = nil) {
        self.projectID = projectID
        self.cacheDirectory = cacheDirectory
    }

    var clip: GIFClip { GIFClip(start: start, end: end, fps: fps) }
    var isBusy: Bool { phase != nil || choosingDestination || isRestoring || isStopped }
    var framesAreCurrent: Bool { sampledClip == clip && !frames.isEmpty }
    var selectionIsCurrent: Bool {
        !appliedFrames.isEmpty && appliedFrames.map(\.id) == selectedFrames.map(\.id) && appliedMode == playbackMode
    }
    var hasUnappliedChanges: Bool { !framesAreCurrent || !selectionIsCurrent }
    var selectedFrames: [GIFFrame] { frames.filter { selectedIDs.contains($0.id) } }
    var selectionTimeline: GIFTimeline {
        GIFTimeline(clip: sampledClip ?? clip, frames: selectedFrames, mode: playbackMode)
    }
    var outputTimeline: GIFTimeline {
        GIFTimeline(clip: sampledClip ?? clip, frames: appliedFrames, mode: appliedMode)
    }
    var settings: GIFExportSettings { GIFExportSettings(crop: crop, scale: scale, mode: appliedMode) }
    var cropIsValid: Bool {
        metadata.map { crop.isValid(in: $0) } ?? false
    }
    var outputIsValid: Bool { cropIsValid && scale.isFinite && scale > 0 && scale <= 100 }
    var rangeIsValid: Bool {
        guard let metadata else { return false }
        let minimum = min(1, metadata.duration)
        return start.isFinite && end.isFinite && start >= 0 && end <= metadata.duration
            && end - start >= minimum - 0.000001 && end > start
    }
    var canExtract: Bool {
        guard let metadata else { return false }
        return !needsSource && source != nil && !isBusy && rangeIsValid && fps.isFinite && fps > 0 && fps <= metadata.fps + 0.000001
            && clip.frameCount > 0 && clip.frameCount <= GIFClip.maximumFrames
    }
    var canApplySelection: Bool { !needsSource && !isBusy && framesAreCurrent && !selectedIDs.isEmpty }
    var canEncode: Bool {
        !needsSource && source != nil && !isBusy && !hasUnappliedChanges && outputIsValid
            && outputTimeline.ticks.allSatisfy { $0 <= 65535 }
    }

    isolated deinit {
        task?.cancel()
        for cancelled in cancelledTasks { cancelled.cancel() }
        if projectID == nil, let url = result?.url { try? FileManager.default.removeItem(at: url) }
    }

    func load(_ url: URL) {
        guard !isBusy else { return }
        player?.pause()
        let candidate = VideoSource(url: url)
        let id = begin("Opening video…")
        task = Task { [weak self, service] in
            do {
                let metadata = try await service.inspect(candidate)
                let bookmark = try self?.bookmark(for: candidate.url)
                try Task.checkCancellation()
                guard let self, self.operationID == id else { return }
                self.source = candidate
                self.sourceBookmark = bookmark
                self.needsSource = false
                self.retainedState = nil
                self.restoringProject = nil
                self.savedFrameRecords = []
                self.thumbnailCacheID = UUID()
                self.metadata = metadata
                let player = AVPlayer(url: url)
                player.isMuted = true
                self.player = player
                self.start = 0
                self.end = min(5, metadata.duration)
                self.fps = metadata.frameRates.last(where: { $0 <= 10 }) ?? metadata.fps
                self.frames = []
                self.selectedIDs = []
                self.sampledClip = nil
                self.focusedIndex = 0
                self.selectionInterval = 2
                self.undoSelection = nil
                self.playbackMode = .fixed
                self.selectionRevision += 1
                self.resetOutput()
                self.step = 1
                self.finish(id)
            } catch {
                self?.fail(error, id: id, fallback: "The video could not be opened. Try another file.")
            }
        }
    }

    func projectState() -> GIFProjectState {
        // A missing source or cancelled restore must never erase the saved frame decisions.
        if let retainedState { return retainedState }
        var state = GIFProjectState()
        state.metadata = metadata
        state.start = start; state.end = end; state.fps = fps
        state.sampledClip = sampledClip
        state.frames = savedFrameRecords
        state.thumbnailCacheID = thumbnailCacheID
        state.selectedIDs = selectedIDs
        state.appliedIDs = Set(appliedFrames.map(\.id))
        state.playbackMode = playbackMode; state.appliedMode = appliedMode
        state.crop = crop; state.scale = scale; state.locksAspectRatio = locksAspectRatio
        state.step = step; state.focusedIndex = focusedIndex
        state.selectionInterval = selectionInterval
        state.undoSelection = undoSelection; state.savedURL = savedURL; state.preview = result
        return state
    }

    private func bookmark(for url: URL) throws -> Data? {
        guard projectID != nil else { return nil }
        return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                    includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func restore(_ project: GIFProject, relocatingTo url: URL? = nil) {
        guard !isRestoring else { return }
        retainedState = project.state
        restoringProject = project
        isRestoring = true
        needsSource = false
        let id = begin("Opening project…")
        task = Task { [weak self, service] in
            do {
                var resolved = url ?? project.sourceURL
                if url == nil, let bookmark = project.sourceBookmark {
                    var stale = false
                    if let bookmarked = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                                  relativeTo: nil, bookmarkDataIsStale: &stale) { resolved = bookmarked }
                }
                let candidate = resolved.map(VideoSource.init)
                var metadata: VideoMetadata?
                if let candidate {
                    if url != nil { metadata = try await service.inspect(candidate) }
                    else { metadata = try? await service.inspect(candidate) }
                }
                if let expected = project.state.metadata, let inspected = metadata,
                   expected.width != inspected.width || expected.height != inspected.height
                    || abs(expected.duration - inspected.duration) >= 0.1 || abs(expected.fps - inspected.fps) >= 0.01 {
                    if url != nil { throw ProjectRestoreError.differentVideo }
                    metadata = nil
                }
                try Task.checkCancellation()
                guard let self, self.operationID == id else { return }
                let source = metadata == nil ? nil : candidate
                let bookmark = try source.map { try self.bookmark(for: $0.url) } ?? nil
                let cache = self.cacheDirectory ?? FileManager.default.temporaryDirectory
                let thumbnails = cache.appendingPathComponent("Frames-\(project.state.thumbnailCacheID)")
                let frames = try await service.restoreFrames(project.state.frames, source: source, cache: thumbnails)
                if source != nil, !frames.isEmpty { try await service.cacheFrames(frames, in: thumbnails) }
                try Task.checkCancellation()
                guard self.operationID == id else { return }
                self.suppressDiscard = true
                let state = project.state
                self.source = source
                self.sourceBookmark = bookmark ?? project.sourceBookmark
                self.metadata = metadata ?? state.metadata
                self.player = source.map { let player = AVPlayer(url: $0.url); player.isMuted = true; return player }
                self.start = state.start; self.end = state.end; self.fps = state.fps
                self.sampledClip = state.sampledClip
                self.savedFrameRecords = state.frames
                self.thumbnailCacheID = state.thumbnailCacheID
                self.frames = frames
                self.selectedIDs = state.selectedIDs
                self.appliedFrames = frames.filter { state.appliedIDs.contains($0.id) }
                self.playbackMode = state.playbackMode; self.appliedMode = state.appliedMode
                self.crop = state.crop; self.scale = state.scale; self.locksAspectRatio = state.locksAspectRatio
                self.focusedIndex = min(max(0, state.focusedIndex), max(0, frames.count - 1))
                self.selectionInterval = state.selectionInterval
                self.undoSelection = state.undoSelection
                self.savedURL = state.savedURL.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                self.result = state.preview.flatMap { preview in
                    preview.url.deletingLastPathComponent().standardizedFileURL == cache.standardizedFileURL
                        && FileManager.default.fileExists(atPath: preview.url.path) ? preview : nil
                }
                self.step = min(3, max(1, state.step))
                self.needsSource = project.sourceURL != nil && source == nil
                if !self.needsSource { self.retainedState = nil; self.restoringProject = nil }
                self.suppressDiscard = false
                self.isRestoring = false
                self.selectionRevision += 1; self.outputRevision += 1
                self.finish(id)
            } catch {
                guard let self, self.operationID == id else { return }
                self.isRestoring = false
                self.needsSource = project.sourceURL != nil
                self.fail(error, id: id, fallback: "The project could not be opened.")
            }
        }
    }

    func locateSource(_ url: URL) {
        guard !isBusy, let project = restoringProject else { return }
        restore(project, relocatingTo: url)
    }

    func recordStart() {
        guard !isBusy, let time = player?.currentTime().seconds, time.isFinite else { return }
        start = max(0, min(metadata?.duration ?? 0, time))
    }

    func recordEnd() {
        guard !isBusy, let time = player?.currentTime().seconds, time.isFinite else { return }
        end = max(0, min(metadata?.duration ?? 0, time))
    }

    func seek(_ time: Double) {
        guard time.isFinite else { return }
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 60000),
                     toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Commit step 1 only on success; a failed or cancelled extraction preserves the old work.
    func extract() {
        guard canExtract, let source else { return }
        player?.pause()
        let clip = clip
        let id = begin("Extracting frames…")
        task = Task { [weak self, service] in
            do {
                let frames = try await service.extract(source, clip: clip) { [weak self] value in
                    await self?.setProgress(value, id: id)
                }
                try Task.checkCancellation()
                guard let self, self.operationID == id else { return }
                let thumbnailID = UUID()
                if let cache = self.cacheDirectory {
                    try await service.cacheFrames(frames, in: cache.appendingPathComponent("Frames-\(thumbnailID)"))
                    try Task.checkCancellation()
                    guard self.operationID == id else { return }
                }
                self.frames = frames
                self.thumbnailCacheID = thumbnailID
                self.savedFrameRecords = frames.map { GIFProjectFrame(id: $0.id, requestedTime: $0.requestedTime, actualTime: $0.actualTime) }
                self.selectedIDs = Set(frames.map(\.id))
                self.sampledClip = clip
                self.focusedIndex = 0
                self.selectionInterval = 2
                self.undoSelection = nil
                self.playbackMode = .fixed
                self.selectionRevision += 1
                self.resetOutput()
                self.step = 2
                self.finish(id)
            } catch {
                self?.fail(error, id: id, fallback: "Frames could not be extracted. Try a different clip.")
            }
        }
    }

    func toggleFrame(_ id: Int) {
        guard !isBusy, frames.contains(where: { $0.id == id }) else { return }
        undoSelection = selectedIDs
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    func selectAll(_ selected: Bool) {
        guard !isBusy else { return }
        undoSelection = selectedIDs
        selectedIDs = selected ? Set(frames.map(\.id)) : []
    }

    func invertSelection() {
        guard !isBusy else { return }
        undoSelection = selectedIDs
        selectedIDs = Set(frames.map(\.id)).subtracting(selectedIDs)
    }

    func selectEvery(_ interval: Int) {
        guard !isBusy, interval > 0, interval <= GIFClip.maximumFrames else { return }
        undoSelection = selectedIDs
        selectedIDs = Set(frames.enumerated().filter { $0.offset % interval == 0 }.map { $0.element.id })
    }

    func undoFrameSelection() {
        guard !isBusy, let previous = undoSelection else { return }
        selectedIDs = previous
        undoSelection = nil
    }

    /// Every application, even with identical IDs, discards all step 3 work.
    func applySelection() {
        guard canApplySelection else { return }
        let frames = selectedFrames
        let mode = playbackMode
        resetOutput()
        appliedFrames = frames
        appliedMode = mode
        step = 3
    }

    func resetCrop() {
        guard let metadata else { return }
        crop = metadata.fullCrop
    }

    func generate() { encode(to: nil) }

    func export() {
        guard canEncode else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = (source?.url.deletingPathExtension().lastPathComponent ?? "Miroc") + ".gif"
        choosingDestination = true
        panel.begin { [weak self] response in
            guard let self else { return }
            self.choosingDestination = false
            guard response == .OK, let url = panel.url else { return }
            self.encode(to: url)
        }
    }

    func encode(to destination: URL?) {
        guard canEncode, let source, let clip = sampledClip else { return }
        let frames = appliedFrames
        let settings = settings
        if let result, !FileManager.default.fileExists(atPath: result.url.path) { self.result = nil }
        let cached = result
        let directory = cacheDirectory
        let id = begin(destination == nil ? "Creating GIF…" : "Exporting GIF…")
        task = Task { [weak self, service] in
            do {
                let encoded: GIFResult
                if let cached { encoded = cached }
                else {
                    encoded = try await service.encode(source, clip: clip, frames: frames, settings: settings, directory: directory) { [weak self] value in
                        await self?.setProgress(value * (destination == nil ? 1 : 0.95), id: id)
                    }
                }
                guard let self, self.operationID == id, !Task.isCancelled else {
                    if cached == nil { try? FileManager.default.removeItem(at: encoded.url) }
                    return
                }
                self.result = encoded
                if let destination {
                    try await service.save(encoded, to: destination)
                    guard self.operationID == id, !Task.isCancelled else { return }
                    self.savedURL = destination
                }
                self.progress = 1
                self.finish(id)
            } catch {
                self?.fail(error, id: id, fallback: destination == nil
                    ? "The GIF could not be created. Try fewer frames or a smaller size."
                    : "The GIF could not be saved. Choose another location and try again.")
            }
        }
    }

    func revealSavedFile() {
        guard let savedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([savedURL])
    }

    func stop() -> Task<Void, Never> {
        isStopped = true
        cancel()
        let pending = cancelledTasks
        cancelledTasks = []
        player?.pause()
        return Task { for running in pending { await running.value } }
    }

    func cancel() {
        if let task { task.cancel(); cancelledTasks.append(task) }
        task = nil
        operationID = nil
        phase = nil
        progress = 0
    }

    private func resetOutput() {
        appliedFrames = []
        appliedMode = .fixed
        crop = metadata?.fullCrop ?? GIFCrop(x: 0, y: 0, width: 1, height: 1)
        scale = 100
        locksAspectRatio = false
        outputRevision += 1
        discardResult()
    }

    private func begin(_ phase: String) -> UUID {
        let id = UUID()
        operationID = id
        self.phase = phase
        progress = 0
        errorKey = nil
        errorDetail = nil
        return id
    }

    private func finish(_ id: UUID) {
        guard operationID == id else { return }
        phase = nil
        operationID = nil
        task = nil
    }

    private func setProgress(_ value: Double, id: UUID) {
        guard operationID == id else { return }
        progress = value
    }

    private func fail(_ error: Error, id: UUID, fallback: String) {
        guard operationID == id else { return }
        finish(id)
        guard !(error is CancellationError) else { return }
        errorKey = (error as? VideoGIFError)?.messageKey ?? fallback
        errorDetail = error is VideoGIFError ? nil : error.localizedDescription
    }

    private func discardResult() {
        if let url = result?.url { try? FileManager.default.removeItem(at: url) }
        result = nil
        savedURL = nil
    }
}

private enum ProjectRestoreError: LocalizedError {
    case differentVideo
    var errorDescription: String? {
        String(localized: "Choose the original video. Its dimensions, duration, and frame rate must match the project.")
    }
}
