import Foundation
import AVFoundation
import AppKit
import ImageIO

@main struct ConverterSmokeTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws { if try !value() { throw Failure(description: message) } }
    static func audio(_ url: URL) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88200)!
        buffer.frameLength = buffer.frameCapacity
        for c in 0..<2 { for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![c][i] = Float(sin(Double(i) * .pi * 2 * 220 / 44100) * 0.05) } }
        try file.write(from: buffer); file.close()
        let id3 = ConversionContainers.id3(tags: ["title": "音乐测试", "artist": "Miroc", "album": "Album", "track": "2"], artwork: try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("source.jpg")))
        let handle = try FileHandle(forUpdating: url); _ = try handle.seekToEnd(); try handle.write(contentsOf: Data("id3 ".utf8)); try handle.write(contentsOf: ConversionContainers.le(UInt32(id3.count))); try handle.write(contentsOf: id3)
        if id3.count % 2 == 1 { try handle.write(contentsOf: Data([0])) }; let size = try handle.seekToEnd(); try handle.seek(toOffset: 4); try handle.write(contentsOf: ConversionContainers.le(UInt32(size - 8))); try handle.close()
    }
    static func image(_ url: URL) throws {
        let context = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 1280, space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.2, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, context.makeImage()!, [kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.8], kCGImagePropertyOrientation: 6] as CFDictionary)
        try require(CGImageDestinationFinalize(dest), "Fixture image failed")
    }
    static func video(_ url: URL, portrait: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96])
        if portrait { input.transform = CGAffineTransform(rotationAngle: .pi / 2) }
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 96])
        writer.startWriting(); writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, []); memset(CVPixelBufferGetBaseAddress(buffer!)!, Int32(frame * 7), CVPixelBufferGetBytesPerRow(buffer!) * 96); CVPixelBufferUnlockBaseAddress(buffer!, [])
            try require(adaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(frame), timescale: 15)), "Fixture frame failed")
        }
        input.markAsFinished(); await writer.finishWriting(); try require(writer.status == .completed, "Fixture video failed")
    }
    static func main() async throws {
        try bitrateChecks()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Miroc-converter-tests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { if ProcessInfo.processInfo.environment["MIROC_KEEP_FIXTURES"] == nil { try? FileManager.default.removeItem(at: root) } }
        print("Fixtures:", root.path)
        try require(ExtraCodecs.shared.available, "Bundled codec library did not load")
        let service = ConversionService(); let control = ConversionControl()
        let picture = root.appendingPathComponent("source.jpg"); try image(picture)
        let photo = try await service.inspect(picture, kind: .image)
        for format in ["jpeg", "png", "tiff", "heic", "avif", "webp"] {
            var w = ConversionWorkspace(source: photo); w.settings.imageFormat = format; w.settings.colorSpace = "srgb"; w.outputDirectory = root; w.outputName = "image-\(format).\(format)"
            let result = try await service.export(w, kind: .image, replace: false, control: control) { _ in }
            let input = CGImageSourceCreateWithURL(result.url as CFURL, nil)!
            let image = CGImageSourceCreateImageAtIndex(input, 0, nil)!
            try require(image.width == 200 && image.height == 320 && result.bytes > 0, "Orientation failed: \(format)")
            let props = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as! [CFString: Any]
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            try require(exif?[kCGImagePropertyExifFNumber] != nil, "EXIF was lost: \(format)")
            let preview = try await service.imagePreview(photo, settings: w.settings)
            try require(preview.after.width == 200, "Image preview failed")
            print("Image passed:", format)
        }
        let sound = root.appendingPathComponent("source.wav"); try audio(sound)
        let source = try await service.inspect(sound, kind: .audio)
        let peaks = try await service.waveform(source, cache: root.appendingPathComponent("wave.json"))
        try require(peaks.count == 16384 && peaks.max()! > 0.04, "Waveform failed")
        for format in ["flac", "alac", "aac", "wav", "aiff", "mp3", "opus"] {
            var w = ConversionWorkspace(source: source); w.settings.audioFormat = format; w.settings.sampleRate = 48000; w.settings.channels = 1; w.settings.normalize = true; w.outputDirectory = root; w.outputName = "audio-\(format).\(w.fileExtension(for: .audio))"
            let result = try await service.export(w, kind: .audio, replace: false, control: control) { _ in }
            let file = try AVAudioFile(forReading: result.url)
            try require(file.fileFormat.sampleRate == 48000 && file.fileFormat.channelCount == 1, "Audio format failed: \(format)")
            try require(abs(Double(file.length) / 48000 - 2) < 0.12, "Audio duration failed: \(format)")
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            let asset = AVURLAsset(url: result.url)
            let tags = try await asset.load(.commonMetadata)
            let title = try await tags.first(where: { $0.commonKey == .commonKeyTitle })?.load(.stringValue) ?? (try? ConversionContainers.readComments(result.url)["title"])
            try require(title == "音乐测试", "Audio title lost: \(format), got \(title ?? "nil")")
            let readTags = await service.audioTags(result.url)
            try require(readTags.artwork != nil, "Audio artwork lost: \(format)")
            print("Audio passed:", format)
        }
        let movie = root.appendingPathComponent("source.mov"); try await video(movie, portrait: true)
        let clip = try await service.inspect(movie, kind: .video)
        try require(clip.width == 96 && clip.height == 160, "Portrait inspection failed")
        for codec in ["h264", "hevc", "prores", "av1"] {
            var w = ConversionWorkspace(source: clip); w.settings.videoCodec = codec; w.settings.videoProfile = codec == "prores" ? "422" : "main"; w.settings.maxDimension = 128; w.settings.fps = 10; w.settings.videoAudio = "none"; w.outputDirectory = root; w.outputName = "video-\(codec).\(w.fileExtension(for: .video))"
            w.settings.bitratePreset = codec == "h264" ? .low : codec == "av1" ? .high : .medium
            let result = try await service.export(w, kind: .video, replace: false, control: control) { _ in }
            let info = try await service.inspect(result.url, kind: .video)
            try require(info.width == 76 && info.height == 128 && abs(info.fps - 10) < 0.1, "Video settings failed: \(codec) \(info.summary)")
            let asset = AVURLAsset(url: result.url)
            let generator = AVAssetImageGenerator(asset: asset)
            if codec != "av1" { let _ = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)) }
            print("Video passed:", codec)
        }
        var matched = ConversionWorkspace(source: clip)
        matched.settings.videoCodec = "h264"; matched.settings.bitratePreset = .source
        matched.settings.videoAudio = "none"; matched.outputDirectory = root; matched.outputName = "matched.mp4"
        let matchedResult = try await service.export(matched, kind: .video, replace: false, control: control) { _ in }
        let _ = try await AVAssetImageGenerator(asset: AVURLAsset(url: matchedResult.url)).image(at: .zero)
        try await bitrateEstimateChecks(root, source: clip)
        try await extendedChecks(root, service: service, photo: photo, source: source, clip: clip)
        var w = ConversionWorkspace(source: photo); w.outputDirectory = root; w.outputName = "cancel.heic"
        let cancelled = Task { try await service.export(w, kind: .image, replace: false, control: control) { _ in } }; cancelled.cancel()
        do { _ = try await cancelled.value; throw Failure(description: "Cancellation ignored") } catch is CancellationError { }
        w.outputName = "source.jpg"; w.settings.imageFormat = "jpeg"
        do { _ = try ConversionFiles.destination(workspace: w, kind: .image); throw Failure(description: "Source overwrite allowed") } catch is ConversionError { }
        try await projectChecks(root, source: source, photo: photo, clip: clip)
        print("Converter smoke tests passed")
    }
    static func bitrateChecks() throws {
        var source = ConversionSource(url: URL(fileURLWithPath: "/tmp/bitrate-policy.mov"))
        source.width = 1920; source.height = 1080; source.fps = 30; source.bitrate = 9_123_456
        var settings = ConversionSettings(); settings.videoCodec = "h264"
        func rate(_ settings: ConversionSettings, _ source: ConversionSource) -> Int {
            VideoConversionPlan(source: source, settings: settings).bitrate!
        }
        let medium = rate(settings, source)
        settings.bitratePreset = .low; let low = rate(settings, source)
        settings.bitratePreset = .high; let high = rate(settings, source)
        try require(low < medium && medium < high, "Bitrate tiers must increase")
        settings.bitratePreset = .medium; settings.maxDimension = 1280
        try require(rate(settings, source) < medium, "Downscaling should reduce automatic bitrate")
        settings.maxDimension = 0; settings.fps = 60
        try require(rate(settings, source) > medium, "Higher frame rate needs more bitrate")
        settings.fps = 0; settings.videoCodec = "hevc"; let hevc = rate(settings, source)
        settings.videoCodec = "av1"
        try require(rate(settings, source) < hevc && hevc < medium, "Codec efficiency should affect bitrate")
        settings.videoCodec = "hevc"; source.hdr = true
        try require(rate(settings, source) > hevc, "Preserved HDR needs headroom")
        settings.hdrMode = "sdr"
        try require(rate(settings, source) == hevc, "SDR conversion should remove HDR headroom")
        settings.bitratePreset = .source; settings.maxDimension = 640; settings.fps = 60
        try require(rate(settings, source) == source.bitrate, "Source preset should retain the original track average")
        source.bitrate = 180_000_000
        try require(rate(settings, source) == source.bitrate, "Source rates over 100 Mbps must not be silently capped")
        source.bitrate = 0
        let fallback = VideoConversionPlan(source: source, settings: settings)
        settings.bitratePreset = .medium
        try require(fallback.preset == .medium && fallback.bitrate == rate(settings, source), "Missing source rate should fall back to Medium")
        settings.videoCodec = "prores"
        try require(VideoConversionPlan(source: source, settings: settings).bitrate == nil, "ProRes rate is profile-controlled")
        for preset in VideoBitratePreset.allCases {
            settings.bitratePreset = preset
            let restored = try JSONDecoder().decode(ConversionSettings.self, from: JSONEncoder().encode(settings))
            try require(restored.bitratePreset == preset, "Bitrate preset was not restored")
        }
        print("Adaptive bitrate tiers and persistence passed")
    }
    @MainActor static func bitrateEstimateChecks(_ root: URL, source: ConversionSource) async throws {
        var project = ConversionProject(name: "Bitrate estimate", kind: .video)
        project.workspace.source = source; project.workspace.settings.videoAudio = "none"
        let model = ConversionModel(project: project, cache: root.appendingPathComponent("bitrate-cache"))
        for preset in VideoBitratePreset.allCases {
            model.update { $0.settings.bitratePreset = preset }
            let plan = VideoConversionPlan(source: source, settings: model.workspace.settings)
            let expected = ByteCountFormatter.string(fromByteCount: Int64(source.duration * Double(plan.bitrate!) / 8), countStyle: .file)
            try require(model.estimate == expected, "Size estimate must use the encoder's bitrate for \(preset)")
        }
        _ = model.stop()
    }
    static func extendedChecks(_ root: URL, service: ConversionService, photo: ConversionSource, source: ConversionSource, clip: ConversionSource) async throws {
        // A real audio track exercises writer backpressure and the interleaved A/V loop.
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: clip.url), audioAsset = AVURLAsset(url: source.url)
        let vt = try await videoAsset.loadTracks(withMediaType: .video)[0]
        let at = try await audioAsset.loadTracks(withMediaType: .audio)[0]
        let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600)), of: vt, at: .zero)
        videoTrack.preferredTransform = try await vt.load(.preferredTransform)
        let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600)), of: at, at: .zero)
        let combined = root.appendingPathComponent("combined.mov")
        let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)!
        try await exporter.export(to: combined, as: .mov)
        let combinedSource = try await service.inspect(combined, kind: .video)
        for audio in ["aac", "alac", "av1-aac"] {
            var w = ConversionWorkspace(source: combinedSource); w.outputDirectory = root; w.outputName = "combined-\(audio).mp4"; w.settings.videoAudio = audio == "av1-aac" ? "aac" : audio; w.settings.videoCodec = audio == "av1-aac" ? "av1" : "h264"
            let result = try await service.export(w, kind: .video, replace: false, control: ConversionControl()) { _ in }
            let tracks = try await AVURLAsset(url: result.url).loadTracks(withMediaType: .audio)
            try require(tracks.count == 1, "Converted video lost audio")
            let range = try await tracks[0].load(.timeRange)
            try require(abs(range.duration.seconds - 2) < 0.1, "Converted audio duration incorrect")
        }
        for codec in ["hevc", "av1"] {
            var w = ConversionWorkspace(source: clip); w.outputDirectory = root; w.outputName = "tenbit-\(codec).mp4"; w.settings.videoProfile = "main10"; w.settings.videoCodec = codec
            _ = try await service.export(w, kind: .video, replace: false, control: ConversionControl()) { _ in }
        }
        let hdrURL = root.appendingPathComponent("hdr-source.mov")
        let hdrWriter = try AVAssetWriter(outputURL: hdrURL, fileType: .mov)
        let hdrInput = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 128, AVVideoHeightKey: 128, AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: "HEVC_Main10_AutoLevel"], AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]])
        hdrWriter.add(hdrInput)
        let hdrAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: hdrInput, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelBufferWidthKey as String: 128, kCVPixelBufferHeightKey as String: 128])
        hdrWriter.startWriting(); hdrWriter.startSession(atSourceTime: .zero)
        for frame in 0..<10 {
            while !hdrInput.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, hdrAdaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            for plane in 0..<2 {
                let pointer = CVPixelBufferGetBaseAddressOfPlane(buffer!, plane)!.assumingMemoryBound(to: UInt16.self)
                let count = CVPixelBufferGetBytesPerRowOfPlane(buffer!, plane) * CVPixelBufferGetHeightOfPlane(buffer!, plane) / 2
                pointer.initialize(repeating: plane == 0 ? UInt16(300 + frame * 20) << 6 : UInt16(512) << 6, count: count)
            }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            try require(hdrAdaptor.append(buffer!, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)), "HDR fixture failed")
        }
        hdrInput.markAsFinished(); await hdrWriter.finishWriting()
        let hdr = try await service.inspect(hdrURL, kind: .video); try require(hdr.hdr, "HDR source was not detected")
        for codec in ["hevc", "prores", "av1"] {
            var workspace = ConversionWorkspace(source: hdr); workspace.outputDirectory = root; workspace.outputName = "hdr-\(codec).\(codec == "prores" ? "mov" : "mp4")"; workspace.settings.videoCodec = codec; workspace.settings.videoProfile = codec == "prores" ? "422" : "main10"
            let result = try await service.export(workspace, kind: .video, replace: false, control: ConversionControl()) { _ in }
            let inspected = try await service.inspect(result.url, kind: .video)
            try require(inspected.hdr && inspected.color.contains("2020"), "HDR metadata was lost: \(codec)")
        }
        var sdr = ConversionWorkspace(source: hdr); sdr.outputDirectory = root; sdr.outputName = "tonemap.mp4"; sdr.settings.videoCodec = "h264"; sdr.settings.hdrMode = "sdr"
        let sdrResult = try await service.export(sdr, kind: .video, replace: false, control: ConversionControl()) { _ in }
        let sdrInfo = try await service.inspect(sdrResult.url, kind: .video)
        try require(!sdrInfo.hdr, "SDR output kept HDR signaling")
        // Pause must hold progress until resumed; cancellation must wake a paused operation.
        let control = ConversionControl(); await control.setPaused(true)
        let checkpoint = Task { try await control.checkpoint(); try Task.checkCancellation() }
        try await Task.sleep(for: .milliseconds(70)); checkpoint.cancel()
        do { try await checkpoint.value; throw Failure(description: "Paused cancellation ignored") } catch is CancellationError { }
        await control.setPaused(false)
        let counter = TestCounter()
        var w = ConversionWorkspace(source: source); w.outputDirectory = root; w.outputName = "cancel-audio.flac"; w.settings.normalize = true
        let snapshot = w
        let operation = Task { try await service.export(snapshot, kind: .audio, replace: false, control: control) { _ in await counter.increment(); await control.setPaused(true) } }
        while await counter.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
        operation.cancel()
        do { _ = try await operation.value; throw Failure(description: "In-flight cancellation ignored") } catch is CancellationError { }
        let leftovers = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(".Miroc-") }
        try require(leftovers.isEmpty, "Cancelled conversion left partial files")
        var image = ConversionWorkspace(source: photo); image.outputDirectory = root; image.outputName = "existing.jpg"; image.settings.imageFormat = "jpeg"; image.settings.preserveMetadata = false; image.settings.embedProfile = false
        let destination = root.appendingPathComponent("existing.jpg"); let marker = Data("original".utf8); try marker.write(to: destination)
        do { _ = try await service.export(image, kind: .image, replace: false, control: ConversionControl()) { _ in }; throw Failure(description: "Unapproved replacement allowed") } catch is ConversionError { }
        try require(try Data(contentsOf: destination) == marker, "Unapproved replacement changed output")
        _ = try await service.export(image, kind: .image, replace: true, control: ConversionControl()) { _ in }
        let props = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(destination as CFURL, nil)!, 0, nil) as! [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        try require(exif?[kCGImagePropertyExifFNumber] == nil, "Metadata-off preserved EXIF")
        var meter = ConversionLoudnessMeter(channels: 1)
        let file = try AVAudioFile(forReading: root.appendingPathComponent("audio-wav.wav"))
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer); meter.process(buffer)
        try require(abs(meter.gain(target: -16, peakDB: -1) - 1) < 0.05, "Loudness target did not converge")
        print("Extended A/V, 10-bit, pause, cancellation, metadata, replacement, and loudness checks passed")
    }
    @MainActor static func projectChecks(_ root: URL, source: ConversionSource, photo: ConversionSource, clip: ConversionSource) async throws {
        let paths = ConversionPaths(projects: root.appendingPathComponent("projects"), caches: root.appendingPathComponent("caches"))
        let store = ConversionProjectStore(paths: paths)
        let a = try store.create(name: "A", kind: .audio), b = try store.create(name: "B", kind: .video)
        let c = try store.create(name: "C", kind: .image)
        for (kind, id) in [(ConversionKind.audio, a.id), (.video, b.id), (.image, c.id)] {
            try require(store.projects(for: kind).map(\.id) == [id], "Project lists must isolate \(kind)")
        }
        let videoModel = store.model(for: b.id)!, imageModel = store.model(for: c.id)!
        videoModel.update { $0.source = clip; $0.settings.bitratePreset = .high; $0.outputName = "video.mp4" }
        imageModel.update { $0.source = photo; $0.settings.imageFormat = "png"; $0.outputName = "image.png" }
        let model = store.model(for: a.id)!
        model.update { $0.source = source; $0.outputName = "saved.flac"; $0.settings.normalize = true }
        store.flush(); store.close(a.id)
        let restored = ConversionProjectStore(paths: paths)
        let saved = restored.model(for: a.id)!
        try require(saved.kind == .audio && saved.workspace.settings.normalize && saved.workspace.source != nil, "Project restore failed")
        let restoredVideo = restored.model(for: b.id)!, restoredImage = restored.model(for: c.id)!
        try require(restoredVideo.kind == .video && restoredVideo.workspace.source?.url == clip.url && restoredVideo.workspace.settings.bitratePreset == .high, "Video project restore failed")
        try require(restoredImage.kind == .image && restoredImage.workspace.source?.url == photo.url && restoredImage.workspace.settings.imageFormat == "png", "Image project restore failed")
        for kind in ConversionKind.allCases {
            try require(restored.projects(for: kind).count == 1, "Restored project category count incorrect")
        }
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(a)) as! [String: Any]
        try require(encoded["kind"] as? String == "audio" && encoded["workspace"] != nil && encoded["selectedKind"] == nil && encoded["video"] == nil, "Project should store one fixed kind and workspace")
        try restored.rename(a.id, to: "Renamed"); try require(saved.project.name == "Renamed", "Rename failed")
        try await restored.delete(a.id); try require(!FileManager.default.fileExists(atPath: paths.directory(a.id).path), "Project deletion failed")
        try require(restored.projects(for: .audio).isEmpty && restored.projects(for: .video).count == 1 && restored.projects(for: .image).count == 1, "Deleting one category affected another")
        let missingURL = root.appendingPathComponent("missing.wav")
        var missingProject = try restored.create(name: "Missing", kind: .audio)
        var missingSource = source; missingSource.url = missingURL; missingSource.bookmark = nil
        missingProject.workspace.source = missingSource; try restored.write(missingProject)
        let reopen = ConversionProjectStore(paths: paths)
        let missingModel = reopen.model(for: missingProject.id)!
        try require(missingModel.missing, "Missing source not detected")
        missingModel.load(source.url, relocating: true)
        while missingModel.busy { try await Task.sleep(for: .milliseconds(10)) }
        try require(!missingModel.missing && missingModel.workspace.source?.url == source.url, "Source relocation failed")
        let bad = root.appendingPathComponent("broken.wav"); try Data("invalid".utf8).write(to: bad)
        missingModel.load(bad)
        while missingModel.busy { try await Task.sleep(for: .milliseconds(10)) }
        try require(missingModel.error != nil && missingModel.workspace.source?.url == source.url, "Failed replacement lost current source")
        missingModel.update { $0.outputName = "new.name" }
        try require(missingModel.workspace.outputName == "new.name", "Filename editing appended extensions while typing")
        try await reopen.delete(missingProject.id)
        _ = saved.stop(); restored.close(b.id); restored.close(c.id)
        store.close(b.id); store.close(c.id)
        print("Independent video/audio/image project categories, persistence and deletion passed")
    }
}

actor TestCounter { var value = 0; func increment() { value += 1 } }
