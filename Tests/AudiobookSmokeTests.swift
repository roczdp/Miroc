import AppKit
import AVFoundation
import Foundation

@main
struct AudiobookSmokeTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(description: message) }
    }

    static func makeAudio(_ url: URL, rate: Double, channels: Int, duration: Double, silent: Bool = false) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels), interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(duration * rate))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<channels {
            for frame in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData![channel][frame] = silent ? 0 : Float(sin(Double(frame) * 2 * .pi * 220 / rate) * 0.1)
            }
        }
        try file.write(from: buffer); file.close()
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Miroc-audio-tests-\(UUID())")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("02_第一章.wav")
        let sourceB = root.appendingPathComponent("10_第二章.wav")
        let silence = root.appendingPathComponent("03_silence.wav")
        try makeAudio(sourceA, rate: 44100, channels: 1, duration: 1.2)
        try makeAudio(sourceB, rate: 48000, channels: 2, duration: 1.1)
        try makeAudio(silence, rate: 48000, channels: 1, duration: 0.25, silent: true)
        let cache = root.appendingPathComponent("cache")
        let pipeline = AudioPipeline()
        let a = try await pipeline.inspect(sourceA)
        let b = try await pipeline.inspect(sourceB)
        let quiet = try await pipeline.inspect(silence)
        try require(a.isValid && a.channels == 1 && b.channels == 2, "Audio inspection failed")
        try require(a.title == "第一章", "Filename cleaning failed")
        try require(a.codec == "PCM" && (a.bitrate ?? 0) > 0 && a.size > 0, "Source type / bitrate / size missing")
        var oldJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AudiobookProject(name: "Legacy"))) as! [String: Any]
        var oldSource = try JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as! [String: Any]
        for key in ["codec", "bitrate", "trackNumber"] { oldSource.removeValue(forKey: key) }
        oldJSON["sources"] = [oldSource]; oldJSON.removeValue(forKey: "sourceSort")
        let legacy = try JSONDecoder().decode(AudiobookProject.self, from: JSONSerialization.data(withJSONObject: oldJSON))
        try require(legacy.sources.count == 1 && legacy.sourceSort == nil, "Existing project compatibility failed")
        let isSilent = try await pipeline.analyze(quiet, cache: cache)
        let isNotSilent = try await pipeline.analyze(a, cache: cache)
        try require(isSilent && !isNotSilent, "Silence analysis failed")
        _ = try await pipeline.analyze(b, cache: cache)
        var project = AudiobookProject(name: "测试有声书")
        project.sources = [a, b]
        project.chapters = [AudiobookChapter(title: "第一章：开始", start: 0), AudiobookChapter(title: "第二章 · café", start: a.duration)]
        project.metadata = AudiobookMetadata(title: "中文图书", author: "作者", narrator: "朗读者", year: "2026", summary: "简介")
        project.outputName = "test.m4b"
        try require(project.mixedFormats, "Mixed formats were not detected")
        let wave = try await pipeline.waveform(project, cache: cache, start: 0.5, end: 1.5, bins: 100)
        try require(wave.count == 100 && wave.contains { $0 > 0.05 }, "Windowed waveform failed")
        let encoded = try await pipeline.export(project, directory: root, cache: cache, cover: nil) { _, _ in }
        try require(encoded.chapterCount == 2 && abs(encoded.duration - 2.3) < 0.1 && encoded.size > 0, "Native export failed")
        let asset = AVURLAsset(url: encoded.url)
        let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["und"])
        let titles = try await groups.asyncTitles()
        try require(titles == project.chapters.map(\.title), "Unicode chapter titles are corrupt")
        let metadata = try await asset.load(.commonMetadata)
        let title = try await metadata.first { $0.commonKey == .commonKeyTitle }?.load(.stringValue)
        try require(title == "中文图书", "Book metadata missing")
        let chaptersFromInput = await pipeline.embeddedChapters(try await pipeline.inspect(encoded.url))
        try require(chaptersFromInput.count == 2, "Embedded chapter import failed")

        // A metadata-only update must preserve the compressed media bytes exactly.
        let before = try audioPayloads(encoded.url)
        project.result = encoded; project.metadata.title = "更新后的书名"; project.metadataOnly = true
        try require(project.canUpdateMetadata, "Metadata-only mode incorrectly blocked")
        let updated = try await pipeline.export(project, directory: root, cache: cache, cover: nil) { _, _ in }
        let after = try audioPayloads(updated.url)
        try require(after.starts(with: before), "Metadata update changed compressed audio")
        let updatedTitle = try await AVURLAsset(url: updated.url).load(.commonMetadata).first { $0.commonKey == .commonKeyTitle }?.load(.stringValue)
        try require(updatedTitle == "更新后的书名", "Metadata update did not write tags")
        project.chapters[1].start += 0.1
        try require(!project.canUpdateMetadata, "Chapter edit did not invalidate passthrough")
        do {
            _ = try await pipeline.export(project, directory: root, cache: cache, cover: nil) { _, _ in }
            throw Failure(description: "Invalid metadata-only request was accepted")
        } catch is AudiobookError { }
        project.metadataOnly = false; project.normalize = true; project.preset = .drama; project.outputName = "normalized.m4b"
        let normalized = try await pipeline.export(project, directory: root, cache: cache, cover: nil) { _, _ in }
        let normalizedFile = try AVAudioFile(forReading: normalized.url)
        try require(normalizedFile.fileFormat.channelCount == 2 && normalizedFile.fileFormat.sampleRate == 48000, "Drama preset or resampling failed")

        // Cancellation preserves an existing output and removes partial containers.
        project.outputName = "cancelled.m4b"
        let existing = root.appendingPathComponent(project.outputName)
        try Data("existing".utf8).write(to: existing)
        let exportSnapshot = project
        let cancelled = Task {
            try await pipeline.export(exportSnapshot, directory: root, cache: cache, cover: nil) { _, _ in }
        }
        cancelled.cancel()
        do { _ = try await cancelled.value; throw Failure(description: "Cancellation was ignored") }
        catch is CancellationError { }
        try require(try Data(contentsOf: existing) == Data("existing".utf8), "Cancellation replaced existing output")
        let leftovers = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(".Miroc-") }
        try require(leftovers.isEmpty, "Partial M4B survived cancellation")
        let roundTrip = try JSONDecoder().decode(AudiobookProject.self, from: JSONEncoder().encode(project))
        try require(roundTrip.audioSignature == project.audioSignature && roundTrip.chapterSignature == project.chapterSignature, "Project round trip failed")
        try await modelAndStoreChecks(root: root, sourceA: sourceA, sourceB: sourceB)
        try await failureAndCoverChecks(root: root, sourceA: sourceA, pipeline: pipeline, source: a)
        print("Audiobook smoke tests passed")
    }

    @MainActor static func failureAndCoverChecks(root: URL, sourceA: URL, pipeline: AudioPipeline, source: AudiobookSource) async throws {
        let folder = root.appendingPathComponent("cover-project")
        let model = AudiobookModel(project: AudiobookProject(name: "Cover"), directory: folder, cache: root.appendingPathComponent("cover-cache"))
        let image = NSImage(size: NSSize(width: 200, height: 100))
        image.lockFocus(); NSColor.systemBlue.setFill(); NSRect(x: 0, y: 0, width: 200, height: 100).fill(); image.unlockFocus()
        let cover = root.appendingPathComponent("cover.png")
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try rep.representation(using: .png, properties: [:])!.write(to: cover)
        model.importCover(cover)
        let savedCover = NSImage(contentsOf: model.coverURL!)!
        try require(savedCover.size.width == savedCover.size.height, "Cover was not cropped to square")
        var project = AudiobookProject(name: "Covered")
        project.sources = [source]; project.metadata.title = "Cover test"
        project.chapters = [AudiobookChapter(title: "章节", start: 0)]
        project.outputName = "cover-test.m4b"
        let result = try await pipeline.export(project, directory: root, cache: root.appendingPathComponent("cover-cache"), cover: Data(contentsOf: model.coverURL!)) { _, _ in }
        let metadata = try await AVURLAsset(url: result.url).load(.commonMetadata)
        let artwork = try await metadata.first { $0.commonKey == .commonKeyArtwork }?.load(.dataValue)
        try require(artwork != nil, "Cover missing from exported M4B")
        var samePath = project
        let originalM4B = try await pipeline.inspect(result.url)
        samePath.sources = [originalM4B]; samePath.outputName = result.url.lastPathComponent
        let originalBytes = try Data(contentsOf: result.url)
        do {
            _ = try await pipeline.export(samePath, directory: root, cache: root.appendingPathComponent("cover-cache"), cover: nil) { _, _ in }
            throw Failure(description: "Export was allowed to overwrite source audio")
        } catch is AudiobookError { }
        try require(try Data(contentsOf: result.url) == originalBytes, "Export modified original source audio")
        let broken = root.appendingPathComponent("broken.mp3")
        try Data("invalid audio".utf8).write(to: broken)
        let invalid = try await pipeline.inspect(broken)
        try require(!invalid.isValid && invalid.issue != nil, "Damaged audio was accepted")
        let paths = AudiobookPaths(projects: root.appendingPathComponent("missing-projects"), caches: root.appendingPathComponent("missing-caches"))
        let store = AudiobookProjectStore(paths: paths)
        var draft = try store.create(name: "Missing source")
        draft.sources = [source]; draft.chapters = project.chapters; draft.step = 2
        try store.write(draft)
        let relocatedFolder = root.appendingPathComponent("relocated")
        try FileManager.default.createDirectory(at: relocatedFolder, withIntermediateDirectories: true)
        let moved = relocatedFolder.appendingPathComponent(sourceA.lastPathComponent)
        try FileManager.default.moveItem(at: sourceA, to: moved)
        defer { try? FileManager.default.moveItem(at: moved, to: sourceA) }
        // Drop the bookmark to model a missing removable volume rather than an
        // OS-resolvable move of the original file identity.
        draft.sources[0].bookmark = nil; try store.write(draft)
        let missingStore = AudiobookProjectStore(paths: paths)
        let missing = await missingStore.model(draft.id)!
        try require(missing.missingIDs.count == 1 && missing.project.chapters.count == 1, "Missing source erased project edits")
        missing.relocateFolder(relocatedFolder); try await wait(missing)
        try require(missing.missingIDs.isEmpty && missing.project.chapters.count == 1, "Folder relinking failed")
        missing.rebuildCaches(); try await wait(missing)
        try await missingStore.delete(draft.id)

        let deletingStore = AudiobookProjectStore(paths: paths)
        let deletingProject = try deletingStore.create(name: "Delete while importing")
        let deletingModel = await deletingStore.model(deletingProject.id)!
        deletingModel.importFiles([moved])
        try await deletingStore.delete(deletingProject.id)
        try require(!FileManager.default.fileExists(atPath: paths.cache(deletingProject.id).path), "Task recreated cache after deletion")
    }

    static func audioPayloads(_ url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        return try M4BContainer.atoms(data).filter { $0.type == "mdat" }.reduce(Data()) { $0 + $1.payload }
    }

    @MainActor static func modelAndStoreChecks(root: URL, sourceA: URL, sourceB: URL) async throws {
        let paths = AudiobookPaths(projects: root.appendingPathComponent("projects"), caches: root.appendingPathComponent("caches"))
        let store = AudiobookProjectStore(paths: paths)
        let project = try store.create(name: "Draft")
        let model = await store.model(project.id)!
        model.importFiles([sourceB, sourceA, sourceA])
        try await wait(model)
        try require(model.project.sources.count == 2 && model.project.sources[0].url == sourceA, "Import deduplication / natural sort failed")
        model.setSourceSort(.duration)
        try require(model.project.sources.first?.url == sourceB, "Duration sort failed")
        model.undo()
        model.project.sources[0].trackNumber = 2; model.project.sources[1].trackNumber = 1
        model.setSourceSort(.trackNumber)
        try require(model.project.sources.first?.url == sourceB, "Track number sort failed")
        let sorted = try JSONDecoder().decode(AudiobookProject.self, from: JSONEncoder().encode(model.project))
        try require(sorted.sourceSort == .trackNumber, "Sort preference was not persisted")
        model.undo()
        model.project.sources.append(AudiobookSource(url: sourceA, title: "Duplicate", fingerprint: model.project.sources[0].fingerprint))
        model.removeDuplicates()
        try require(model.project.sources.count == 2, "Explicit duplicate removal failed")
        model.prepareChapters(); try await wait(model)
        try require(model.project.step == 2 && model.project.chapters.count == 2, "Chapter generation failed")
        model.playhead = 0.5; model.split()
        try require(model.project.chapters.count == 3, "Split failed")
        model.undo(); try require(model.project.chapters.count == 2, "Undo failed")
        model.selectedChapter = model.project.chapters[0].id; model.merge()
        try require(model.project.chapters.count == 1, "Merge failed")
        model.undo(); model.boundary(0.9, end: true)
        try require(abs(model.project.chapters[1].start - 0.9) < 0.001 && abs(model.project.duration - 2.3) < 0.01, "Chapter move changed audio duration")
        model.playhead = 0.4; model.addMarker(); model.convertMarker(model.project.markers[0].id)
        try require(model.project.chapters.count == 3 && model.project.markers.isEmpty, "Bookmark conversion failed")
        model.changed(); store.flush(); store.close(project.id)
        let reloaded = AudiobookProjectStore(paths: paths)
        try require(reloaded.projects[0].chapters.count == 3, "Project persistence failed")
        try FileManager.default.removeItem(at: paths.cache(project.id))
        let restored = await reloaded.model(project.id)!
        try await wait(restored)
        restored.project.sources[0].codec = nil; restored.project.sources[0].bitrate = nil
        restored.rebuildCaches(); try await wait(restored)
        try require(restored.project.sources[0].codec == "PCM" && restored.project.sources[0].bitrate != nil, "Existing source metadata was not refreshed")
        try require(FileManager.default.fileExists(atPath: paths.cache(project.id).appendingPathComponent("\(restored.project.sources[0].id).wave").path), "Missing waveform cache was not rebuilt")
        restored.importFiles([sourceA])
        try await wait(restored)
        try require(restored.project.chapters.count == 3, "Duplicate import cleared edited chapters")
        let chapters = restored.project.chapters
        restored.remove(Set(restored.project.sources.map(\.id)))
        try require(restored.project.sources.isEmpty && restored.project.chapters.isEmpty, "Clear all did not reset chapters")
        restored.undo()
        try require(restored.project.sources.count == 2 && restored.project.chapters == chapters, "Clear all undo lost project edits")
        try await reloaded.delete(project.id)
        try require(!FileManager.default.fileExists(atPath: paths.directory(project.id).path) && !FileManager.default.fileExists(atPath: paths.cache(project.id).path), "Project files survived deletion")
        try require(FileManager.default.fileExists(atPath: sourceA.path), "Deleting a project deleted original audio")
    }
    @MainActor static func wait(_ model: AudiobookModel) async throws {
        let deadline = Date().addingTimeInterval(30)
        while model.busy, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try require(!model.busy, "Audio task timed out")
        if let error = model.error { throw Failure(description: error) }
    }
}

extension Array where Element == AVTimedMetadataGroup {
    func asyncTitles() async throws -> [String] {
        var values: [String] = []
        for group in self { values.append(try await group.items.first { $0.commonKey == .commonKeyTitle }?.load(.stringValue) ?? "") }
        return values
    }
}
