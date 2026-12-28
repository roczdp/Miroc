import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

@MainActor
final class AudiobookModel: ObservableObject {
    @Published var project: AudiobookProject
    @Published var phase: String?
    @Published var progress = 0.0
    @Published var error: String?
    @Published var selectedChapter: UUID?
    @Published var playhead = 0.0
    @Published var isPlaying = false
    @Published var waveform: [Float] = []
    @Published var visibleStart = 0.0
    @Published var visibleEnd = 0.0
    @Published var showResult = false
    @Published var missingIDs: Set<UUID> = []
    @Published var namingPreview: [String] = []
    let directory: URL
    let cache: URL
    let pipeline = AudioPipeline()
    private var task: Task<Void, Never>?
    private var waveTask: Task<Void, Never>?
    private var undoStates: [AudiobookProject] = []
    private var player: AVPlayer?
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var playingURL: URL?
    private var playingAccess = false
    private var playingOffset = 0.0
    private var stopped = false
    var onChange: ((AudiobookProject) -> Void)?

    init(project: AudiobookProject, directory: URL, cache: URL) {
        self.project = project; self.directory = directory; self.cache = cache
        selectedChapter = project.chapters.first?.id
        visibleEnd = project.duration
        validateSources()
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        // A previous process may have exited during a long export or waveform write.
        for file in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? [] {
            if file.lastPathComponent.hasPrefix("Export-") || file.pathExtension == "partial" { try? FileManager.default.removeItem(at: file) }
        }
        rebuildCaches()
    }
    var busy: Bool { task != nil }
    var selectedIndex: Int? { project.chapters.firstIndex { $0.id == selectedChapter } }
    var selectedEnd: Double { guard let index = selectedIndex else { return project.duration }; return index + 1 < project.chapters.count ? project.chapters[index + 1].start : project.duration }
    var canContinue: Bool { !project.sources.isEmpty && project.sources.allSatisfy(\.isValid) && missingIDs.isEmpty && !busy }
    var canPackage: Bool { project.metadataOnly ? project.canUpdateMetadata && !busy : canContinue }
    var canUndo: Bool { !undoStates.isEmpty && !busy }
    var coverURL: URL? { project.coverFile.map { directory.appendingPathComponent($0) } }

