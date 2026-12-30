import AVFoundation

actor SizeExportService {
    private let converter = ConversionService()

    func export(_ project: SizeExportProject, to destination: URL, cache: URL,
                progress: @escaping ConversionService.Progress) async throws -> Int64 {
        guard let source = project.source else { throw ConversionError.message(String(localized: "Import a video to begin exporting.")) }
        let s = project.settings
        guard s.targetMB.isFinite, (5...500).contains(s.targetMB), s.safetyPercent.isFinite,
              (0...20).contains(s.safetyPercent), [64, 96, 128, 192, 256].contains(s.audioKbps),
              ["h264", "hevc"].contains(s.codec), source.duration.isFinite, source.duration > 0 else {
            throw ConversionError.message(String(localized: "The export settings are outside the supported range."))
        }
        let plan = SizeExportPlan(source: source, settings: s)
        guard plan.feasible else { throw ConversionError.message(String(localized: "The audio leaves too little space for video. Increase the target or lower the audio bitrate.")) }
        let sourceURL = source.resolvedURL.resolvingSymlinksInPath().standardizedFileURL
        let outputURL = destination.resolvingSymlinksInPath().standardizedFileURL
        let sourceID = try? sourceURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        let outputID = try? outputURL.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
        guard sourceURL != outputURL, sourceID == nil || outputID == nil || sourceID != outputID else {
            throw ConversionError.message(String(localized: "Choose a different filename to protect the source file."))
        }
        let url = source.resolvedURL
        let grant = url.startAccessingSecurityScopedResource(), outputGrant = destination.startAccessingSecurityScopedResource()
        let folder = cache.appendingPathComponent("Export-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: folder)
            if grant { url.stopAccessingSecurityScopedResource() }
            if outputGrant { destination.stopAccessingSecurityScopedResource() }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var settings = ConversionSettings()
        settings.videoCodec = plan.codec; settings.videoProfile = "main"; settings.hdrMode = "sdr"
        settings.maxDimension = max(plan.width, plan.height); settings.fps = plan.fps
        settings.videoAudio = source.channels > 0 ? "aac" : "none"; settings.audioKbps = s.audioKbps
        settings.preserveMetadata = false
        var bitrate = plan.videoBps
        let passes = s.twoPass ? 2 : 1
        // Pass 1 measures the actual encoded complexity and container cost. Pass 2
        // uses that measurement to correct the rate; final bytes are always checked.
        for pass in 1...(s.twoPass ? 4 : 1) {
            try Task.checkCancellation()
            let output = folder.appendingPathComponent("pass-\(pass).mp4")
            let base = pass == 1 ? 0.0 : (s.twoPass ? 0.45 : 0)
            let span = s.twoPass ? (pass == 1 ? 0.45 : 0.52) : 0.97
            await progress(.init(fraction: base, phase: pass == 1 && s.twoPass ? "Analyzing · Pass 1 of 2" : pass <= passes ? "Encoding · Pass \(min(pass, passes)) of \(passes)" : "Correcting file size"))
            try await converter.exportVideo(url, to: output, source: source, settings: settings,
                control: ConversionControl(), targetBitrate: bitrate) { update in
                var value = update; value.fraction = base + span * update.fraction
                value.phase = pass == 1 && s.twoPass ? "Analyzing · Pass 1 of 2" : pass <= passes ? "Encoding · Pass \(min(pass, passes)) of \(passes)" : "Correcting file size"
                await progress(value)
            }
            try Task.checkCancellation()
            let bytes = Int64(try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard bytes > 0 else { throw ConversionError.message(String(localized: "The encoder produced an empty file.")) }
            if pass >= passes && (!s.twoPass || Double(bytes) <= plan.effectiveBytes) {
                await progress(.init(fraction: 0.98, phase: "Verifying and saving"))
                try EditFiles.saveExport(output, to: destination)
                let actual = Int64(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                guard actual == bytes else { throw ConversionError.message(String(localized: "The saved file size could not be verified.")) }
                await progress(.init(fraction: 1, phase: "Export complete"))
                return actual
            }
            let audioBytes = Double(plan.audioBps) * source.duration / 8
            let ratio = max(0.1, (plan.effectiveBytes * 0.97 - audioBytes) / max(1, Double(bytes) - audioBytes))
            bitrate = max(32_000, Int(min(Double(plan.videoBps) * 2, Double(bitrate) * ratio)))
            try FileManager.default.removeItem(at: output)
        }
        throw ConversionError.message(String(localized: "The encoder could not meet this size limit. Increase the target or enable more fallback options."))
    }
}
