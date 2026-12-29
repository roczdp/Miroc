import AppKit
import AVFoundation
import CoreImage
import CoreText

nonisolated struct EditPreviewData: @unchecked Sendable {
    var thumbnails: [CGImage]
    var waveform: [Float]
}

nonisolated private struct EditExportSignature: Encodable {
    var source: EditMedia
    var audio: EditMedia?
    var settings: VideoEditSettings
    var srt: String
}

nonisolated private struct EditRenderedSubtitle: @unchecked Sendable {
    var start: Double
    var end: Double
    var image: CIImage
}

nonisolated struct EditComposition: @unchecked Sendable {
    var asset: AVMutableComposition
    var video: AVMutableVideoComposition
    var audio: AVMutableAudioMix
    var width: Int
    var height: Int
    var meter: EditAudioMeter
}

actor VideoEditService {
    typealias Progress = @Sendable (Double) async -> Void
    private var cachedExport: (project: Data, file: URL)?

    func inspect(_ url: URL, video: Bool) async throws -> EditMedia {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw VideoEditError.message(String(localized: "This media file has no playable duration.")) }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        var media = EditMedia(url: url, bookmark: try EditFiles.bookmark(url), duration: duration, hasAudio: !audio.isEmpty)
        if video {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoEditError.message(String(localized: "Choose a file with a video track.")) }
            let size = try await track.load(.naturalSize), transform = try await track.load(.preferredTransform)
            let rect = CGRect(origin: .zero, size: size).applying(transform)
            media.width = Int(abs(rect.width).rounded()); media.height = Int(abs(rect.height).rounded())
            media.fps = Double(try await track.load(.nominalFrameRate))
            if !media.fps.isFinite || media.fps < 1 { media.fps = 30 }
            media.bitrate = Double(try await track.load(.estimatedDataRate))
            guard media.width >= 2, media.height >= 2 else { throw VideoEditError.message(String(localized: "The video dimensions are invalid.")) }
        } else if audio.isEmpty { throw VideoEditError.message(String(localized: "Choose a file with an audio track.")) }
        try Task.checkCancellation()
        return media
    }

    func previews(_ source: EditMedia, audio: EditMedia?) async throws -> EditPreviewData {
        let url = source.resolvedURL, audioURL = (audio ?? source).resolvedURL
        let grant = url.startAccessingSecurityScopedResource(), audioGrant = audioURL.startAccessingSecurityScopedResource()
        defer { if grant { url.stopAccessingSecurityScopedResource() }; if audioGrant { audioURL.stopAccessingSecurityScopedResource() } }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 100)
        var images: [CGImage] = []
        for index in 0..<20 {
            try Task.checkCancellation()
            let time = CMTime(seconds: source.duration * Double(index) / 20, preferredTimescale: 60000)
            if let image = try? await generator.image(at: time).image { images.append(image) }
        }
        let audioAsset = AVURLAsset(url: audioURL)
        guard let track = try await audioAsset.loadTracks(withMediaType: .audio).first else { return EditPreviewData(thumbnails: images, waveform: []) }
        let reader = try AVAssetReader(asset: audioAsset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        guard reader.canAdd(output) else { return EditPreviewData(thumbnails: images, waveform: []) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? VideoEditError.message(String(localized: "Unable to read the audio waveform.")) }
        defer { reader.cancelReading() }
        var peaks = [Float](repeating: 0, count: 320)
        let duration = (audio ?? source).duration
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            var values = [Float](repeating: 0, count: count)
            let status = values.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress!) }
            guard status == kCMBlockBufferNoErr else { continue }
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            for (index, value) in values.enumerated() where value.isFinite {
                let seconds = start + Double(index) / 8000
                let bucket = min(319, max(0, Int(seconds / duration * 320)))
                peaks[bucket] = max(peaks[bucket], abs(value))
            }
        }
        if reader.status == .failed { throw reader.error ?? VideoEditError.message(String(localized: "Unable to read the audio waveform.")) }
        return EditPreviewData(thumbnails: images, waveform: peaks)
    }

    func compose(_ project: VideoEditProject, cropped: Bool) async throws -> EditComposition {
        guard let source = project.source else { throw VideoEditError.message(String(localized: "Import a video to begin editing.")) }
        let s = project.settings
        guard [s.start, s.end, s.speed, s.gainDB, s.crop.x, s.crop.y, s.crop.width, s.crop.height, s.subtitleSize].allSatisfy(\.isFinite),
              s.start >= 0, s.end > s.start, s.end <= source.duration + 0.001, (0.5...2).contains(s.speed), (-60...12).contains(s.gainDB),
              s.crop.x >= 0, s.crop.y >= 0, s.crop.width > 0, s.crop.height > 0,
              s.crop.x + s.crop.width <= 1.000001, s.crop.y + s.crop.height <= 1.000001,
              (12...96).contains(s.subtitleSize) else { throw VideoEditError.message(String(localized: "The edit settings are outside the supported range.")) }
        let asset = AVURLAsset(url: source.resolvedURL)
        guard let original = try await asset.loadTracks(withMediaType: .video).first else { throw VideoEditError.message(String(localized: "The source video track is missing.")) }
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw CocoaError(.fileReadCorruptFile) }
        let range = CMTimeRange(start: time(s.start), end: time(s.end))
        try track.insertTimeRange(range, of: original, at: .zero)
        track.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: time(s.duration))
        let pixelCrop = cropped ? s.crop.pixels(width: source.width, height: source.height) : CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let size = try await original.load(.naturalSize), transform = try await original.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: size).applying(transform)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform.concatenating(CGAffineTransform(translationX: -bounds.minX - pixelCrop.minX, y: -bounds.minY - pixelCrop.minY)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: time(s.duration))
        instruction.layerInstructions = [layer]
        let video = AVMutableVideoComposition()
        video.instructions = [instruction]
        video.renderSize = pixelCrop.size
        video.frameDuration = CMTime(seconds: 1 / max(1, min(60, source.fps)), preferredTimescale: 600000)
        let mix = AVMutableAudioMix()
        let meter = EditAudioMeter()
        var parameters: [AVAudioMixInputParameters] = []
        func addAudio(_ original: AVAssetTrack, range: CMTimeRange, scaled: Bool) throws {
            guard let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw CocoaError(.fileReadCorruptFile) }
            try audioTrack.insertTimeRange(range, of: original, at: .zero)
            if scaled { audioTrack.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: time(s.duration)) }
            let input = AVMutableAudioMixInputParameters(track: audioTrack)
            input.setVolume(1, at: .zero)
            input.audioTapProcessor = try EditAudioTap.make(gain: Float(pow(10, s.gainDB / 20)), meter: meter)
            input.audioTimePitchAlgorithm = s.preservePitch ? .spectral : .varispeed
            parameters.append(input)
        }
        if !s.muteOriginal && (project.audio == nil || s.mixOriginal), let originalAudio = try await asset.loadTracks(withMediaType: .audio).first {
            let available = try await originalAudio.load(.timeRange)
            let intersection = CMTimeRangeGetIntersection(range, otherRange: available)
            if intersection.duration.seconds > 0 {
                // Retain source offsets when an audio track starts after the video.
                guard let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw CocoaError(.fileReadCorruptFile) }
                try audioTrack.insertTimeRange(intersection, of: originalAudio, at: intersection.start - range.start)
                audioTrack.scaleTimeRange(CMTimeRange(start: .zero, duration: range.duration), toDuration: time(s.duration))
                let input = AVMutableAudioMixInputParameters(track: audioTrack)
                input.setVolume(1, at: .zero)
                input.audioTapProcessor = try EditAudioTap.make(gain: Float(pow(10, s.gainDB / 20)), meter: meter)
                input.audioTimePitchAlgorithm = s.preservePitch ? .spectral : .varispeed
                parameters.append(input)
            }
        }
        if let audio = project.audio {
            let audioAsset = AVURLAsset(url: audio.resolvedURL)
            guard let originalAudio = try await audioAsset.loadTracks(withMediaType: .audio).first else { throw VideoEditError.message(String(localized: "The added audio track is missing. Locate the file or remove it.")) }
            try addAudio(originalAudio, range: CMTimeRange(start: .zero, duration: time(min(audio.duration, s.duration))), scaled: false)
        }
        mix.inputParameters = parameters
        return EditComposition(asset: composition, video: video, audio: mix, width: Int(pixelCrop.width), height: Int(pixelCrop.height), meter: meter)
    }

    func export(_ project: VideoEditProject, to destination: URL, cache: URL, progress: @escaping Progress) async throws {
        try Task.checkCancellation()
        guard let source = project.source else { throw CocoaError(.fileNoSuchFile) }
        let sources = [source.resolvedURL] + (project.audio.map { [$0.resolvedURL] } ?? [])
        let grants = sources.map { $0.startAccessingSecurityScopedResource() }
        let outputGrant = destination.startAccessingSecurityScopedResource()
        defer {
            for (url, grant) in zip(sources, grants) where grant { url.stopAccessingSecurityScopedResource() }
            if outputGrant { destination.stopAccessingSecurityScopedResource() }
        }
        for url in sources {
            let sourceID = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            let outputID = try? destination.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier as? NSObject
            guard url.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL,
                  sourceID == nil || sourceID != outputID else { throw VideoEditError.message(String(localized: "Choose a different filename to protect the source file.")) }
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let signature = try encoder.encode(EditExportSignature(source: source, audio: project.audio, settings: project.settings, srt: project.srt))
        if let cachedExport, cachedExport.project == signature, FileManager.default.fileExists(atPath: cachedExport.file.path) {
            await progress(0.95)
            try saveExport(cachedExport.file, to: destination)
            discardCachedExport()
            await progress(1)
            return
        }
        discardCachedExport()
        let workingDirectory = cache.appendingPathComponent("Export-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        defer {
            if cachedExport?.file.deletingLastPathComponent() != workingDirectory {
                try? FileManager.default.removeItem(at: workingDirectory)
            }
        }
        let encoded = workingDirectory.appendingPathComponent("encoded.mp4")
        let staged = workingDirectory.appendingPathComponent("subtitles.mp4")
        let plan = try await compose(project, cropped: true)
        let cues = EditFiles.outputCues(try EditFiles.parseSRT(project.srt), settings: project.settings)
        guard let session = AVAssetExportSession(asset: plan.asset, presetName: AVAssetExportPresetHighestQuality) else { throw VideoEditError.message(String(localized: "Unable to create the video exporter.")) }
        session.videoComposition = plan.video; session.audioMix = plan.audio
        session.shouldOptimizeForNetworkUse = true
        let reporting = Task {
            while !Task.isCancelled {
                await progress(Double(session.progress) * 0.88)
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
        }
        defer { reporting.cancel() }
        try Task.checkCancellation()
        try await session.export(to: encoded, as: .mp4)
        try Task.checkCancellation()
        let result: URL
        if project.settings.burnSubtitles && !cues.isEmpty {
            try await burnSubtitles(encoded, to: staged, cues: cues, settings: project.settings, width: plan.width, height: plan.height)
            result = staged
        } else if !project.settings.burnSubtitles && !cues.isEmpty {
            try await muxSubtitles(encoded, to: staged, cues: cues, settings: project.settings, width: plan.width, height: plan.height)
            result = staged
        } else { result = encoded }
        let checked = AVURLAsset(url: result)
        let duration = try await checked.load(.duration).seconds
        guard let track = try await checked.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let size = try await track.load(.naturalSize)
        guard abs(duration - project.settings.duration) < max(0.2, 2 / source.fps), Int(size.width) == plan.width, Int(size.height) == plan.height else { throw VideoEditError.message(String(localized: "The exported video did not match the edit settings.")) }
        try Task.checkCancellation()
        reporting.cancel()
        await reporting.value
        cachedExport = (signature, result)
        await progress(0.95)
        try saveExport(result, to: destination)
        discardCachedExport()
        await progress(1)
    }

    func discardCachedExport() {
        if let cachedExport { try? FileManager.default.removeItem(at: cachedExport.file.deletingLastPathComponent()) }
        cachedExport = nil
    }

    private func saveExport(_ result: URL, to destination: URL) throws {
        do { try EditFiles.saveExport(result, to: destination) }
        catch is CancellationError { discardCachedExport(); throw CancellationError() }
        catch { throw VideoEditError.saveExportFailed(destination, error.localizedDescription) }
    }

    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60000) }

    private func burnSubtitles(_ url: URL, to destination: URL, cues: [EditSubtitle], settings: VideoEditSettings, width: Int, height: Int) async throws {
        let textWidth = max(1, Double(width) * 0.88)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = settings.subtitleAlignment == "left" ? .left : settings.subtitleAlignment == "right" ? .right : .center
        let font = NSFont(name: settings.subtitleFont, size: settings.subtitleSize) ?? .systemFont(ofSize: settings.subtitleSize)
        var rendered: [EditRenderedSubtitle] = []
        for cue in cues {
            try Task.checkCancellation()
            let text = NSAttributedString(string: cue.text, attributes: [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: paragraph, .strokeColor: NSColor.black, .strokeWidth: -2])
            let framesetter = CTFramesetterCreateWithAttributedString(text)
            let suggested = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: text.length), nil, CGSize(width: textWidth, height: .greatestFiniteMagnitude), nil)
            let textHeight = max(1, Int(ceil(suggested.height)) + 8)
            guard let context = CGContext(data: nil, width: Int(ceil(textWidth)), height: textHeight, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
            context.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor.black.cgColor)
            let path = CGPath(rect: CGRect(x: 0, y: 4, width: textWidth, height: Double(textHeight - 4)), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: text.length), path, nil), context)
            guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            let overlay = CIImage(cgImage: image).transformed(by: CGAffineTransform(translationX: Double(width) * 0.06, y: Double(height) * 0.075 - 4))
            rendered.append(EditRenderedSubtitle(start: cue.start, end: cue.end, image: overlay))
        }
        let overlays = rendered
        let asset = AVURLAsset(url: url)
        let composition = AVVideoComposition(asset: asset, applyingCIFiltersWithHandler: { request in
            let seconds = request.compositionTime.seconds
            var image = request.sourceImage
            for cue in overlays where cue.start <= seconds && seconds < cue.end { image = cue.image.composited(over: image) }
            request.finish(with: image.cropped(to: request.sourceImage.extent), context: nil)
        })
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else { throw CocoaError(.fileWriteUnknown) }
        exporter.videoComposition = composition
        exporter.shouldOptimizeForNetworkUse = true
        try Task.checkCancellation()
        try await exporter.export(to: destination, as: .mp4)
    }

    private func muxSubtitles(_ url: URL, to destination: URL, cues: [EditSubtitle], settings: VideoEditSettings, width: Int, height: Int) async throws {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset), writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        var streams: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for track in try await asset.load(.tracks) where track.mediaType == .video || track.mediaType == .audio {
            guard let format = try await track.load(.formatDescriptions).first else { continue }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: format)
            guard reader.canAdd(output), writer.canAdd(input) else { throw VideoEditError.message(String(localized: "Unable to embed the subtitle track.")) }
            reader.add(output); writer.add(input); streams.append((output, input))
        }
        let color: [CFString: Any] = [kCMTextFormatDescriptionColor_Red: 255, kCMTextFormatDescriptionColor_Green: 255, kCMTextFormatDescriptionColor_Blue: 255, kCMTextFormatDescriptionColor_Alpha: 255]
        let style: [CFString: Any] = [kCMTextFormatDescriptionStyle_StartChar: 0, kCMTextFormatDescriptionStyle_EndChar: 0, kCMTextFormatDescriptionStyle_Font: 1, kCMTextFormatDescriptionStyle_FontFace: 0, kCMTextFormatDescriptionStyle_FontSize: min(255, Int(settings.subtitleSize)), kCMTextFormatDescriptionStyle_ForegroundColor: color]
        let justification = settings.subtitleAlignment == "left" ? 0 : settings.subtitleAlignment == "right" ? -1 : 1
        let background: [CFString: Any] = [kCMTextFormatDescriptionColor_Red: 0, kCMTextFormatDescriptionColor_Green: 0, kCMTextFormatDescriptionColor_Blue: 0, kCMTextFormatDescriptionColor_Alpha: 0]
        let textBox: [CFString: Any] = [kCMTextFormatDescriptionRect_Top: Int(Double(height) * 0.8), kCMTextFormatDescriptionRect_Left: Int(Double(width) * 0.06), kCMTextFormatDescriptionRect_Bottom: Int(Double(height) * 0.94), kCMTextFormatDescriptionRect_Right: Int(Double(width) * 0.94)]
        var ext: [CFString: Any] = [:]
        ext[kCMTextFormatDescriptionExtension_DisplayFlags] = 0
        ext[kCMTextFormatDescriptionExtension_BackgroundColor] = background
        ext[kCMTextFormatDescriptionExtension_DefaultStyle] = style
        ext[kCMTextFormatDescriptionExtension_HorizontalJustification] = justification
        ext[kCMTextFormatDescriptionExtension_VerticalJustification] = -1
        ext[kCMTextFormatDescriptionExtension_DefaultTextBox] = textBox
        ext[kCMTextFormatDescriptionExtension_FontTable] = ["1": settings.subtitleFont]
        var format: CMFormatDescription?
        guard CMFormatDescriptionCreate(allocator: kCFAllocatorDefault, mediaType: kCMMediaType_Subtitle, mediaSubType: kCMSubtitleFormatType_3GText, extensions: ext as CFDictionary, formatDescriptionOut: &format) == noErr, let format else { throw CocoaError(.fileWriteUnknown) }
        let subtitles = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: format)
        subtitles.languageCode = "und"
        guard writer.canAdd(subtitles) else { throw VideoEditError.message(String(localized: "Unable to embed the subtitle track.")) }
        writer.add(subtitles)
        guard writer.startWriting(), reader.startReading() else { throw writer.error ?? reader.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        defer { reader.cancelReading(); if writer.status == .writing { writer.cancelWriting() } }
        let boundaries = Set([0, settings.duration] + cues.flatMap { [$0.start, $0.end] }).sorted()
        var subtitleIndex = 0
        var done = Set<Int>()
        while done.count < streams.count + 1 {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            var worked = false
            for (index, stream) in streams.enumerated() where !done.contains(index) && stream.1.isReadyForMoreMediaData {
                if let sample = stream.0.copyNextSampleBuffer() {
                    guard stream.1.append(sample) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                } else { stream.1.markAsFinished(); done.insert(index) }
                worked = true
            }
            if !done.contains(streams.count) && subtitles.isReadyForMoreMediaData {
                if subtitleIndex + 1 < boundaries.count {
                    let start = boundaries[subtitleIndex], end = boundaries[subtitleIndex + 1]
                    let text = cues.filter { $0.start <= start && $0.end > start }.map(\.text).joined(separator: "\n")
                    let utf8 = Data(text.utf8)
                    guard utf8.count <= 65535 else { throw VideoEditError.message(String(localized: "A subtitle cue is too long to embed.")) }
                    var data = Data([UInt8(utf8.count >> 8), UInt8(utf8.count & 255)]); data.append(utf8)
                    var block: CMBlockBuffer?
                    guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr, let block else { throw CocoaError(.fileWriteUnknown) }
                    let copied = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }
                    guard copied == noErr else { throw CocoaError(.fileWriteUnknown) }
                    var timing = CMSampleTimingInfo(duration: time(end - start), presentationTimeStamp: time(start), decodeTimeStamp: .invalid)
                    var size = data.count, sample: CMSampleBuffer?
                    guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample, subtitles.append(sample) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                    subtitleIndex += 1
                } else { subtitles.markAsFinished(); done.insert(streams.count) }
                worked = true
            }
            if !worked { try await Task.sleep(for: .milliseconds(3)) }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        writer.endSession(atSourceTime: time(settings.duration))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
