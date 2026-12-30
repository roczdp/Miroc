import AppKit
import AVFoundation

@main struct SizeExportSmokeTests {
    struct Failure: Error { let message: String }
    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(message: message) }
    }
    actor Reports {
        var phases = Set<String>()
        func append(_ value: ConversionProgress) { phases.insert(value.phase) }
    }
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixture" {
            try await makeVideo(URL(fileURLWithPath: CommandLine.arguments[2])); return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Miroc-size-export-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var source = ConversionSource(url: root.appendingPathComponent("source.mov"))
        source.width = 3840; source.height = 2160; source.fps = 60; source.duration = 145; source.channels = 2
        var settings = SizeExportSettings()
        let budget = SizeExportPlan(source: source, settings: settings)
        try require(budget.effectiveBytes == 47_500_000 && budget.audioBps == 128_000, "Decimal MB budget or safety margin incorrect")
        try require(budget.expectedBytes <= budget.effectiveBytes, "Budget exceeds effective limit")
        settings.targetMB = 5
        let reduced = SizeExportPlan(source: source, settings: settings)
        try require(reduced.fps == 30 && max(reduced.width, reduced.height) == 1280 && reduced.codec == "hevc" && reduced.changes.count == 4, "Fallback order did not run")
        settings.reduceFPS = false; settings.downscale = false; settings.convertHEVC = false
        let original = SizeExportPlan(source: source, settings: settings)
        try require(original.fps == 60 && original.width == 3840 && original.codec == "h264", "Disabled fallback modified output")
        source.duration = 3600
        try require(!SizeExportPlan(source: source, settings: settings).feasible, "Audio budget exhaustion accepted")
        print("Budget arithmetic, ordered fallback, disabled steps, and exhausted budget passed")
        let movie = root.appendingPathComponent("source.mov")
        try await makeVideo(movie)
        let inspector = ConversionService()
        source = try await inspector.inspect(movie, kind: .video)
        try require(source.channels == 0, "Silent fixture should not reserve audio")
        var project = SizeExportProject(name: "Export test")
        project.source = source; project.settings.targetMB = 5
        let service = SizeExportService(), reports = Reports()
        let destination = root.appendingPathComponent("result.mp4")
        let count = try await service.export(project, to: destination, cache: root.appendingPathComponent("cache")) { await reports.append($0) }
        try require(count > 0 && count <= 4_750_000, "Strict export size exceeds effective limit")
        let phases = await reports.phases
        try require(phases.contains("Analyzing · Pass 1 of 2") && phases.contains("Encoding · Pass 2 of 2"), "Both passes were not executed")
        let result = try await inspector.inspect(destination, kind: .video)
        try require(result.width == source.width && result.height == source.height && abs(result.duration - source.duration) < 0.2, "Export changed dimensions or duration")
        project.settings.twoPass = false; project.settings.codec = "hevc"
        _ = try await service.export(project, to: root.appendingPathComponent("fast.mp4"), cache: root.appendingPathComponent("cache")) { _ in }
        let existing = try Data(contentsOf: destination)
        let task = Task { try await service.export(project, to: destination, cache: root.appendingPathComponent("cache")) { _ in } }
        task.cancel()
        do { _ = try await task.value; throw Failure(message: "Cancelled export finished") } catch is CancellationError {}
        try require(try Data(contentsOf: destination) == existing, "Cancellation changed existing destination")
        try require(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("cache").path).isEmpty, "Export temporary files leaked")
        do {
            _ = try await service.export(project, to: movie, cache: root.appendingPathComponent("cache")) { _ in }
            throw Failure(message: "Source overwrite allowed")
        } catch is ConversionError {}
        let cancelledInFlight = Task {
            try await service.export(project, to: destination, cache: root.appendingPathComponent("cache")) { update in
                if update.fraction > 0.01 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await cancelledInFlight.value; throw Failure(message: "In-flight cancellation ignored") } catch is CancellationError {}
        try require(try Data(contentsOf: destination) == existing, "In-flight cancellation changed existing output")
        let linked = root.appendingPathComponent("linked-source.mp4")
        try FileManager.default.linkItem(at: movie, to: linked)
        do {
            _ = try await service.export(project, to: linked, cache: root.appendingPathComponent("cache")) { _ in }
            throw Failure(message: "Source hard link overwrite allowed")
        } catch is ConversionError {}
        let audioURL = root.appendingPathComponent("silent.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let file = try AVAudioFile(forWriting: audioURL, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000)!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 { memset(buffer.floatChannelData![channel], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size) }
        try file.write(from: buffer); file.close()
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: movie), audioAsset = AVURLAsset(url: audioURL)
        for (asset, type) in [(videoAsset, AVMediaType.video), (audioAsset, AVMediaType.audio)] {
            let track = try await asset.loadTracks(withMediaType: type)[0]
            try composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)!
                .insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 1.5, preferredTimescale: 600)), of: track, at: .zero)
        }
        let combined = root.appendingPathComponent("combined.mov")
        let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)!
        try await exporter.export(to: combined, as: .mov)
        project.source = try await inspector.inspect(combined, kind: .video)
        project.settings.twoPass = true; project.settings.audioKbps = 96
        let withAudio = root.appendingPathComponent("with-audio.mp4")
        _ = try await service.export(project, to: withAudio, cache: root.appendingPathComponent("cache")) { _ in }
        let audioInfo = try await inspector.inspect(withAudio, kind: .video)
        try require(audioInfo.channels == 2 && audioInfo.bytes <= 4_750_000, "AAC stereo or strict size verification failed")
        print("Strict two-pass export, fast HEVC export, decode verification, cancellation cleanup, and source protection passed")
        let paths = SizeExportPaths(projects: root.appendingPathComponent("projects"), caches: root.appendingPathComponent("project-caches"))
        let store = SizeExportProjectStore(paths: paths)
        let created = try store.create(name: "First export")
        let other = try store.create(name: "Second export")
        let model = store.model(for: created.id)!
        model.load(movie)
        for _ in 0..<1000 {
            if !model.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try require(model.project.source != nil, "Project import failed")
        model.update { $0.targetMB = 23; $0.audioKbps = 96; $0.twoPass = false }
        model.setOutputName("custom.mp4"); try store.rename(created.id, to: "Renamed export")
        store.close(created.id)
        let reloaded = SizeExportProjectStore(paths: paths)
        let reopened = reloaded.model(for: created.id)!
        try require(reopened.settings.targetMB == 23 && reopened.settings.audioKbps == 96 && !reopened.settings.twoPass, "Export settings were not restored")
        try require(reopened.outputName == "custom.mp4" && reopened.project.name == "Renamed export", "Filename or project rename not restored")
        try require(reloaded.projects.first(where: { $0.id == other.id })?.source == nil, "Project workspaces are not independent")
        reopened.update { $0.targetMB = .nan; $0.safetyPercent = .infinity }
        try require(reopened.settings.targetMB.isFinite && reopened.settings.safetyPercent.isFinite, "Non-finite user input not normalized")
        try await reloaded.delete(created.id)
        try require(!FileManager.default.fileExists(atPath: paths.directory(created.id).path) && FileManager.default.fileExists(atPath: movie.path), "Project deletion damaged original media")
        print("Project persistence, independent workspaces, rename, input validation, and deletion passed")
        print("Size export smoke tests passed")
    }
    static func makeVideo(_ url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 96])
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
}