    func changed() {
        project.modifiedAt = Date()
        if !project.canUpdateMetadata { project.metadataOnly = false }
        onChange?(project)
    }
    func checkpoint() { undoStates.append(project); if undoStates.count > 30 { undoStates.removeFirst() } }
    func undo() {
        guard let previous = undoStates.popLast(), !busy else { return }
        pause(); project = previous; validateSources(); changed(); refreshWaveform()
    }
    func validateSources() {
        missingIDs = Set(project.sources.filter { source in
            let url = AudiobookFiles.resolve(source.url, bookmark: source.bookmark)
            let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
            return !FileManager.default.isReadableFile(atPath: url.path)
        }.map(\.id))
    }
    func rebuildCaches() {
        let needs = project.sources.filter { $0.isValid && !missingIDs.contains($0.id) && !FileManager.default.fileExists(atPath: cache.appendingPathComponent("\($0.id).wave").path) }
        let needsMetadata = project.sources.filter { $0.isValid && $0.codec == nil && !missingIDs.contains($0.id) }
        guard !needs.isEmpty || !needsMetadata.isEmpty else { refreshWaveform(); return }
        begin("Rebuilding waveform cache…")
        task = Task { [weak self] in
            guard let self else { return }; defer { finish(); refreshWaveform() }
            do {
                for source in needsMetadata {
                    let url = AudiobookFiles.resolve(source.url, bookmark: source.bookmark)
                    let inspected = try await pipeline.inspect(url, fallbackBookmark: source.bookmark)
                    try Task.checkCancellation(); guard !stopped else { return }
                    if inspected.fingerprint == source.fingerprint,
                       let current = project.sources.firstIndex(where: { $0.id == source.id }) {
                        project.sources[current].codec = inspected.codec
                        project.sources[current].bitrate = inspected.bitrate
                        project.sources[current].trackNumber = inspected.trackNumber
                        changed()
                    }
                }
                for (index, source) in needs.enumerated() {
                    let silent = try await pipeline.analyze(source, cache: cache)
                    try Task.checkCancellation(); guard !stopped else { return }
                    if let current = project.sources.firstIndex(where: { $0.id == source.id }) {
                        project.sources[current].isSilent = silent; project.sources[current].analyzed = true
                    }
                    progress = Double(index + 1) / Double(needs.count); changed()
                }
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
    func begin(_ phase: String) { self.phase = phase; progress = 0; pause() }
    func finish() { task = nil; phase = nil; progress = 0 }
    func cancel() { task?.cancel(); waveTask?.cancel() }
    func stop() -> Task<Void, Never> {
        stopped = true; cancel(); pause()
        if let observer { player?.removeTimeObserver(observer); self.observer = nil }
        let previous = task; let wave = waveTask
        return Task { await previous?.value; await wave?.value }
    }

    func importFiles(_ urls: [URL]) {
        guard !busy else { return }
        begin("Importing audio…")
        task = Task { [weak self] in
            guard let self else { return }
            // Keep folder grants alive throughout discovery, inspection and bookmark creation.
            let grants = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { grants.forEach { $0.stopAccessingSecurityScopedResource() }; finish() }
            do {
                let files = try await pipeline.discover(urls)
                var imported: [AudiobookSource] = []
                var hashes = Set(project.sources.filter { !$0.fingerprint.isEmpty }.map(\.fingerprint))
                for (index, file) in files.enumerated() {
                    try Task.checkCancellation()
                    if project.sources.contains(where: { $0.url.standardizedFileURL == file.standardizedFileURL }) { continue }
                    let source = try await pipeline.inspect(file)
                    if !source.fingerprint.isEmpty, !hashes.insert(source.fingerprint).inserted { continue }
                    imported.append(source); progress = Double(index + 1) / Double(max(1, files.count))
                }
                try Task.checkCancellation(); guard !stopped else { return }
                guard !imported.isEmpty else { return }
                checkpoint(); project.sources.append(contentsOf: imported)
                if project.naturalSort || project.sourceSort != nil { sortSources() }
                project.chapters = []; project.markers = []; project.result = nil; project.step = 1
                validateSources(); visibleStart = 0; visibleEnd = project.duration; changed()
                phase = "Checking audio and caching waveforms…"
                for (index, source) in project.sources.enumerated() where source.isValid {
                    do {
                        let silent = try await pipeline.analyze(source, cache: cache)
                        guard !stopped else { return }
                        if let current = project.sources.firstIndex(where: { $0.id == source.id }) {
                            project.sources[current].isSilent = silent; project.sources[current].analyzed = true
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        if let current = project.sources.firstIndex(where: { $0.id == source.id }) { project.sources[current].issue = error.localizedDescription }
                    }
                    progress = Double(index + 1) / Double(project.sources.count); changed()
                }
                refreshWaveform()
            } catch is CancellationError { changed() }
            catch { self.error = error.localizedDescription }
        }
    }
    func sortSources() {
        let order = project.sourceSort ?? .fileName
        project.sources = project.sources.enumerated().sorted { lhs, rhs in
            let a = lhs.element; let b = rhs.element
            switch order {
            case .trackNumber:
                if a.trackNumber != b.trackNumber { return (a.trackNumber ?? Int.max) < (b.trackNumber ?? Int.max) }
            case .duration:
                if a.duration != b.duration { return a.duration < b.duration }
            case .size:
                if a.size != b.size { return a.size < b.size }
            case .fileName: break
            }
            let comparison = project.naturalSort
                ? a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent)
                : a.url.lastPathComponent.localizedCaseInsensitiveCompare(b.url.lastPathComponent)
            return comparison == .orderedSame ? lhs.offset < rhs.offset : comparison == .orderedAscending
        }.map(\.element)
    }
    func setNaturalSort(_ enabled: Bool) {
        guard !busy else { return }
        checkpoint(); project.naturalSort = enabled
        if project.sourceSort == nil { project.sourceSort = .fileName }
        sortSources(); resetChapters(); changed()
    }
    func setSourceSort(_ order: AudiobookSourceSort) {
        guard !busy else { return }
        checkpoint(); project.sourceSort = order; sortSources(); resetChapters(); changed()
    }
    var duplicateIDs: Set<UUID> {
        var paths: Set<URL> = []; var hashes: Set<String> = []; var duplicates: Set<UUID> = []
        for source in project.sources {
            let repeatedPath = !paths.insert(source.url.standardizedFileURL).inserted
            let repeatedContent = !source.fingerprint.isEmpty && !hashes.insert(source.fingerprint).inserted
            if repeatedPath || repeatedContent { duplicates.insert(source.id) }
        }
        return duplicates
    }
    func removeDuplicates() {
        let ids = duplicateIDs
        if !ids.isEmpty { remove(ids) }
    }
    func move(_ id: UUID, before target: UUID) {
        guard !busy, id != target, let from = project.sources.firstIndex(where: { $0.id == id }),
              let to = project.sources.firstIndex(where: { $0.id == target }) else { return }
        checkpoint(); project.naturalSort = false; project.sourceSort = nil
        let source = project.sources.remove(at: from)
        project.sources.insert(source, at: to)
        resetChapters(); changed()
    }
    func remove(_ ids: Set<UUID>) {
        guard !busy, project.sources.contains(where: { ids.contains($0.id) }) else { return }; checkpoint()
        project.sources.removeAll { ids.contains($0.id) }; resetChapters(); validateSources(); changed()
    }
    func resetChapters() { project.chapters = []; project.markers = []; project.step = 1; pause() }
    func prepareChapters() {
        guard canContinue else { return }
        if !project.chapters.isEmpty { project.step = 2; changed(); select(project.chapters[0].id); return }
        begin("Generating chapters…")
        task = Task { [weak self] in
            guard let self else { return }; defer { finish() }
            var chapters: [AudiobookChapter] = []; var offset = 0.0
            for source in project.sources {
                if Task.isCancelled { return }
                let embedded = await pipeline.embeddedChapters(source)
                if embedded.isEmpty { chapters.append(AudiobookChapter(title: source.title, start: offset)) }
                else {
                    if embedded[0].start > 0.001 { chapters.append(AudiobookChapter(title: source.title, start: offset)) }
                    chapters += embedded.map { AudiobookChapter(title: $0.title, start: $0.start + offset) }
                }
                offset += source.duration
            }
            guard !stopped, !Task.isCancelled else { return }
            checkpoint(); project.chapters = chapters; project.step = 2; changed()
            if let first = chapters.first { select(first.id) }
        }
    }
    func select(_ id: UUID) {
        pause(); selectedChapter = id
        if let index = selectedIndex {
            playhead = project.chapters[index].start
            visibleStart = max(0, playhead - 2); visibleEnd = min(project.duration, selectedEnd + 2)
        }
        refreshWaveform()
    }
    func refreshWaveform() {
        waveTask?.cancel()
        let snapshot = project; let start = visibleStart; let end = visibleEnd; let cache = cache
        waveTask = Task { [weak self, pipeline] in
            let value = try? await pipeline.waveform(snapshot, cache: cache, start: start, end: end)
            guard !Task.isCancelled, let self, !stopped else { return }; waveform = value ?? []
        }
    }
    func zoom(_ factor: Double) {
        let length = min(project.duration, max(2, (visibleEnd - visibleStart) * factor))
        visibleStart = min(max(0, playhead - length / 2), max(0, project.duration - length)); visibleEnd = visibleStart + length
        refreshWaveform()
    }
    func boundary(_ value: Double, end: Bool) {
        guard value.isFinite, let index = selectedIndex, !busy else { return }
        let target = end ? index + 1 : index
        guard target > 0, target < project.chapters.count else { return }
        let low = project.chapters[target - 1].start + 0.05
        let high = target + 1 < project.chapters.count ? project.chapters[target + 1].start - 0.05 : project.duration - 0.05
        project.chapters[target].start = min(high, max(low, value)); changed()
    }
    func merge() {
        guard let index = selectedIndex, index + 1 < project.chapters.count else { return }
        checkpoint(); project.chapters.remove(at: index + 1); changed(); select(project.chapters[index].id)
    }
    func split() {
        guard let index = selectedIndex, playhead > project.chapters[index].start + 0.05, playhead < selectedEnd - 0.05 else { return }
        checkpoint(); let chapter = AudiobookChapter(title: project.chapters[index].title + " · 2", start: playhead)
        project.chapters.insert(chapter, at: index + 1); changed(); select(chapter.id)
    }
    func addMarker() { checkpoint(); project.markers.append(AudiobookMarker(title: "\(project.markers.count + 1)", time: playhead)); changed() }
    func convertMarker(_ id: UUID) {
        guard let marker = project.markers.first(where: { $0.id == id }), marker.time > 0.05, marker.time < project.duration - 0.05,
              !project.chapters.contains(where: { abs($0.start - marker.time) < 0.05 }) else { return }
        checkpoint(); project.chapters.append(AudiobookChapter(title: marker.title, start: marker.time)); project.chapters.sort { $0.start < $1.start }
        project.markers.removeAll { $0.id == id }; changed()
    }
    func applyNames() {
        checkpoint()
        for index in project.chapters.indices { project.chapters[index].title = namingPreview[index] }
        changed(); namingPreview = []
    }
    func seek(_ value: Double) {
        let resume = isPlaying; pause(); playhead = min(project.duration, max(0, value)); if resume { play() }
    }
    func togglePlayback() { isPlaying ? pause() : play() }
    func play() {
        guard !busy, project.duration > 0 else { return }
        if playhead >= project.duration - 0.01 { playhead = 0 }
        var offset = 0.0
        for source in project.sources where source.isValid {
            if playhead < offset + source.duration - 0.001 {
                releasePlayer()
                let url = AudiobookFiles.resolve(source.url, bookmark: source.bookmark)
                playingAccess = url.startAccessingSecurityScopedResource(); playingURL = url; playingOffset = offset
                let player = AVPlayer(url: url); self.player = player
                player.seek(to: CMTime(seconds: max(0, playhead - offset), preferredTimescale: 48000), toleranceBefore: .zero, toleranceAfter: .zero)
                observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] time in
                    MainActor.assumeIsolated {
                        guard let self, self.isPlaying else { return }
                        self.playhead = min(self.project.duration, self.playingOffset + time.seconds)
                    }
                }
                endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.isPlaying else { return }
                        let next = self.playingOffset + source.duration; self.pause(); self.playhead = next
                        if next < self.project.duration - 0.001 { self.play() }
                    }
                }
                isPlaying = true; player.play(); return
            }
            offset += source.duration
        }
    }
    func releasePlayer() {
        player?.pause()
        if let observer { player?.removeTimeObserver(observer); self.observer = nil }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver); self.endObserver = nil }
        player = nil
        if playingAccess { playingURL?.stopAccessingSecurityScopedResource() }
        playingURL = nil; playingAccess = false
    }
    func pause() { isPlaying = false; releasePlayer() }

    func importCover(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { error = "Unable to read this cover image."; return }
        let edge: CGFloat = min(2400, max(image.size.width, image.size.height))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(edge), pixelsHigh: Int(edge), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { error = "Unable to prepare the cover image."; return }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
        let side = min(image.size.width, image.size.height)
        image.draw(in: NSRect(x: 0, y: 0, width: edge, height: edge), from: NSRect(x: (image.size.width - side) / 2, y: (image.size.height - side) / 2, width: side, height: side), operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        do {
            let assets = directory.appendingPathComponent("Assets"); try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
            guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { return }
            try data.write(to: assets.appendingPathComponent("cover.jpg"), options: .atomic)
            project.coverFile = "Assets/cover.jpg"; changed()
        } catch { self.error = error.localizedDescription }
    }
    func relocate(_ id: UUID, to url: URL) {
        guard !busy, let index = project.sources.firstIndex(where: { $0.id == id }) else { return }
        begin("Checking replacement…")
        task = Task { [weak self] in
            guard let self else { return }; defer { finish() }
            do {
                let source = try await pipeline.inspect(url)
                let expected = project.sources[index]
                guard source.isValid, source.fingerprint == expected.fingerprint else { throw AudiobookError.message("This file does not match the original audio.") }
                project.sources[index].url = source.url; project.sources[index].bookmark = source.bookmark
                validateSources(); changed()
            } catch { self.error = error.localizedDescription }
        }
    }
    func relocateFolder(_ folder: URL) {
        guard !busy else { return }
        begin("Locating source files…")
        task = Task { [weak self] in
            guard let self else { return }; defer { finish() }
            let access = folder.startAccessingSecurityScopedResource(); defer { if access { folder.stopAccessingSecurityScopedResource() } }
            do {
                let files = try await pipeline.discover([folder])
                var unresolved = missingIDs
                for file in files {
                    try Task.checkCancellation()
                    let candidates = project.sources.filter { unresolved.contains($0.id) && $0.url.lastPathComponent == file.lastPathComponent }
                    guard !candidates.isEmpty else { continue }
                    let source = try await pipeline.inspect(file)
                    for candidate in candidates where source.isValid && candidate.fingerprint == source.fingerprint {
                        guard let index = project.sources.firstIndex(where: { $0.id == candidate.id }) else { continue }
                        project.sources[index].url = source.url; project.sources[index].bookmark = source.bookmark; unresolved.remove(candidate.id)
                    }
                }
                validateSources(); changed()
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
    func export() {
        guard canPackage, let directory = project.outputDirectory else { return }
        begin("Preparing export…"); showResult = false
        let snapshot = project; let cover = coverURL.flatMap { try? Data(contentsOf: $0) }
        task = Task { [weak self] in
            guard let self else { return }; defer { finish() }
            do {
                let target = AudiobookFiles.resolve(directory, bookmark: snapshot.outputBookmark)
                let result = try await pipeline.export(snapshot, directory: target, cache: cache, cover: cover) { [self] value, phase in
                    await MainActor.run { self.progress = value; self.phase = phase }
                }
                guard !stopped else { return }
                project.result = result; changed(); showResult = true
            } catch is CancellationError { }
            catch { self.error = error.localizedDescription }
        }
    }
}
