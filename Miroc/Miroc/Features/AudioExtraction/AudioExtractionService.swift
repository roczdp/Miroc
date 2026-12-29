import AVFoundation
import AudioToolbox

nonisolated struct ExtractionPreview: @unchecked Sendable {
    let asset: AVAsset
    let mix: AVAudioMix
    let meter: EditAudioMeter
    let offset: Double
    let fileURL: URL?
}

actor AudioExtractionService {
    typealias Progress = @Sendable (Double) async -> Void

    func inspect(_ url: URL) async throws -> ExtractionSource {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL else { throw ExtractionError.message(String(localized: "Choose a local media file.")) }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw ExtractionError.message(String(localized: "This media file has no playable duration.")) }
        var tracks: [ExtractionTrack] = []
        for (index, track) in try await asset.loadTracks(withMediaType: .audio).enumerated() {
            try Task.checkCancellation()
            guard let description = try await track.load(.formatDescriptions).first,
                  let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { continue }
            let metadata = (try? await track.load(.commonMetadata)) ?? []
            var name = ""
            for item in metadata where item.commonKey == .commonKeyTitle { name = (try? await item.load(.stringValue)) ?? "" }
            let extendedLanguage = try? await track.load(.extendedLanguageTag)
            let language = try? await track.load(.languageCode)
            tracks.append(ExtractionTrack(id: track.trackID, number: index + 1, name: name,
                                          codec: ConversionFiles.fourCC(format.mFormatID), sampleRate: format.mSampleRate,
                                          channels: Int(format.mChannelsPerFrame), bitrate: Double(try await track.load(.estimatedDataRate)),
                                          language: extendedLanguage ?? language ?? "und",
                                          duration: try await track.load(.timeRange).duration.seconds))
        }
        guard !tracks.isEmpty else { throw ExtractionError.message(String(localized: "This file contains no readable audio tracks.")) }
        return ExtractionSource(url: url, bookmark: try EditFiles.bookmark(url), duration: duration,
                                bytes: Int64((try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0), tracks: tracks)
    }

    private func composition(_ project: AudioExtractionProject, trackID: Int32, trimmed: Bool) async throws -> AVMutableComposition {
        guard let source = project.source else { throw CocoaError(.fileNoSuchFile) }
        let s = project.settings
        guard s.start.isFinite, s.end.isFinite, s.start >= 0, s.end <= source.duration + 0.001, s.duration >= 0.001,
              s.fadeInDuration.isFinite, s.fadeOutDuration.isFinite, s.fadeInCurve.isFinite, s.fadeOutCurve.isFinite,
              (0.01...30).contains(s.fadeInDuration), (0.01...30).contains(s.fadeOutDuration),
              (0.25...4).contains(s.fadeInCurve), (0.25...4).contains(s.fadeOutCurve),
              s.targetLUFS.isFinite, (-36 ... -5).contains(s.targetLUFS) else {
            throw ExtractionError.message(String(localized: "The audio extraction settings are invalid."))
        }
        let asset = AVURLAsset(url: source.resolvedURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first(where: { $0.trackID == trackID }) else {
            throw ExtractionError.message(String(localized: "The selected audio track is unavailable."))
        }
        let composition = AVMutableComposition()
        guard let output = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw CocoaError(.fileReadUnknown) }
        let range = CMTimeRange(start: time(trimmed ? s.start : 0), duration: time(trimmed ? s.duration : source.duration))
        let available = try await track.load(.timeRange)
        let intersection = CMTimeRangeGetIntersection(range, otherRange: available)
        guard intersection.duration.seconds > 0 else { throw ExtractionError.message(String(localized: "The selected audio track has no audio in this range.")) }
        try output.insertTimeRange(intersection, of: track, at: CMTimeSubtract(intersection.start, range.start))
        // Preserve the requested timeline even for tracks with delayed starts or early ends.
        if composition.duration < range.duration { composition.insertEmptyTimeRange(CMTimeRange(start: composition.duration, end: range.duration)) }
        output.extendedLanguageTag = try? await track.load(.extendedLanguageTag)
        return composition
    }

    func preview(_ project: AudioExtractionProject, trackID: Int32, cache: URL) async throws -> ExtractionPreview {
        var asset: AVAsset = try await composition(project, trackID: trackID, trimmed: project.settings.processesAudio)
        var fileURL: URL?
        if project.settings.processesAudio, let track = project.source?.tracks.first(where: { $0.id == trackID }) {
            let work = cache.appendingPathComponent("Preview-\(UUID())")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            var settings = project.settings; settings.format = .wav
            let output = cache.appendingPathComponent("preview-\(UUID()).wav")
            do { try await encode(asset, track: track, settings: settings, to: output, work: work) { _ in } }
            catch { try? FileManager.default.removeItem(at: output); throw error }
            asset = AVURLAsset(url: output)
            fileURL = output
        }
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            throw ExtractionError.message(String(localized: "The selected audio track is unavailable."))
        }
        let meter = EditAudioMeter()
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = try EditAudioTap.make(gain: 1, meter: meter)
        let mix = AVMutableAudioMix(); mix.inputParameters = [parameters]
        return ExtractionPreview(asset: asset, mix: mix, meter: meter, offset: project.settings.processesAudio ? project.settings.start : 0, fileURL: fileURL)
    }

    func waveform(_ project: AudioExtractionProject, trackID: Int32, cache: URL, bins: Int = 16384) async throws -> [[Float]] {
        if let data = try? Data(contentsOf: cache), let saved = try? JSONDecoder().decode([[Float]].self, from: data), saved.first?.count == bins { return saved }
        guard let source = project.source, let info = source.tracks.first(where: { $0.id == trackID }) else { return [] }
        let asset = try await composition(project, trackID: trackID, trimmed: false)
        let channels = min(2, max(1, info.channels))
        var values = Array(repeating: [Float](repeating: 0, count: bins), count: channels)
        try await readPCM(asset, rate: 8000, channels: channels, duration: source.duration) { buffer, position in
            guard let data = buffer.floatChannelData else { return }
            for frame in 0..<Int(buffer.frameLength) {
                let bin = min(bins - 1, max(0, Int((position + Double(frame) / 8000) / source.duration * Double(bins))))
                for channel in 0..<channels { values[channel][bin] = max(values[channel][bin], abs(data[channel][frame])) }
            }
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: cache, options: .atomic)
        return values
    }

    func extract(_ project: AudioExtractionProject, directory: URL, cache: URL, progress: @escaping Progress) async throws -> [URL] {
        try Task.checkCancellation()
        guard let source = project.source else { throw CocoaError(.fileNoSuchFile) }
        let input = source.resolvedURL
        let sourceAccess = input.startAccessingSecurityScopedResource()
        let outputAccess = directory.startAccessingSecurityScopedResource()
        defer {
            if sourceAccess { input.stopAccessingSecurityScopedResource() }
            if outputAccess { directory.stopAccessingSecurityScopedResource() }
        }
        let destinations = try ExtractionFiles.destinations(project, directory: directory)
        let tracks = source.tracks.filter { project.selectedTrackIDs.contains($0.id) }
        let work = cache.appendingPathComponent("Extract-\(UUID())")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var keepRecovery = false
        defer { if !keepRecovery { try? FileManager.default.removeItem(at: work) } }
        var results: [URL] = []
        for (index, track) in tracks.enumerated() {
            try Task.checkCancellation()
            let asset = try await composition(project, trackID: track.id, trimmed: true)
            let result = work.appendingPathComponent("track-\(track.number)." + project.settings.fileExtension(track: track))
            let report: Progress = { fraction in await progress((Double(index) + fraction * 0.95) / Double(tracks.count)) }
            if project.settings.effectiveFormat == .copy {
                try await demux(asset, to: result, fileType: track.copyExtension == "m4a" ? .m4a : .mov, progress: report)
            } else {
                try await encode(asset, track: track, settings: project.settings, to: result, work: work, progress: report)
            }
            results.append(result)
        }
        // Finish every track before committing any files; retain existing output on encoding failure.
        try Task.checkCancellation()
        var backups: [URL: URL] = [:]
        var committed: [URL] = []
        do {
            for (index, destination) in destinations.enumerated() {
                if FileManager.default.fileExists(atPath: destination.path) {
                    let backup = work.appendingPathComponent("backup-\(index)")
                    try FileManager.default.copyItem(at: destination, to: backup); backups[destination] = backup
                }
                try EditFiles.saveExport(results[index], to: destination)
                committed.append(destination)
            }
        } catch {
            // Rollback must still run when the extraction task was cancelled.
            let previousFiles = backups, writtenFiles = committed
            let recovered = await Task.detached {
                var success = true
                for destination in writtenFiles {
                    do {
                        if let backup = previousFiles[destination] { try EditFiles.saveExport(backup, to: destination) }
                        else { try FileManager.default.removeItem(at: destination) }
                    } catch { success = false }
                }
                return success
            }.value
            if !recovered {
                keepRecovery = true
                throw ExtractionError.message(String(localized: "Some output files could not be restored. Their backups are in:") + "\n" + work.path)
            }
            throw error
        }
        await progress(1)
        return destinations
    }

    private func demux(_ asset: AVAsset, to url: URL, fileType: AVFileType, progress: @escaping Progress) async throws {
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              await exporter.compatibleFileTypes.contains(fileType) else {
            throw ExtractionError.message(String(localized: "This track cannot be copied into an audio container. Choose AAC, ALAC, MP3, or WAV."))
        }
        let monitor = Task {
            for await state in exporter.states(updateInterval: 0.1) {
                if case .exporting(let value) = state { await progress(value.fractionCompleted) }
            }
        }
        defer { monitor.cancel() }
        try await exporter.export(to: url, as: fileType)
        try Task.checkCancellation()
        let check = AVURLAsset(url: url)
        guard try await check.loadTracks(withMediaType: .audio).count == 1 else { throw CocoaError(.fileWriteUnknown) }
        await progress(1)
    }

    private func encode(_ asset: AVAsset, track: ExtractionTrack, settings: ExtractionSettings, to url: URL, work: URL, progress: @escaping Progress) async throws {
        let rate = settings.normalize ? 48000 : (settings.sampleRate > 0 ? settings.sampleRate : track.sampleRate)
        let channels = settings.channels > 0 ? settings.channels : min(2, track.channels)
        guard [1, 2].contains(channels), (8000...192000).contains(rate), [64, 96, 128, 160, 192, 256, 320].contains(settings.bitrate) else {
            throw ExtractionError.message(String(localized: "Choose mono or stereo and a sample rate between 8 and 192 kHz."))
        }
        let raw = work.appendingPathComponent("decoded-\(track.number).caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))!
        let file = try AVAudioFile(forWriting: raw, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        defer { file.close() }
        var meter = ConversionLoudnessMeter(channels: channels)
        try await readPCM(asset, rate: rate, channels: channels, duration: settings.duration) { buffer, position in
            if let planes = buffer.floatChannelData {
                for frame in 0..<Int(buffer.frameLength) {
                    let gain = settings.envelope(at: position + Double(frame) / rate)
                    for channel in 0..<channels { planes[channel][frame] *= gain }
                }
            }
            if settings.normalize { meter.process(buffer) }
            try file.write(from: buffer)
            await progress(min(0.35, position / settings.duration * 0.35))
        }
        file.close()
        var pcm = raw
        if settings.normalize {
            let gain = meter.gain(target: settings.targetLUFS, peakDB: -1)
            let normalized = work.appendingPathComponent("normalized-\(track.number).caf")
            let output = try AVAudioFile(forWriting: normalized, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            defer { output.close() }
            let converter = ConversionService()
            try await converter.audioPCM(raw, rate: rate, channels: channels, control: ConversionControl()) { buffer, fraction in
                if let planes = buffer.floatChannelData {
                    for c in 0..<channels { for i in 0..<Int(buffer.frameLength) { planes[c][i] *= gain } }
                }
                try output.write(from: buffer)
                await progress(0.35 + fraction * 0.15)
            }
            output.close(); pcm = normalized
        }
        var conversion = ConversionSettings()
        conversion.audioFormat = settings.effectiveFormat.rawValue
        conversion.sampleRate = settings.sampleRate > 0 ? settings.sampleRate : track.sampleRate
        conversion.channels = channels; conversion.audioKbps = settings.bitrate
        conversion.bitDepth = 24; conversion.preserveMetadata = false
        var source = ConversionSource(url: pcm)
        source.sampleRate = rate; source.channels = channels
        let base = settings.normalize ? 0.5 : 0.35
        try await ConversionService().exportAudio(pcm, to: url, source: source, settings: conversion, control: ConversionControl()) { value in
            await progress(base + value.fraction * (1 - base))
        }
    }

    private func readPCM(_ asset: AVAsset, rate: Double, channels: Int, duration: Double,
                         consume: (AVAudioPCMBuffer, Double) async throws -> Void) async throws {
        let reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true
        ])
        guard reader.canAdd(output) else { throw ExtractionError.message(String(localized: "Audio decoding failed.")) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        defer { reader.cancelReading() }
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))!
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let count = CMSampleBufferGetNumSamples(sample)
            guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { continue }
            buffer.frameLength = AVAudioFrameCount(count)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count), into: buffer.mutableAudioBufferList)
            guard status == noErr else { throw ExtractionError.message(String(localized: "Audio decoding failed.")) }
            let position = max(0, CMSampleBufferGetPresentationTimeStamp(sample).seconds)
            try await consume(buffer, min(duration, position))
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
    }

    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60000) }
}
