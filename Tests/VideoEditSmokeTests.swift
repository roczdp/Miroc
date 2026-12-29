import AppKit
import AVFoundation
import Foundation

@main
struct VideoEditSmokeTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw Failure(description: message) }
    }
    @MainActor
    static func main() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Miroc-edit-tests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let video = folder.appendingPathComponent("portrait.mov")
        let audio = folder.appendingPathComponent("tone.wav")
        try await makeVideo(at: video)
        try makeAudio(at: audio)
        let service = VideoEditService()
        let source = try await service.inspect(video, video: true)
        let sound = try await service.inspect(audio, video: false)
        try require(source.width == 180 && source.height == 320, "Display orientation metadata")
        let data = try await service.previews(source, audio: sound)
        try require(data.thumbnails.count == 20 && data.thumbnails.allSatisfy { $0.width <= 160 && $0.height <= 100 }, "Bounded real thumbnails")
        try require(data.waveform.count == 320 && (data.waveform.max() ?? 0) > 0.09, "Real audio waveform")
        var project = VideoEditProject(name: "Test", source: source, audio: sound)
        project.settings.start = 0.2; project.settings.end = 1.8; project.settings.speed = 2
        project.settings.crop = EditCrop(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        project.settings.gainDB = 6
        let text = "1\n00:00:00,000 --> 00:00:00,500\nHello 世界\n\n2\n00:00:01,000 --> 00:00:02,000\nSecond cue\n"
        project.srt = text
        let cues = try EditFiles.parseSRT(text)
        let mapped = EditFiles.outputCues(cues, settings: project.settings)
        try require(mapped.count == 2 && mapped[0].start == 0 && abs(mapped[0].end - 0.15) < 0.001 && abs(mapped[1].start - 0.4) < 0.001, "Subtitle trim and speed mapping")
        do { _ = try EditFiles.parseSRT("1\n00:00:01,000 --> 00:00:00,000\nInvalid"); throw Failure(description: "Invalid SRT accepted") } catch is VideoEditError {}
        let square = EditCrop.fitted(ratio: 1, sourceWidth: 180, sourceHeight: 320).pixels(width: 180, height: 320)
        try require(square.width == 180 && square.height == 180, "Locked crop aspect")
        let plain = folder.appendingPathComponent("plain.mp4")
        var noSubtitles = project; noSubtitles.srt = ""
        print("Export trim, crop, speed and added audio")
        try await service.export(noSubtitles, to: plain, cache: folder.appendingPathComponent("export-cache")) { _ in }
        let asset = AVURLAsset(url: plain)
        let duration = try await asset.load(.duration).seconds
        let outputTrack = try await asset.loadTracks(withMediaType: .video).first!
        let size = try await outputTrack.load(.naturalSize)
        try require(abs(duration - 0.8) < 0.1 && size.width == 144 && size.height == 256, "Export dimensions/duration")
        let outputAudioCount = try await awaitAudioTracks(asset)
        try require(outputAudioCount == 1, "Added audio missing")
        let rms = try await audioRMS(plain)
        try require(rms > 0.12 && rms < 0.16, "Positive dB gain was not applied: \(rms)")
        print("Export embedded subtitles")
        project.settings.burnSubtitles = false
        let soft = folder.appendingPathComponent("soft.mp4")
        try await service.export(project, to: soft, cache: folder.appendingPathComponent("export-cache")) { _ in }
        let softAsset = AVURLAsset(url: soft)
        let softTracks = try await softAsset.loadTracks(withMediaType: .subtitle)
        try require(softTracks.count == 1, "Switchable subtitle track missing")
        let reader = try AVAssetReader(asset: softAsset)
        let subtitleOutput = AVAssetReaderTrackOutput(track: softTracks[0], outputSettings: nil)
        reader.add(subtitleOutput); try require(reader.startReading(), "Subtitle reader failed")
        var foundUnicode = false
        while let sample = subtitleOutput.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
            let byteCount = bytes.count
            _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: $0.baseAddress!) }
            if String(bytes: bytes.dropFirst(2), encoding: .utf8)?.contains("世界") == true { foundUnicode = true }
        }
        try require(foundUnicode, "Embedded Unicode cue was lost")
        print("Export burned subtitles")
        project.settings.burnSubtitles = true
        let burned = folder.appendingPathComponent("burned.mp4")
        try await service.export(project, to: burned, cache: folder.appendingPathComponent("export-cache")) { _ in }
        let burnedSubtitleCount = try await awaitSubtitleTracks(AVURLAsset(url: burned))
        try require(burnedSubtitleCount == 0, "Burned mode kept a subtitle track")
        let plainImage = try await frame(plain, at: 0.1), burnedImage = try await frame(burned, at: 0.1)
        let plainPixels = pixels(plainImage), burnedPixels = pixels(burnedImage)
        var brighter = 0
        for y in Int(Double(burnedImage.height) * 0.45)..<burnedImage.height {
            for x in 0..<burnedImage.width {
                let i = (y * burnedImage.width + x) * 4
                if burnedPixels[i] > 150 && burnedPixels[i + 1] > 150 && burnedPixels[i + 2] > 150 && Int(burnedPixels[i + 1]) - Int(plainPixels[i + 1]) > 40 { brighter += 1 }
            }
        }
        try require(brighter > 40, "Burned subtitle pixels missing: \(brighter)")
        print("Export mute, replacement and mix")
        var silent = noSubtitles; silent.audio = nil; silent.settings.muteOriginal = true
        let silentURL = folder.appendingPathComponent("silent.mp4")
        try await service.export(silent, to: silentURL, cache: folder.appendingPathComponent("export-cache")) { _ in }
        let silentAudioCount = try await awaitAudioTracks(AVURLAsset(url: silentURL))
        try require(silentAudioCount == 0, "Mute exported audio")
        // Use the first output as a source with its own audio for replacement/mix checks.
        let withAudio = try await service.inspect(plain, video: true)
        var mix = VideoEditProject(name: "Mix", source: withAudio, audio: sound)
        mix.settings.end = withAudio.duration
        let replacement = try await service.compose(mix, cropped: true)
        let replacementCount = try await awaitAudioTracks(replacement.asset)
        try require(replacementCount == 1, "Replace retained original audio")
        mix.settings.mixOriginal = true
        let mixed = try await service.compose(mix, cropped: true)
        let mixedCount = try await awaitAudioTracks(mixed.asset)
        try require(mixedCount == 2, "Mix lost an audio track")
        print("Check invalid settings, source protection and cancellation")
        var invalid = project; invalid.settings.crop.x = 2
        do { _ = try await service.compose(invalid, cropped: true); throw Failure(description: "Invalid crop accepted") } catch is VideoEditError {}
        do { try await service.export(project, to: video, cache: folder.appendingPathComponent("export-cache")) { _ in }; throw Failure(description: "Source overwritten") } catch is VideoEditError {}
        let cancellationURL = folder.appendingPathComponent("cancel.mp4")
        let cancelled = Task { try await service.export(project, to: cancellationURL, cache: folder.appendingPathComponent("export-cache")) { _ in } }
        cancelled.cancel()
        do { try await cancelled.value; throw Failure(description: "Cancellation ignored") } catch is CancellationError {}
        try require(!FileManager.default.fileExists(atPath: cancellationURL.path), "Cancelled export committed")
        print("Check interactive trim preview and commit")
        try await checkInteractiveTrim(source: source, folder: folder)
        print("Check cache export, file-only saving and retry")
        try await checkCachedExport(project: noSubtitles, folder: folder)
        print("Check project management and restoration")
        try await checkProjects(video: video, audio: audio, folder: folder)
        print("PASS: real thumbnails/waveform, oriented even-pixel crop, trim/speed duration, +6dB audio, mute/replace/mix, SRT parsing and mapping, burned/embedded Unicode subtitles, source protection, cancellation, cache export, file-only saving and cached retry, autosave, rename, reopen, missing-source recovery and deletion")
    }
    static func awaitAudioTracks(_ asset: AVAsset) async throws -> Int { try await asset.loadTracks(withMediaType: .audio).count }
    static func awaitSubtitleTracks(_ asset: AVAsset) async throws -> Int { try await asset.loadTracks(withMediaType: .subtitle).count }
    static func frame(_ url: URL, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url)); generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 60000)).image
    }
    static func pixels(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
    static func makeAudio(at url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000)!
        buffer.frameLength = 96000
        for index in 0..<96000 { buffer.floatChannelData![0][index] = Float(sin(Double(index) * 2 * .pi * 440 / 48000) * 0.1) }
        try file.write(from: buffer)
    }
    static func audioRMS(_ url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        reader.add(output); try require(reader.startReading(), "Audio reader failed")
        var sum = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var bytes = [Float](repeating: 0, count: length / 4)
            _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            for value in bytes { sum += Double(value * value); count += 1 }
        }
        return sqrt(sum / Double(max(1, count)))
    }
    @MainActor
    static func wait(_ model: VideoEditModel) async throws {
        for _ in 0..<500 {
            if !model.busy && !model.exporting && !model.preparingPreview { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(description: "Model timed out")
    }
    @MainActor
    static func checkInteractiveTrim(source: EditMedia, folder: URL) async throws {
        var project = VideoEditProject(name: "Interactive trim", source: source)
        project.settings.end = source.duration
        let model = VideoEditModel(project: project, cache: folder.appendingPathComponent("trim-cache"))
        try await wait(model)
        guard let originalItem = model.player?.currentItem else { throw Failure(description: "Initial trim preview missing") }
        var saves = 0
        model.onChange = { _ in saves += 1 }
        try require(model.beginTrimming() && !model.canExport, "Trim did not begin or allowed stale export")
        for target in [0.1, 0.6, 0.25, 0.4] { model.trim(start: true, to: target) }
        // Stay still longer than the normal preview debounce while holding the handle.
        try await Task.sleep(for: .milliseconds(240))
        try require(model.player?.currentItem === originalItem && !model.preparingPreview && saves == 0, "Dragging rebuilt preview or saved intermediate states")
        try require(model.settings.start == 0.4 && model.settings.end == source.duration, "Trim reversal drifted or moved the opposite endpoint")
        model.trim(start: false, to: 0)
        try require(abs(model.settings.end - (0.4 + 1 / source.fps)) < 0.000001, "Trim endpoints crossed")
        model.trim(start: false, to: 1.6)
        model.endTrimming()
        model.endTrimming()
        try require(saves == 1 && !model.trimming && model.preparingPreview, "Trim was not committed exactly once")
        try await wait(model)
        try require(model.error == nil && model.canExport && model.player?.currentItem !== originalItem, "Committed preview did not rebuild")
        let duration = try await model.player!.currentItem!.asset.load(.duration).seconds
        try require(abs(duration - 1.2) < 0.01 && model.snapshot().settings.start == 0.4, "Committed range and preview disagree")
        await model.stop().value
    }
    actor ProgressLog {
        var values: [Double] = []
        func record(_ value: Double) { values.append(value) }
    }
    @MainActor
    static func checkCachedExport(project: VideoEditProject, folder: URL) async throws {
        let fm = FileManager.default
        let destinationFolder = folder.appendingPathComponent("File-only access", isDirectory: true)
        try fm.createDirectory(at: destinationFolder, withIntermediateDirectories: false)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destinationFolder.path) }
        let destination = destinationFolder.appendingPathComponent("export.mp4")
        let original = Data(repeating: 0x41, count: 2_000_000)
        try original.write(to: destination)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destinationFolder.path)
        let cache = folder.appendingPathComponent("file-only-cache")
        let service = VideoEditService()
        try await service.export(project, to: destination, cache: cache) { _ in }
        let result = try Data(contentsOf: destination)
        try require(result.count < original.count && result != original, "File-only save failed to overwrite/truncate output")
        try require(try fm.contentsOfDirectory(atPath: destinationFolder.path) == ["export.mp4"], "Export created sibling files")
        try require(try fm.contentsOfDirectory(atPath: cache.path).isEmpty, "Successful export left cache staging files")
        let asset = AVURLAsset(url: destination)
        let duration = try await asset.load(.duration).seconds
        try require(abs(duration - project.settings.duration) < 0.1, "File-only output is not playable")

        // A selected file without write access fails only at saving; retain the encoded video.
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: destination.path)
        do {
            try await service.export(project, to: destination, cache: cache) { _ in }
            throw Failure(description: "Read-only file accepted output")
        } catch VideoEditError.saveExportFailed(let url, _) {
            try require(url == destination, "Save recovery lost the selected file")
        }
        try require(try Data(contentsOf: destination) == result, "Failed save damaged the existing file")
        let cachedDirectories = try fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        try require(cachedDirectories.count == 1 && cachedDirectories[0].lastPathComponent.hasPrefix("Export-"), "Completed export was not retained in cache")
        let cachedResult = try Data(contentsOf: cachedDirectories[0].appendingPathComponent("encoded.mp4"))
        let retry = folder.appendingPathComponent("retry.mp4")
        let progress = ProgressLog()
        var renamed = project; renamed.name = "Renamed without edit changes"; renamed.playhead = 0.5
        try await service.export(renamed, to: retry, cache: cache) { await progress.record($0) }
        let updates = await progress.values
        try require(updates == [0.95, 1], "Saving retry re-encoded the cached video")
        try require(try Data(contentsOf: retry) == cachedResult, "Retry did not save the finished video")
        try require(try fm.contentsOfDirectory(atPath: cache.path).isEmpty, "Retry left cache files")

        // Read failure after opening the output must restore an existing destination.
        let rollbackDirectory = folder.appendingPathComponent("rollback-cache/Export-test")
        try fm.createDirectory(at: rollbackDirectory, withIntermediateDirectories: true)
        let rollbackDestination = folder.appendingPathComponent("rollback.mp4")
        try original.write(to: rollbackDestination)
        do {
            try EditFiles.saveExport(rollbackDirectory, to: rollbackDestination)
            throw Failure(description: "Invalid cached output accepted")
        } catch is Failure { throw Failure(description: "Invalid cached output accepted") } catch {}
        try require(try Data(contentsOf: rollbackDestination) == original, "Save rollback did not preserve old bytes")
        try require(try fm.contentsOfDirectory(atPath: rollbackDirectory.deletingLastPathComponent().path) == ["Export-test"], "Successful rollback retained its backup")

        let modelCache = folder.appendingPathComponent("model-export-cache")
        let model = VideoEditModel(project: project, cache: modelCache)
        try await wait(model)
        model.export(to: destination)
        try await wait(model)
        try require(model.exportSaveFailureURL == destination && model.error == nil && model.progress == 0.95, "Save failure did not offer file selection")
        try require(model.project.resultURL == nil && (try Data(contentsOf: destination)) == result, "Failed model save changed the existing result")
        let modelRetry = folder.appendingPathComponent("model-retry.mp4")
        model.exportSaveFailureURL = nil // Alert dismissal may run before its button action.
        model.export(to: modelRetry)
        try await wait(model)
        try require(model.error == nil && model.project.resultURL == modelRetry && model.progress == 1, "Model did not retry cached saving")
        model.export(to: destination)
        try await wait(model)
        try require(model.exportSaveFailureURL == destination && !(try fm.contentsOfDirectory(atPath: modelCache.path)).isEmpty, "Pending export missing before closing")
        await model.stop().value
        try require(try fm.contentsOfDirectory(atPath: modelCache.path).isEmpty, "Closing project left pending export files")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)

        // Projects written by the earlier folder-grant implementation still open;
        // decoding ignores those fields and saving no longer retains folder grants.
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as! [String: Any]
        legacy["exportDirectory"] = destinationFolder.absoluteString
        legacy["exportDirectoryBookmark"] = Data("obsolete".utf8).base64EncodedString()
        let reopened = try JSONDecoder().decode(VideoEditProject.self, from: JSONSerialization.data(withJSONObject: legacy))
        let rewritten = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reopened)) as! [String: Any]
        try require(reopened.id == project.id && rewritten["exportDirectory"] == nil && rewritten["exportDirectoryBookmark"] == nil, "Old folder grants were retained")
    }
    @MainActor
    static func checkProjects(video: URL, audio: URL, folder: URL) async throws {
        let paths = VideoEditPaths(projects: folder.appendingPathComponent("Projects"), caches: folder.appendingPathComponent("Caches"))
        var store = VideoEditProjectStore(paths: paths)
        let project = try store.create(name: "Test")
        let second = try store.create(name: "Independent")
        let model = store.model(for: project.id)!
        model.load(video); try await wait(model)
        try require(model.error == nil && model.source != nil, "Import failed: \(model.error ?? "unknown")")
        try require(model.outputName == "portrait-edited.mp4" && model.outputNameIsValid, "Default output filename did not follow the source")
        for invalid in ["", ".mp4", "../source", "folder/name", "bad:name", "line\nbreak"] {
            model.setOutputName(invalid)
            try require(!model.outputNameIsValid, "Invalid output name accepted: \(invalid)")
        }
        model.setOutputName("Custom finished video")
        model.normalizeOutputName()
        try require(model.outputName == "Custom finished video.mp4", "Output filename did not receive the MP4 extension")
        let configuredOutput = folder.appendingPathComponent("Configured output.mp4")
        let untouched = Data("Browse must not start export".utf8)
        try untouched.write(to: configuredOutput)
        model.configureOutput(configuredOutput)
        try require(model.project.outputURL == configuredOutput && model.project.outputBookmark != nil && model.outputName == configuredOutput.lastPathComponent,
                    "Output selection did not save the file reference and name")
        try require(!model.exporting && model.project.resultURL == nil && (try Data(contentsOf: configuredOutput)) == untouched,
                    "Choosing a destination exported or overwrote a file")
        model.exportConfiguredOutput()
        try require(model.exportReplacementURL == configuredOutput && !model.exporting, "Existing configured output did not require replacement confirmation")
        model.exportReplacementURL = nil
        model.update { $0.start = 0.3; $0.end = 1.7; $0.speed = 1.25; $0.gainDB = 2 }
        model.setAspect("1:1"); model.setZoom(canvas: 1.25, timeline: 2)
        try model.saveSRT("1\n00:00:00,500 --> 00:00:01,000\nSaved cue")
        model.importAudio(audio); try await wait(model)
        model.seek(0.7)
        try store.rename(project.id, to: "Renamed")
        try await Task.sleep(for: .milliseconds(450))
        let saved = try JSONDecoder().decode(VideoEditProject.self, from: Data(contentsOf: paths.directory(project.id).appendingPathComponent("project.json")))
        try require(saved.name == "Renamed" && saved.settings.speed == 1.25 && saved.audio?.bookmark != nil && saved.outputURL == configuredOutput && saved.outputName == "Configured output.mp4" && saved.outputBookmark != nil, "Autosave lost changes/bookmarks or output destination")
        store.close(project.id)
        store = VideoEditProjectStore(paths: paths)
        let reopened = store.model(for: project.id)!
        try await wait(reopened)
        try require(reopened.settings.start == 0.3 && reopened.settings.aspect == "1:1" && reopened.project.srt.contains("Saved cue") && reopened.project.timelineZoom == 2 && abs(reopened.playhead - 0.7) < 0.01, "Reopen lost project state")
        try require(reopened.outputDirectory.standardizedFileURL == folder.standardizedFileURL && reopened.outputName == "Configured output.mp4", "Reopen lost the output directory or filename")
        reopened.exportConfiguredOutput()
        try require(reopened.exportReplacementURL?.standardizedFileURL == configuredOutput.standardizedFileURL && !reopened.exporting,
                    "Reopened project did not reuse its selected file or ask before replacement")
        reopened.exportReplacementURL = nil
        try require(try Data(contentsOf: configuredOutput) == untouched, "Canceled replacement modified output")
        let invalidURL = folder.appendingPathComponent("invalid.mov"); try Data("invalid".utf8).write(to: invalidURL)
        reopened.load(invalidURL); try await wait(reopened)
        try require(reopened.source?.url == video && reopened.settings.speed == 1.25, "Failed replacement destroyed edits")
        store.close(project.id)
        let hidden = folder.appendingPathComponent("hidden.mov")
        try FileManager.default.copyItem(at: video, to: hidden)
        try FileManager.default.removeItem(at: video)
        let missing = store.model(for: project.id)!
        try require(missing.missing && missing.settings.speed == 1.25, "Missing source lost settings")
        missing.load(hidden, relocating: true); try await wait(missing)
        try require(!missing.missing && missing.settings.speed == 1.25, "Relocation reset edits")
        try await store.delete(project.id)
        try require(!FileManager.default.fileExists(atPath: paths.directory(project.id).path) && FileManager.default.fileExists(atPath: hidden.path) && store.projects.map(\.id) == [second.id], "Deletion removed originals or another project")
        try await store.delete(second.id)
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
