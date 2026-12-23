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
    @Published var errorKey: String?
    @Published var errorDetail: String?
    @Published var step = 1
    @Published var focusedIndex = 0
    @Published var start = 0.0
    @Published var end = 5.0
    @Published var fps = 10.0
    @Published var playbackMode: GIFPlaybackMode = .fixed
    @Published var crop = GIFCrop(x: 0, y: 0, width: 1, height: 1) {
        didSet { if oldValue != crop { discardResult() } }
    }
    @Published var scale = 100.0 {
        didSet { if oldValue != scale { discardResult() } }
    }
    @Published var locksAspectRatio = false

    private let service = VideoGIFService()
    private var task: Task<Void, Never>?
    private var operationID: UUID?

    var clip: GIFClip { GIFClip(start: start, end: end, fps: fps) }
    var isBusy: Bool { phase != nil || choosingDestination }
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
        return !isBusy && rangeIsValid && fps.isFinite && fps > 0 && fps <= metadata.fps + 0.000001
            && clip.frameCount > 0 && clip.frameCount <= GIFClip.maximumFrames
    }
    var canApplySelection: Bool { !isBusy && framesAreCurrent && !selectedIDs.isEmpty }
    var canEncode: Bool {
        !isBusy && !hasUnappliedChanges && outputIsValid
            && outputTimeline.ticks.allSatisfy { $0 <= 65535 }
    }

    isolated deinit {
        task?.cancel()
        if let url = result?.url { try? FileManager.default.removeItem(at: url) }
    }

    func load(_ url: URL) {
        guard !isBusy else { return }
        player?.pause()
        let candidate = VideoSource(url: url)
        let id = begin("Opening video…")
        task = Task { [weak self, service] in
            do {
                let metadata = try await service.inspect(candidate)
                try Task.checkCancellation()
                guard let self, self.operationID == id else { return }
                self.source = candidate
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
                self.frames = frames
                self.selectedIDs = Set(frames.map(\.id))
                self.sampledClip = clip
                self.focusedIndex = 0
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
        let cached = result
        let id = begin(destination == nil ? "Creating GIF…" : "Exporting GIF…")
        task = Task { [weak self, service] in
            do {
                let encoded: GIFResult
                if let cached { encoded = cached }
                else {
                    encoded = try await service.encode(source, clip: clip, frames: frames, settings: settings) { [weak self] value in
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

    func cancel() {
        task?.cancel()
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
