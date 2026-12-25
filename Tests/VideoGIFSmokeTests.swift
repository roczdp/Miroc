import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

@main
struct VideoGIFSmokeTests {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(description: message) }
    }

    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixture" {
            try await makeVideo(at: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Miroc-tests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let video = directory.appendingPathComponent("portrait.mov")
        try await makeVideo(at: video)
        let service = VideoGIFService()
        let source = VideoSource(url: video)
        let metadata = try await service.inspect(source)
        try require(metadata.width == 180 && metadata.height == 320, "Portrait transform was not applied")
        try require(abs(metadata.duration - 2) < 0.01 && abs(metadata.fps - 15) < 0.01, "Incorrect source metadata")
        try require(metadata.frameRates == [5, 10, 15], "FPS choices are wrong")
        let fractional = VideoMetadata(duration: 2, width: 100, height: 100, fps: 29.97)
        try require(fractional.frameRates == [5, 10, 15, 20, 25, 29.97], "Fractional source FPS is missing")
        try require(VideoMetadata(duration: 2, width: 1, height: 1, fps: 3).frameRates == [3], "Low FPS source unsupported")

        let clip = GIFClip(start: 0.2, end: 1.25, fps: 10)
        let frames = try await service.extract(source, clip: clip) { _ in }
        try require(frames.count == 11, "Fractional clip frame count is wrong")
        try require(frames.allSatisfy { $0.thumbnail.width <= 400 && $0.thumbnail.height <= 400 }, "Unbounded thumbnails")
        try require(frames.allSatisfy { $0.thumbnail.height > $0.thumbnail.width }, "Portrait thumbnails are rotated")
        try require(zip(frames, frames.dropFirst()).allSatisfy { $0.actualTime < $1.actualTime }, "Frame order changed")
        try require(frames.allSatisfy { abs($0.actualTime - $0.requestedTime) < 0.08 }, "Frame timestamps drifted")
        let oversampled = try await service.extract(source, clip: GIFClip(start: 0, end: 2, fps: 60)) { _ in }
        try require(oversampled.count <= 30, "Duplicate variable-rate/source frames were retained")

        let selected = frames.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
        let settings = GIFExportSettings(crop: GIFCrop(x: 10, y: 20, width: 160, height: 280), scale: 50, mode: .fixed)
        let result = try await service.encode(source, clip: clip, frames: selected, settings: settings) { _ in }
        defer { try? FileManager.default.removeItem(at: result.url) }
        let fixed = GIFTimeline(clip: clip, frames: selected, mode: .fixed)
        try checkEncoded(result, timeline: fixed, count: selected.count, width: 80, height: 140)
        try require(abs(fixed.duration - 0.55) < 0.001, "Fixed mode duration is wrong")
        let preserve = GIFTimeline(clip: clip, frames: Array(selected.dropFirst()), mode: .preserveDuration)
        try require(abs(preserve.duration - 1.05) < 0.001, "Preserve mode lost the leading gap")
        let preserved = try await service.encode(source, clip: clip, frames: Array(selected.dropFirst()),
            settings: GIFExportSettings(crop: metadata.fullCrop, scale: 50, mode: .preserveDuration)) { _ in }
        defer { try? FileManager.default.removeItem(at: preserved.url) }
        try checkEncoded(preserved, timeline: preserve, count: selected.count - 1, width: 90, height: 160)

        for fps in [5.0, 10, 15, 29.97, 50, 60, 120] {
            let timingClip = GIFClip(start: 0, end: 2, fps: fps)
            let timingFrames = try timingClip.sampleTimes().enumerated().map {
                GIFFrame(id: $0.offset, requestedTime: $0.element, actualTime: $0.element, thumbnail: frames[0].thumbnail)
            }
            let timeline = GIFTimeline(clip: timingClip, frames: timingFrames, mode: .fixed)
            try require(timeline.ticks.allSatisfy { $0 >= 2 }, "GIF minimum delay not applied")
            if fps <= 50 { try require(abs(timeline.duration - 2) < 0.011, "Cumulative rounding drift at \(fps) FPS") }
            else { try require(timeline.totalTicks == timingFrames.count * 2, "High FPS compatibility duration mismatch") }
            for index in timingFrames.indices {
                let startTick = index == 0 ? 0 : timeline.ends[index - 1]
                try require(timeline.frameIndex(at: Double(startTick) / 100 + 0.000001) == index,
                            "Preview switched at the wrong encoded timestamp")
            }
            try require(timeline.frameIndex(at: timeline.duration) == timingFrames.count - 1, "End seek out of bounds")
        }
        try checkCropPixels()
        let fractionalScale = GIFExportSettings(crop: GIFCrop(x: 0, y: 0, width: 101, height: 99), scale: 33, mode: .fixed)
        try require(fractionalScale.width == 33 && fractionalScale.height == 32, "Output dimensions must round down")

        let saved = directory.appendingPathComponent("saved.gif")
        try Data("existing content".utf8).write(to: saved)
        try await service.save(result, to: saved)
        try require(try Data(contentsOf: saved) == Data(contentsOf: result.url), "Atomic replacement failed")
        do {
            _ = try GIFClip(start: 0, end: 60, fps: 20).sampleTimes()
            throw Failure(description: "Frame limit was not enforced")
        } catch VideoGIFError.tooManyFrames {}
        do {
            _ = try GIFClip(start: 1, end: 0, fps: 10).sampleTimes()
            throw Failure(description: "Invalid clip was accepted")
        } catch VideoGIFError.invalidRange {}
        do {
            _ = try await service.encode(source, clip: clip, frames: [], settings: settings) { _ in }
            throw Failure(description: "Empty selection was accepted")
        } catch VideoGIFError.noFrames {}
        for bad in [GIFExportSettings(crop: GIFCrop(x: -1, y: 0, width: 10, height: 10), scale: 100, mode: .fixed),
                    GIFExportSettings(crop: metadata.fullCrop, scale: 101, mode: .fixed),
                    GIFExportSettings(crop: GIFCrop(x: 1, y: 0, width: 180, height: 320), scale: 100, mode: .fixed)] {
            do {
                _ = try await service.encode(source, clip: clip, frames: frames, settings: bad) { _ in }
                throw Failure(description: "Invalid output settings were accepted")
            } catch VideoGIFError.invalidCrop {}
        }
        let cancelled = Task { try await service.extract(source, clip: clip) { _ in } }
        cancelled.cancel()
        do { _ = try await cancelled.value; throw Failure(description: "Cancelled extraction completed") }
        catch is CancellationError {}
        let filesBefore = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))
        let cancelledEncode = Task {
            try await service.encode(source, clip: clip, frames: frames, settings: settings) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await cancelledEncode.value; throw Failure(description: "Cancelled encoding completed") }
        catch is CancellationError {}
        let filesAfter = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))
        try require(filesAfter.subtracting(filesBefore).filter { $0.hasPrefix("Miroc-") && $0.hasSuffix(".gif") }.isEmpty,
                    "Cancelled encoding left a temporary GIF")
        let invalid = directory.appendingPathComponent("invalid.mov")
        try Data("not a video".utf8).write(to: invalid)
        try await checkModel(video: video, invalid: invalid, directory: directory)
        try await checkProjects(video: video, directory: directory)
        print("PASS: project persistence, cache rebuilding, missing-source relinking, deletion during encoding, source FPS, deduplication, GIF timing parity, crop pixels/orientation, scaling, selection rules/undo, three-step resets, limits, cancellation, export and failed replacement")
    }

    static func checkEncoded(_ result: GIFResult, timeline: GIFTimeline, count: Int, width: Int, height: Int) throws {
        guard let gif = CGImageSourceCreateWithURL(result.url as CFURL, nil) else { throw Failure(description: "Unreadable GIF") }
        try require(CGImageSourceGetCount(gif) == count, "Wrong exported frame count")
        try require(result.width == width && result.height == height && result.byteCount > 0, "Wrong output dimensions")
        let properties = CGImageSourceCopyProperties(gif, nil) as? [String: Any]
        let animation = properties?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
        try require((animation?[kCGImagePropertyGIFLoopCount as String] as? Int) == 0, "GIF must loop")
        var duration = 0.0
        for index in 0..<count {
            let properties = CGImageSourceCopyPropertiesAtIndex(gif, index, nil) as? [String: Any]
            let animation = properties?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
            let delay = animation?[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double ?? -1
            try require(abs(delay - timeline.delays[index]) < 0.000001, "Encoded delay differs from shared preview timeline")
            duration += delay
            guard let image = CGImageSourceCreateImageAtIndex(gif, index, nil) else { throw Failure(description: "Unreadable frame") }
            try require(image.width == width && image.height == height, "Encoded dimensions differ")
        }
        try require(abs(duration - timeline.duration) < 0.000001 && abs(duration - result.duration) < 0.000001,
                    "Preview and encoded durations differ")
    }

    static func checkCropPixels() throws {
        // Explicit top-to-bottom pixels catch CGImage/CGContext coordinate inversions.
        let pixels: [UInt8] = [255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,0,255]
        let data = Data(pixels)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let provider = CGDataProvider(data: data as CFData)!
        let image = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
                            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let metadata = VideoMetadata(duration: 1, width: 2, height: 2, fps: 5)
        for (x, y, expected) in [(0, 0, [255,0,0]), (1, 0, [0,255,0]), (0, 1, [0,0,255]), (1, 1, [255,255,0])] {
            let rendered = try VideoGIFService.render(image, metadata: metadata,
                settings: GIFExportSettings(crop: GIFCrop(x: x, y: y, width: 1, height: 1), scale: 100, mode: .fixed))
            let output = rendered.dataProvider!.data! as Data
            try require(Array(output.prefix(3)).map(Int.init) == expected, "Top-left crop coordinate mapping is wrong")
        }
        let whole = try VideoGIFService.render(image, metadata: metadata,
            settings: GIFExportSettings(crop: metadata.fullCrop, scale: 100, mode: .fixed))
        let wholeData = whole.dataProvider!.data! as Data
        try require(Array(wholeData.prefix(8)) == Array(pixels.prefix(8)), "Full-frame rendering flipped the source")
    }

    @MainActor
    static func checkModel(video: URL, invalid: URL, directory: URL) async throws {
        let model = VideoToGIFModel()
        model.load(video)
        try await waitForIdle(model)
        try require(model.errorKey == nil && model.frames.isEmpty && model.step == 1, "Import should stay in step 1")
        try require(model.player?.isMuted == true, "Source playback is not muted")
        model.end = 0.5
        try require(!model.canExtract, "Subsecond clip incorrectly enabled")
        model.end = 2
        model.extract()
        try await waitForIdle(model)
        try require(model.frames.count == 20 && model.step == 2 && model.appliedFrames.isEmpty, "Step 1 did not commit")
        model.selectEvery(3)
        try require(model.selectedFrames.map(\.id) == [0,3,6,9,12,15,18], "Rule selection is wrong")
        model.undoFrameSelection()
        try require(model.selectedFrames.count == 20, "Undo did not restore manual selection")
        model.selectEvery(2)
        model.playbackMode = .preserveDuration
        model.applySelection()
        try require(model.step == 3 && model.appliedFrames.count == 10 && model.canEncode, "Step 2 did not commit")
        try require(model.outputTimeline == model.selectionTimeline, "Step 2/3 timing mismatch")
        model.crop = GIFCrop(x: 10, y: 20, width: 160, height: 280)
        model.scale = 50
        model.generate()
        try await waitForIdle(model)
        guard let result = model.result else { throw Failure(description: "Model encoding failed: \(model.errorKey ?? "unknown")") }
        try checkEncoded(result, timeline: model.outputTimeline, count: 10, width: 80, height: 140)
        model.toggleFrame(model.frames[0].id)
        try require(!model.canEncode && model.result != nil, "Draft edit lost the previous result or enabled stale export")
        model.applySelection()
        try require(model.crop == model.metadata?.fullCrop && model.scale == 100 && model.result == nil,
                    "Applying step 2 did not discard all step 3 work")
        try require(!FileManager.default.fileExists(atPath: result.url.path), "Discarded preview file was retained")
        model.crop = GIFCrop(x: 0, y: 0, width: 100, height: 100)
        model.scale = 25
        model.end = 1
        try require(!model.canEncode && !model.framesAreCurrent, "Stale upstream changes can export")
        model.extract()
        try await waitForIdle(model)
        try require(model.frames.count == 10 && model.selectedIDs.count == 10 && model.step == 2, "Step 1 reapply failed")
        try require(model.appliedFrames.isEmpty && model.crop == model.metadata?.fullCrop && model.scale == 100
                    && model.playbackMode == .fixed && model.undoSelection == nil, "Step 1 did not clear downstream work")
        model.selectAll(false)
        try require(!model.canApplySelection, "Empty selection can advance")
        model.selectAll(true)
        model.applySelection()
        model.scale = 50
        let exported = directory.appendingPathComponent("model.gif")
        model.encode(to: exported)
        try await waitForIdle(model)
        try require(model.savedURL == exported && FileManager.default.fileExists(atPath: exported.path), "Direct export failed")
        model.load(invalid)
        try await waitForIdle(model)
        try require(model.errorKey != nil && model.source?.url == video && model.savedURL == exported,
                    "Failed replacement lost current work")
        model.extract()
        model.cancel()
        try await Task.sleep(for: .milliseconds(100))
        try require(!model.isBusy && model.errorKey == nil && !model.appliedFrames.isEmpty, "Cancelled extraction discarded work")
        model.load(video)
        try await waitForIdle(model)
        try require(model.frames.isEmpty && model.appliedFrames.isEmpty && model.result == nil && model.savedURL == nil,
                    "Successful replacement did not reset the workflow")
    }

    @MainActor
    static func checkProjects(video: URL, directory: URL) async throws {
        let paths = GIFProjectPaths(projects: directory.appendingPathComponent("Projects"),
                                    caches: directory.appendingPathComponent("Caches"))
        var store = GIFProjectStore(paths: paths)
        let project = try store.create(name: "Round trip")
        let other = try store.create(name: "Independent")
        guard let model = store.model(for: project.id) else { throw Failure(description: "Project session missing") }
        try await waitForIdle(model)
        model.load(video)
        try await waitForIdle(model)
        try require(model.source != nil, "Project source not loaded: \(model.errorDetail ?? model.errorKey ?? "unknown")")
        model.end = 2
        model.extract()
        try await waitForIdle(model)
        model.selectEvery(2)
        model.playbackMode = .preserveDuration
        model.applySelection()
        model.crop = GIFCrop(x: 10, y: 20, width: 160, height: 280)
        model.scale = 50
        model.locksAspectRatio = true
        model.focusedIndex = 4
        model.selectionInterval = 3
        model.generate()
        try await waitForIdle(model)
        guard let preview = model.result else { throw Failure(description: "Project preview missing") }
        try require(preview.url.deletingLastPathComponent() == paths.cache(project.id), "Preview is not project-scoped")
        // Keep unapplied edits distinct from the last applied selection/range.
        model.toggleFrame(model.frames[0].id)
        model.start = 0.1
        model.end = 1.8
        model.fps = 5
        model.step = 2
        let expected = model.projectState()
        store.close(project.id)
        try require(FileManager.default.fileExists(atPath: preview.url.path), "Closing project removed reusable preview")
        let persisted = try JSONDecoder().decode(GIFProject.self, from: Data(contentsOf: paths.document(project.id)))
        try require(persisted.sourceBookmark != nil && persisted.sourceURL == video, "Source reference/bookmark not saved")
        try require(persisted.state.sampledClip?.fps == 10 && persisted.state.fps == 5, "Draft and sampled range conflated")
        try require(try FileManager.default.contentsOfDirectory(atPath: paths.directory(project.id).path) == ["project.json"],
                    "Source video or regenerable caches were copied into Application Support")
        store = GIFProjectStore(paths: paths)
        try require(store.projects.count == 2, "Project library did not reload")
        guard let reopened = store.model(for: project.id) else { throw Failure(description: "Reopened session missing") }
        try await waitForIdle(reopened)
        try require(reopened.frames.count == 20 && reopened.selectedIDs == expected.selectedIDs, "Frame identities/selection not restored")
        try require(Set(reopened.appliedFrames.map(\.id)) == expected.appliedIDs, "Applied selection not restored")
        try require(reopened.step == 2 && reopened.crop == expected.crop && reopened.scale == 50 && reopened.locksAspectRatio,
                    "Export settings or workflow stage not restored")
        try require(reopened.focusedIndex == 4 && reopened.selectionInterval == 3 && reopened.undoSelection == expected.undoSelection, "Focus/undo not restored")
        try require(reopened.playbackMode == .preserveDuration && reopened.appliedMode == .preserveDuration,
                    "Playback mode not restored")
        try require(!reopened.canEncode && reopened.result?.url == preview.url, "Unapplied edits or preview lost")
        // Debounced edits must reach disk without closing the window.
        reopened.scale = 45
        try await Task.sleep(for: .milliseconds(650))
        let autosaved = try JSONDecoder().decode(GIFProject.self, from: Data(contentsOf: paths.document(project.id)))
        try require(autosaved.state.scale == 45, "Automatic save failed")
        try store.rename(project.id, to: "Renamed")
        store.close(project.id)
        try FileManager.default.removeItem(at: paths.cache(project.id))
        store = GIFProjectStore(paths: paths)
        guard let rebuilt = store.model(for: project.id) else { throw Failure(description: "Rebuild session missing") }
        try await waitForIdle(rebuilt)
        try require(rebuilt.frames.count == 20 && rebuilt.result == nil && rebuilt.selectedIDs == expected.selectedIDs,
                    "Clearing caches lost editing decisions or prevented thumbnail regeneration")
        try require(store.projects.first(where: { $0.id == project.id })?.name == "Renamed", "Rename was not persisted")
        store.close(project.id)
        // Move the source out of reach and remove its bookmark to exercise explicit relocation.
        var missing = try JSONDecoder().decode(GIFProject.self, from: Data(contentsOf: paths.document(project.id)))
        missing.sourceURL = directory.appendingPathComponent("missing.mov")
        missing.sourceBookmark = nil
        try JSONEncoder().encode(missing).write(to: paths.document(project.id), options: .atomic)
        try FileManager.default.removeItem(at: paths.cache(project.id))
        store = GIFProjectStore(paths: paths)
        guard let disconnected = store.model(for: project.id) else { throw Failure(description: "Missing-source session unavailable") }
        try await waitForIdle(disconnected)
        try require(disconnected.needsSource && !disconnected.canExtract && !disconnected.canEncode, "Missing source allowed conversion")
        store.flush()
        let retained = try JSONDecoder().decode(GIFProject.self, from: Data(contentsOf: paths.document(project.id)))
        try require(retained.state.frames.count == 20 && retained.state.appliedIDs == expected.appliedIDs,
                    "Opening without source erased saved decisions")
        disconnected.locateSource(video)
        try await waitForIdle(disconnected)
        try require(!disconnected.needsSource && disconnected.frames.count == 20 && disconnected.selectedIDs == expected.selectedIDs,
                    "Relocating source reset project")
        disconnected.start = 0; disconnected.end = 2; disconnected.fps = 10
        disconnected.selectAll(true)
        disconnected.applySelection()
        let exported = directory.appendingPathComponent("keep-export.gif")
        disconnected.encode(to: exported)
        try await waitForIdle(disconnected)
        try require(FileManager.default.fileExists(atPath: exported.path), "Project export failed")
        disconnected.scale = 60
        disconnected.generate()
        disconnected.cancel()
        try await store.delete(project.id)
        try await Task.sleep(for: .milliseconds(500))
        try require(!FileManager.default.fileExists(atPath: paths.directory(project.id).path)
                    && !FileManager.default.fileExists(atPath: paths.cache(project.id).path), "Deleted project files were left or recreated")
        try require(FileManager.default.fileExists(atPath: video.path) && FileManager.default.fileExists(atPath: exported.path),
                    "Deleting project removed source or exported GIF")
        try require(FileManager.default.fileExists(atPath: paths.document(other.id).path), "Deleting one project affected another")
        try await store.delete(other.id)
    }

    @MainActor
    static func waitForIdle(_ model: VideoToGIFModel) async throws {
        for _ in 0..<1000 {
            if !model.isBusy { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        model.cancel()
        throw Failure(description: "Timed out waiting for model")
    }

    static func makeVideo(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 180, ty: 0)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 320,
            kCVPixelBufferHeightKey as String: 180,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error! }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var optionalBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &optionalBuffer)
            let buffer = optionalBuffer!
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 320, height: 180,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            context.setFillColor(CGColor(red: CGFloat(index) / 30, green: 0.2, blue: 0.7, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: index * 8, y: 20, width: 30, height: 80))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 15)) else {
                throw writer.error!
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error! }
    }
}
